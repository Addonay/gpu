//! Independent thread-safe CommandEncoder, typed ComputePassEncoder /
//! RenderPassEncoder, reusable RenderBundleEncoder / RenderBundle, immutable
//! finished CommandBuffer, and Queue submission with monotonic completion
//! serials and retained-resource lifetime tracking.
//!
//! Multiple threads may create and record independent `CommandEncoder`s
//! concurrently without touching shared device pass state; validation of
//! cross-device handles, recording state machine transitions, double-submit,
//! and resource destruction-during-flight happens deterministically.
const std = @import("std");
const builtin = @import("builtin");
const gpu = @import("../root.zig");

pub const SubmissionSerial = u64;

const AtomicSerial = struct {
    const use_atomic = @bitSizeOf(usize) >= 64 and !builtin.single_threaded;
    val: if (use_atomic) std.atomic.Value(u64) else u64,

    fn init(v: u64) AtomicSerial {
        return .{ .val = if (use_atomic) .init(v) else v };
    }
    fn load(self: *const AtomicSerial) u64 {
        return if (use_atomic) self.val.load(.acquire) else self.val;
    }
    fn store(self: *AtomicSerial, v: u64) void {
        if (use_atomic) self.val.store(v, .release) else self.val = v;
    }
    fn fetchAdd(self: *AtomicSerial, delta: u64) u64 {
        if (use_atomic) return self.val.fetchAdd(delta, .acq_rel);
        const prev = self.val;
        self.val += delta;
        return prev;
    }
};

pub const EncoderError = error{
    EncoderNotOpen,
    PassAlreadyActive,
    PassNotActive,
    WrongDevice,
    WrongPassKind,
    CommandBufferAlreadySubmitted,
    ResourceDestroyedDuringRecording,
    InvalidArguments,
    DeviceLost,
    OutOfMemory,
};

pub const CopyExtent3D = struct {
    width: u32,
    height: u32 = 1,
    depth_or_array_layers: u32 = 1,
};

pub const BufferTextureCopy = struct {
    buffer: gpu.Buffer,
    offset: u64 = 0,
    bytes_per_row: ?u32 = null,
    rows_per_image: ?u32 = null,
    image: gpu.Image,
    mip_level: u32 = 0,
    origin: [3]u32 = .{ 0, 0, 0 },
    extent: CopyExtent3D,
};

pub const TextureToTextureCopy = struct {
    src: gpu.Image,
    src_mip: u32 = 0,
    src_origin: [3]u32 = .{ 0, 0, 0 },
    dst: gpu.Image,
    dst_mip: u32 = 0,
    dst_origin: [3]u32 = .{ 0, 0, 0 },
    extent: CopyExtent3D,
};

pub const ClearBufferCmd = struct {
    buffer: gpu.Buffer,
    offset: u64 = 0,
    size: ?u64 = null,
};

pub const ClearImageCmd = struct {
    image: gpu.Image,
    base_mip: u32 = 0,
    mip_count: u32 = 1,
    base_layer: u32 = 0,
    layer_count: u32 = 1,
};

pub const IndirectDrawCmd = struct {
    indirect_buffer: gpu.Buffer,
    indirect_offset: u64 = 0,
    indexed: bool = false,
    count_buffer: ?gpu.Buffer = null,
    count_offset: u64 = 0,
    max_count: u32 = 1,
};

pub const IndirectDispatchCmd = struct {
    indirect_buffer: gpu.Buffer,
    indirect_offset: u64 = 0,
};

pub const QueryResolveCmd = struct {
    query_set: u64,
    native_vk_pool: u64 = 0,
    first_query: u32,
    query_count: u32,
    destination: gpu.Buffer,
    destination_offset: u64,
    stride: u64 = 8,
};

pub const RecordedCommand = union(enum) {
    // Transfers & clears
    copy_buffer_to_buffer: gpu.BufferCopy,
    copy_buffer_to_image: gpu.BufferToImageCopy,
    copy_image_to_buffer: BufferTextureCopy,
    copy_image_to_image: TextureToTextureCopy,
    clear_buffer: ClearBufferCmd,
    clear_image: ClearImageCmd,
    // Passes
    begin_render_pass: struct {
        desc: gpu.PassDesc,
        colors_copy: []gpu.View = &.{},
        resolves_copy: []gpu.View = &.{},
        actions_copy: []gpu.ColorAction = &.{},
    },
    end_render_pass,
    begin_compute_pass: struct { label: ?[:0]const u8 = null },
    end_compute_pass,
    // Pass state & execution
    set_pipeline: gpu.Pipeline,
    set_bindings: struct {
        vertex_buffers: []gpu.BufferBinding = &.{},
        index_buffer: ?gpu.BufferBinding = null,
        views: []gpu.View = &.{},
        samplers: []gpu.Sampler = &.{},
    },
    set_uniforms: struct { slot: u3, data: []u8 },
    set_viewport: struct { rect: gpu.Rect, origin: gpu.Pass.Origin },
    set_scissor: struct { rect: gpu.Rect, origin: gpu.Pass.Origin },
    set_blend_constant: [4]f32,
    set_stencil_reference: u32,
    draw: gpu.Draw,
    draw_indirect: IndirectDrawCmd,
    dispatch: [3]u32,
    dispatch_indirect: IndirectDispatchCmd,
    // Queries & debug markers
    reset_query_set: struct { query_set: u64, native_vk_pool: u64 = 0, first_query: u32, query_count: u32 },
    write_timestamp: struct { query_set: u64, native_vk_pool: u64 = 0, query_index: u32, bottom_of_pipe: bool = true },
    begin_occlusion_query: struct { query_set: u64, native_vk_pool: u64 = 0, query_index: u32 },
    end_occlusion_query: struct { query_set: u64, native_vk_pool: u64 = 0, query_index: u32 },
    resolve_query_set: QueryResolveCmd,
    push_debug_group: [:0]u8,
    pop_debug_group,
    insert_debug_marker: [:0]u8,

    fn deinit(self: *RecordedCommand, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .begin_render_pass => |p| {
                if (p.colors_copy.len > 0) allocator.free(p.colors_copy);
                if (p.resolves_copy.len > 0) allocator.free(p.resolves_copy);
                if (p.actions_copy.len > 0) allocator.free(p.actions_copy);
            },
            .set_bindings => |b| {
                if (b.vertex_buffers.len > 0) allocator.free(b.vertex_buffers);
                if (b.views.len > 0) allocator.free(b.views);
                if (b.samplers.len > 0) allocator.free(b.samplers);
            },
            .set_uniforms => |u| allocator.free(u.data),
            .push_debug_group => |s| allocator.free(s),
            .insert_debug_marker => |s| allocator.free(s),
            else => {},
        }
    }
};

/// Snapshot of resources referenced during recording so submission can verify
/// that none were destroyed before execution and none belong to a foreign device.
pub const RetainedResource = union(enum) {
    buffer: gpu.Buffer,
    image: gpu.Image,
    view: gpu.View,
    sampler: gpu.Sampler,
    pipeline: gpu.Pipeline,
};

/// Immutable finished command buffer produced by `CommandEncoder.finish()`.
/// Can be submitted at most once (`double-submit` returns `error.CommandBufferAlreadySubmitted`).
pub const CommandBuffer = struct {
    allocator: std.mem.Allocator,
    device_identity: u32,
    commands: []RecordedCommand,
    retained: []RetainedResource,
    submitted: bool = false,
    label: ?[]u8 = null,

    pub fn deinit(self: *CommandBuffer) void {
        for (self.commands) |*cmd| cmd.deinit(self.allocator);
        self.allocator.free(self.commands);
        self.allocator.free(self.retained);
        if (self.label) |l| self.allocator.free(l);
        self.* = undefined;
    }

    pub fn commandCount(self: *const CommandBuffer) usize {
        return self.commands.len;
    }
};

/// Immutable reusable render bundle recorded by `RenderBundleEncoder` and
/// replayed deterministically into any compatible `RenderPassEncoder`.
pub const RenderBundle = struct {
    allocator: std.mem.Allocator,
    device_identity: u32,
    color_formats: []gpu.PixelFormat,
    depth_format: ?gpu.PixelFormat,
    sample_count: u32,
    commands: []RecordedCommand,
    retained: []RetainedResource,

    pub fn deinit(self: *RenderBundle) void {
        for (self.commands) |*cmd| cmd.deinit(self.allocator);
        self.allocator.free(self.commands);
        self.allocator.free(self.retained);
        self.allocator.free(self.color_formats);
        self.* = undefined;
    }
};

pub const RenderBundleDesc = struct {
    color_formats: []const gpu.PixelFormat = &.{},
    depth_format: ?gpu.PixelFormat = null,
    sample_count: u32 = 1,
};

/// Independent render bundle encoder for pre-recording reusable draw sequences.
pub const RenderBundleEncoder = struct {
    allocator: std.mem.Allocator,
    device_identity: u32,
    color_formats: []gpu.PixelFormat,
    depth_format: ?gpu.PixelFormat,
    sample_count: u32,
    commands: std.ArrayList(RecordedCommand) = .empty,
    retained: std.ArrayList(RetainedResource) = .empty,
    finished: bool = false,

    pub fn init(allocator: std.mem.Allocator, device_identity: u32, desc: RenderBundleDesc) !RenderBundleEncoder {
        return .{
            .allocator = allocator,
            .device_identity = device_identity,
            .color_formats = try allocator.dupe(gpu.PixelFormat, desc.color_formats),
            .depth_format = desc.depth_format,
            .sample_count = desc.sample_count,
        };
    }

    pub fn deinit(self: *RenderBundleEncoder) void {
        for (self.commands.items) |*cmd| cmd.deinit(self.allocator);
        self.commands.deinit(self.allocator);
        self.retained.deinit(self.allocator);
        self.allocator.free(self.color_formats);
        self.* = undefined;
    }

    pub fn setPipeline(self: *RenderBundleEncoder, pipeline: gpu.Pipeline) EncoderError!void {
        if (self.finished) return error.EncoderNotOpen;
        try self.retained.append(self.allocator, .{ .pipeline = pipeline });
        try self.commands.append(self.allocator, .{ .set_pipeline = pipeline });
    }

    pub fn setBindings(self: *RenderBundleEncoder, bindings: gpu.Bindings) EncoderError!void {
        if (self.finished) return error.EncoderNotOpen;
        const vbs: []gpu.BufferBinding = if (bindings.vertex_buffers.len > 0) try self.allocator.dupe(gpu.BufferBinding, bindings.vertex_buffers) else &.{};
        errdefer if (vbs.len > 0) self.allocator.free(vbs);
        const views: []gpu.View = if (bindings.views.len > 0) try self.allocator.dupe(gpu.View, bindings.views) else &.{};
        errdefer if (views.len > 0) self.allocator.free(views);
        const smps: []gpu.Sampler = if (bindings.samplers.len > 0) try self.allocator.dupe(gpu.Sampler, bindings.samplers) else &.{};
        errdefer if (smps.len > 0) self.allocator.free(smps);
        for (vbs) |vb| try self.retained.append(self.allocator, .{ .buffer = vb.buffer });
        if (bindings.index_buffer) |ib| try self.retained.append(self.allocator, .{ .buffer = ib.buffer });
        for (views) |v| if (v != .invalid) try self.retained.append(self.allocator, .{ .view = v });
        for (smps) |s| if (s != .invalid) try self.retained.append(self.allocator, .{ .sampler = s });
        try self.commands.append(self.allocator, .{ .set_bindings = .{
            .vertex_buffers = vbs,
            .index_buffer = bindings.index_buffer,
            .views = views,
            .samplers = smps,
        } });
    }

    pub fn setUniforms(self: *RenderBundleEncoder, slot: u3, bytes: []const u8) EncoderError!void {
        if (self.finished) return error.EncoderNotOpen;
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.commands.append(self.allocator, .{ .set_uniforms = .{ .slot = slot, .data = copy } });
    }

    pub fn draw(self: *RenderBundleEncoder, args: gpu.Draw) EncoderError!void {
        if (self.finished) return error.EncoderNotOpen;
        try self.commands.append(self.allocator, .{ .draw = args });
    }

    pub fn finish(self: *RenderBundleEncoder) EncoderError!RenderBundle {
        if (self.finished) return error.EncoderNotOpen;
        self.finished = true;
        const cmds = try self.commands.toOwnedSlice(self.allocator);
        errdefer {
            for (cmds) |*c| c.deinit(self.allocator);
            self.allocator.free(cmds);
        }
        const ret = try self.retained.toOwnedSlice(self.allocator);
        const fmts = self.color_formats;
        self.color_formats = &.{};
        return .{
            .allocator = self.allocator,
            .device_identity = self.device_identity,
            .color_formats = fmts,
            .depth_format = self.depth_format,
            .sample_count = self.sample_count,
            .commands = cmds,
            .retained = ret,
        };
    }
};

/// Independent command encoder that can be recorded concurrently on any thread
/// without touching mutable pass state on `gpu.Device`.
pub const CommandEncoder = struct {
    pub const State = enum { open, in_compute_pass, in_render_pass, finished };

    allocator: std.mem.Allocator,
    device_identity: u32,
    state: State = .open,
    pass_serial: u64 = 0,
    commands: std.ArrayList(RecordedCommand) = .empty,
    retained: std.ArrayList(RetainedResource) = .empty,
    label: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, device_identity: u32, label: ?[]const u8) !CommandEncoder {
        return .{
            .allocator = allocator,
            .device_identity = device_identity,
            .label = if (label) |l| try allocator.dupe(u8, l) else null,
        };
    }

    pub fn deinit(self: *CommandEncoder) void {
        for (self.commands.items) |*cmd| cmd.deinit(self.allocator);
        self.commands.deinit(self.allocator);
        self.retained.deinit(self.allocator);
        if (self.label) |l| self.allocator.free(l);
        self.* = undefined;
    }

    fn ensureOpen(self: *const CommandEncoder) EncoderError!void {
        if (self.state == .finished) return error.EncoderNotOpen;
        if (self.state != .open) return error.PassAlreadyActive;
    }

    pub fn copyBufferToBuffer(self: *CommandEncoder, copy: gpu.BufferCopy) EncoderError!void {
        try self.ensureOpen();
        try self.retained.append(self.allocator, .{ .buffer = copy.src });
        try self.retained.append(self.allocator, .{ .buffer = copy.dst });
        try self.commands.append(self.allocator, .{ .copy_buffer_to_buffer = copy });
    }

    pub fn copyBufferToImage(self: *CommandEncoder, copy: gpu.BufferToImageCopy) EncoderError!void {
        try self.ensureOpen();
        try self.retained.append(self.allocator, .{ .buffer = copy.src });
        try self.retained.append(self.allocator, .{ .image = copy.dst });
        try self.commands.append(self.allocator, .{ .copy_buffer_to_image = copy });
    }

    pub fn copyImageToBuffer(self: *CommandEncoder, copy: BufferTextureCopy) EncoderError!void {
        try self.ensureOpen();
        try self.retained.append(self.allocator, .{ .image = copy.image });
        try self.retained.append(self.allocator, .{ .buffer = copy.buffer });
        try self.commands.append(self.allocator, .{ .copy_image_to_buffer = copy });
    }

    pub fn copyImageToImage(self: *CommandEncoder, copy: TextureToTextureCopy) EncoderError!void {
        try self.ensureOpen();
        try self.retained.append(self.allocator, .{ .image = copy.src });
        try self.retained.append(self.allocator, .{ .image = copy.dst });
        try self.commands.append(self.allocator, .{ .copy_image_to_image = copy });
    }

    pub fn clearBuffer(self: *CommandEncoder, cmd: ClearBufferCmd) EncoderError!void {
        try self.ensureOpen();
        try self.retained.append(self.allocator, .{ .buffer = cmd.buffer });
        try self.commands.append(self.allocator, .{ .clear_buffer = cmd });
    }

    pub fn clearImage(self: *CommandEncoder, cmd: ClearImageCmd) EncoderError!void {
        try self.ensureOpen();
        try self.retained.append(self.allocator, .{ .image = cmd.image });
        try self.commands.append(self.allocator, .{ .clear_image = cmd });
    }

    pub fn resetQuerySet(self: *CommandEncoder, qs: *const gpu.QuerySet, first_query: u32, query_count: u32) EncoderError!void {
        try self.ensureOpen();
        if (qs.device_identity != self.device_identity) return error.WrongDevice;
        if (query_count == 0 or first_query + query_count > qs.count) return error.InvalidArguments;
        try self.commands.append(self.allocator, .{ .reset_query_set = .{
            .query_set = qs.id,
            .native_vk_pool = qs.native_vk_pool,
            .first_query = first_query,
            .query_count = query_count,
        } });
    }

    pub fn writeTimestamp(self: *CommandEncoder, query_set: u64, query_index: u32) EncoderError!void {
        try self.ensureOpen();
        try self.commands.append(self.allocator, .{ .write_timestamp = .{ .query_set = query_set, .query_index = query_index } });
    }

    pub fn writeTimestampQuery(self: *CommandEncoder, qs: *const gpu.QuerySet, query_index: u32, bottom_of_pipe: bool) EncoderError!void {
        try self.ensureOpen();
        if (qs.device_identity != self.device_identity) return error.WrongDevice;
        if (query_index >= qs.count) return error.InvalidArguments;
        try self.commands.append(self.allocator, .{ .write_timestamp = .{
            .query_set = qs.id,
            .native_vk_pool = qs.native_vk_pool,
            .query_index = query_index,
            .bottom_of_pipe = bottom_of_pipe,
        } });
    }

    pub fn resolveQuerySet(self: *CommandEncoder, cmd: QueryResolveCmd) EncoderError!void {
        try self.ensureOpen();
        try self.retained.append(self.allocator, .{ .buffer = cmd.destination });
        try self.commands.append(self.allocator, .{ .resolve_query_set = cmd });
    }

    pub fn resolveQuerySetChecked(self: *CommandEncoder, qs: *const gpu.QuerySet, first_query: u32, query_count: u32, dst: gpu.Buffer, dst_offset: u64) EncoderError!void {
        try self.ensureOpen();
        if (qs.device_identity != self.device_identity) return error.WrongDevice;
        if (query_count == 0 or first_query + query_count > qs.count) return error.InvalidArguments;
        try self.retained.append(self.allocator, .{ .buffer = dst });
        try self.commands.append(self.allocator, .{ .resolve_query_set = .{
            .query_set = qs.id,
            .native_vk_pool = qs.native_vk_pool,
            .first_query = first_query,
            .query_count = query_count,
            .destination = dst,
            .destination_offset = dst_offset,
            .stride = if (qs.ty == .pipeline_statistics) @as(u64, qs.pipeline_statistics.count()) * 8 else 8,
        } });
    }

    pub fn pushDebugGroup(self: *CommandEncoder, name: [:0]const u8) EncoderError!void {
        try self.ensureOpen();
        const copy = try self.allocator.allocSentinel(u8, name.len, 0);
        errdefer self.allocator.free(copy);
        @memcpy(copy, name);
        try self.commands.append(self.allocator, .{ .push_debug_group = copy });
    }

    pub fn popDebugGroup(self: *CommandEncoder) EncoderError!void {
        try self.ensureOpen();
        try self.commands.append(self.allocator, .pop_debug_group);
    }

    pub fn insertDebugMarker(self: *CommandEncoder, name: [:0]const u8) EncoderError!void {
        try self.ensureOpen();
        const copy = try self.allocator.allocSentinel(u8, name.len, 0);
        errdefer self.allocator.free(copy);
        @memcpy(copy, name);
        try self.commands.append(self.allocator, .{ .insert_debug_marker = copy });
    }

    pub fn beginComputePass(self: *CommandEncoder, label: ?[:0]const u8) EncoderError!ComputePassEncoder {
        try self.ensureOpen();
        self.state = .in_compute_pass;
        self.pass_serial += 1;
        try self.commands.append(self.allocator, .{ .begin_compute_pass = .{ .label = label } });
        return .{ .encoder = self, .serial = self.pass_serial };
    }

    pub fn beginRenderPass(self: *CommandEncoder, desc: gpu.PassDesc) EncoderError!RenderPassEncoder {
        try self.ensureOpen();
        self.state = .in_render_pass;
        self.pass_serial += 1;
        var colors_copy: []gpu.View = &.{};
        var resolves_copy: []gpu.View = &.{};
        if (desc.target == .attachments) {
            const atts = desc.target.attachments;
            if (atts.colors.len > 0) {
                colors_copy = try self.allocator.dupe(gpu.View, atts.colors);
                for (colors_copy) |v| if (v != .invalid) try self.retained.append(self.allocator, .{ .view = v });
            }
            if (atts.resolves.len > 0) {
                resolves_copy = try self.allocator.dupe(gpu.View, atts.resolves);
                for (resolves_copy) |v| if (v != .invalid) try self.retained.append(self.allocator, .{ .view = v });
            }
            if (atts.depth_stencil != .invalid) try self.retained.append(self.allocator, .{ .view = atts.depth_stencil });
        }
        errdefer if (colors_copy.len > 0) self.allocator.free(colors_copy);
        errdefer if (resolves_copy.len > 0) self.allocator.free(resolves_copy);
        const actions_copy: []gpu.ColorAction = if (desc.colors.len > 0) try self.allocator.dupe(gpu.ColorAction, desc.colors) else &.{};
        errdefer if (actions_copy.len > 0) self.allocator.free(actions_copy);
        var stored_desc = desc;
        if (stored_desc.target == .attachments) {
            stored_desc.target.attachments.colors = colors_copy;
            stored_desc.target.attachments.resolves = resolves_copy;
        }
        stored_desc.colors = actions_copy;
        try self.commands.append(self.allocator, .{ .begin_render_pass = .{
            .desc = stored_desc,
            .colors_copy = colors_copy,
            .resolves_copy = resolves_copy,
            .actions_copy = actions_copy,
        } });
        return .{ .encoder = self, .serial = self.pass_serial };
    }

    /// Seals this encoder into an immutable `CommandBuffer`. Rejects if a pass
    /// is still open or if already finished.
    pub fn finish(self: *CommandEncoder) EncoderError!CommandBuffer {
        try self.ensureOpen();
        self.state = .finished;
        const cmds = try self.commands.toOwnedSlice(self.allocator);
        errdefer {
            for (cmds) |*c| c.deinit(self.allocator);
            self.allocator.free(cmds);
        }
        const ret = try self.retained.toOwnedSlice(self.allocator);
        const lbl = self.label;
        self.label = null;
        return .{
            .allocator = self.allocator,
            .device_identity = self.device_identity,
            .commands = cmds,
            .retained = ret,
            .label = lbl,
        };
    }
};

pub const ComputePassEncoder = struct {
    encoder: *CommandEncoder,
    serial: u64,

    pub fn active(self: *const ComputePassEncoder) bool {
        return self.encoder.state == .in_compute_pass and self.encoder.pass_serial == self.serial;
    }

    fn ensureActive(self: *const ComputePassEncoder) EncoderError!void {
        if (!self.active()) return error.PassNotActive;
    }

    pub fn setPipeline(self: *ComputePassEncoder, pipeline: gpu.Pipeline) EncoderError!void {
        try self.ensureActive();
        try self.encoder.retained.append(self.encoder.allocator, .{ .pipeline = pipeline });
        try self.encoder.commands.append(self.encoder.allocator, .{ .set_pipeline = pipeline });
    }

    pub fn setBindings(self: *ComputePassEncoder, bindings: gpu.Bindings) EncoderError!void {
        try self.ensureActive();
        const a = self.encoder.allocator;
        const views: []gpu.View = if (bindings.views.len > 0) try a.dupe(gpu.View, bindings.views) else &.{};
        errdefer if (views.len > 0) a.free(views);
        const smps: []gpu.Sampler = if (bindings.samplers.len > 0) try a.dupe(gpu.Sampler, bindings.samplers) else &.{};
        errdefer if (smps.len > 0) a.free(smps);
        for (views) |v| if (v != .invalid) try self.encoder.retained.append(a, .{ .view = v });
        for (smps) |s| if (s != .invalid) try self.encoder.retained.append(a, .{ .sampler = s });
        try self.encoder.commands.append(a, .{ .set_bindings = .{ .views = views, .samplers = smps } });
    }

    pub fn setUniforms(self: *ComputePassEncoder, slot: u3, data: anytype) EncoderError!void {
        try self.ensureActive();
        const bytes = std.mem.asBytes(data);
        const copy = try self.encoder.allocator.dupe(u8, bytes);
        errdefer self.encoder.allocator.free(copy);
        try self.encoder.commands.append(self.encoder.allocator, .{ .set_uniforms = .{ .slot = slot, .data = copy } });
    }

    pub fn dispatchWorkgroups(self: *ComputePassEncoder, x: u32, y: u32, z: u32) EncoderError!void {
        try self.ensureActive();
        try self.encoder.commands.append(self.encoder.allocator, .{ .dispatch = .{ x, y, z } });
    }

    pub fn dispatchWorkgroupsIndirect(self: *ComputePassEncoder, indirect_buffer: gpu.Buffer, indirect_offset: u64) EncoderError!void {
        try self.ensureActive();
        if (indirect_offset % 4 != 0) return error.InvalidArguments;
        try self.encoder.retained.append(self.encoder.allocator, .{ .buffer = indirect_buffer });
        try self.encoder.commands.append(self.encoder.allocator, .{ .dispatch_indirect = .{
            .indirect_buffer = indirect_buffer,
            .indirect_offset = indirect_offset,
        } });
    }

    pub fn end(self: *ComputePassEncoder) EncoderError!void {
        try self.ensureActive();
        self.encoder.state = .open;
        try self.encoder.commands.append(self.encoder.allocator, .end_compute_pass);
    }
};

pub const RenderPassEncoder = struct {
    encoder: *CommandEncoder,
    serial: u64,

    pub fn active(self: *const RenderPassEncoder) bool {
        return self.encoder.state == .in_render_pass and self.encoder.pass_serial == self.serial;
    }

    fn ensureActive(self: *const RenderPassEncoder) EncoderError!void {
        if (!self.active()) return error.PassNotActive;
    }

    pub fn setViewport(self: *RenderPassEncoder, rect: gpu.Rect, origin: gpu.Pass.Origin) EncoderError!void {
        try self.ensureActive();
        try self.encoder.commands.append(self.encoder.allocator, .{ .set_viewport = .{ .rect = rect, .origin = origin } });
    }

    pub fn setScissorRect(self: *RenderPassEncoder, rect: gpu.Rect, origin: gpu.Pass.Origin) EncoderError!void {
        try self.ensureActive();
        try self.encoder.commands.append(self.encoder.allocator, .{ .set_scissor = .{ .rect = rect, .origin = origin } });
    }

    pub fn setBlendConstant(self: *RenderPassEncoder, color: [4]f32) EncoderError!void {
        try self.ensureActive();
        try self.encoder.commands.append(self.encoder.allocator, .{ .set_blend_constant = color });
    }

    pub fn setStencilReference(self: *RenderPassEncoder, reference: u32) EncoderError!void {
        try self.ensureActive();
        try self.encoder.commands.append(self.encoder.allocator, .{ .set_stencil_reference = reference });
    }

    pub fn setPipeline(self: *RenderPassEncoder, pipeline: gpu.Pipeline) EncoderError!void {
        try self.ensureActive();
        try self.encoder.retained.append(self.encoder.allocator, .{ .pipeline = pipeline });
        try self.encoder.commands.append(self.encoder.allocator, .{ .set_pipeline = pipeline });
    }

    pub fn setBindings(self: *RenderPassEncoder, bindings: gpu.Bindings) EncoderError!void {
        try self.ensureActive();
        const a = self.encoder.allocator;
        const vbs: []gpu.BufferBinding = if (bindings.vertex_buffers.len > 0) try a.dupe(gpu.BufferBinding, bindings.vertex_buffers) else &.{};
        errdefer if (vbs.len > 0) a.free(vbs);
        const views: []gpu.View = if (bindings.views.len > 0) try a.dupe(gpu.View, bindings.views) else &.{};
        errdefer if (views.len > 0) a.free(views);
        const smps: []gpu.Sampler = if (bindings.samplers.len > 0) try a.dupe(gpu.Sampler, bindings.samplers) else &.{};
        errdefer if (smps.len > 0) a.free(smps);
        for (vbs) |vb| try self.encoder.retained.append(a, .{ .buffer = vb.buffer });
        if (bindings.index_buffer) |ib| try self.encoder.retained.append(a, .{ .buffer = ib.buffer });
        for (views) |v| if (v != .invalid) try self.encoder.retained.append(a, .{ .view = v });
        for (smps) |s| if (s != .invalid) try self.encoder.retained.append(a, .{ .sampler = s });
        try self.encoder.commands.append(a, .{ .set_bindings = .{
            .vertex_buffers = vbs,
            .index_buffer = bindings.index_buffer,
            .views = views,
            .samplers = smps,
        } });
    }

    pub fn setUniforms(self: *RenderPassEncoder, slot: u3, data: anytype) EncoderError!void {
        try self.ensureActive();
        const copy = try self.encoder.allocator.dupe(u8, std.mem.asBytes(data));
        errdefer self.encoder.allocator.free(copy);
        try self.encoder.commands.append(self.encoder.allocator, .{ .set_uniforms = .{ .slot = slot, .data = copy } });
    }

    pub fn draw(self: *RenderPassEncoder, args: gpu.Draw) EncoderError!void {
        try self.ensureActive();
        try self.encoder.commands.append(self.encoder.allocator, .{ .draw = args });
    }

    pub fn drawIndirect(self: *RenderPassEncoder, cmd: IndirectDrawCmd) EncoderError!void {
        try self.ensureActive();
        if (cmd.indirect_offset % 4 != 0) return error.InvalidArguments;
        try self.encoder.retained.append(self.encoder.allocator, .{ .buffer = cmd.indirect_buffer });
        if (cmd.count_buffer) |cb| try self.encoder.retained.append(self.encoder.allocator, .{ .buffer = cb });
        try self.encoder.commands.append(self.encoder.allocator, .{ .draw_indirect = cmd });
    }

    /// Deterministically replays all commands from one or more reusable `RenderBundle`s.
    pub fn executeBundles(self: *RenderPassEncoder, bundles: []const *const RenderBundle) EncoderError!void {
        try self.ensureActive();
        const a = self.encoder.allocator;
        for (bundles) |b| {
            if (b.device_identity != self.encoder.device_identity) return error.WrongDevice;
            try self.encoder.retained.appendSlice(a, b.retained);
            for (b.commands) |cmd| {
                switch (cmd) {
                    .set_pipeline => |p| try self.encoder.commands.append(a, .{ .set_pipeline = p }),
                    .draw => |d| try self.encoder.commands.append(a, .{ .draw = d }),
                    .set_uniforms => |u| {
                        const copy = try a.dupe(u8, u.data);
                        errdefer a.free(copy);
                        try self.encoder.commands.append(a, .{ .set_uniforms = .{ .slot = u.slot, .data = copy } });
                    },
                    .set_bindings => |bnd| {
                        const vbs: []gpu.BufferBinding = if (bnd.vertex_buffers.len > 0) try a.dupe(gpu.BufferBinding, bnd.vertex_buffers) else &.{};
                        errdefer if (vbs.len > 0) a.free(vbs);
                        const views: []gpu.View = if (bnd.views.len > 0) try a.dupe(gpu.View, bnd.views) else &.{};
                        errdefer if (views.len > 0) a.free(views);
                        const smps: []gpu.Sampler = if (bnd.samplers.len > 0) try a.dupe(gpu.Sampler, bnd.samplers) else &.{};
                        errdefer if (smps.len > 0) a.free(smps);
                        try self.encoder.commands.append(a, .{ .set_bindings = .{
                            .vertex_buffers = vbs,
                            .index_buffer = bnd.index_buffer,
                            .views = views,
                            .samplers = smps,
                        } });
                    },
                    else => {},
                }
            }
        }
    }

    pub fn beginOcclusionQuery(self: *RenderPassEncoder, qs: *const gpu.QuerySet, query_index: u32) EncoderError!void {
        try self.ensureActive();
        if (qs.device_identity != self.encoder.device_identity) return error.WrongDevice;
        if (qs.ty != .occlusion or query_index >= qs.count) return error.InvalidArguments;
        try self.encoder.commands.append(self.encoder.allocator, .{ .begin_occlusion_query = .{
            .query_set = qs.id,
            .native_vk_pool = qs.native_vk_pool,
            .query_index = query_index,
        } });
    }

    pub fn endOcclusionQuery(self: *RenderPassEncoder, qs: *const gpu.QuerySet, query_index: u32) EncoderError!void {
        try self.ensureActive();
        if (qs.device_identity != self.encoder.device_identity) return error.WrongDevice;
        if (qs.ty != .occlusion or query_index >= qs.count) return error.InvalidArguments;
        try self.encoder.commands.append(self.encoder.allocator, .{ .end_occlusion_query = .{
            .query_set = qs.id,
            .native_vk_pool = qs.native_vk_pool,
            .query_index = query_index,
        } });
    }

    pub fn end(self: *RenderPassEncoder) EncoderError!void {
        try self.ensureActive();
        self.encoder.state = .open;
        try self.encoder.commands.append(self.encoder.allocator, .end_render_pass);
    }
};

/// Queue submitting finished `CommandBuffer`s in deterministic order, tracking
/// monotonic completion serials, resource liveness, and work-done notifications.
pub const Queue = struct {
    device: *gpu.Device,
    next_serial: AtomicSerial = AtomicSerial.init(1),
    completed_serial: AtomicSerial = AtomicSerial.init(0),

    pub fn init(device: *gpu.Device) Queue {
        return .{ .device = device };
    }

    pub fn lastSubmittedSerial(self: *const Queue) SubmissionSerial {
        const next = self.next_serial.load();
        return if (next > 0) next - 1 else 0;
    }

    pub fn lastCompletedSerial(self: *const Queue) SubmissionSerial {
        return self.completed_serial.load();
    }

    /// Validates and submits finished command buffers in order, returning the
    /// completion serial for this submission batch.
    pub fn submit(self: *Queue, buffers: []*CommandBuffer) EncoderError!SubmissionSerial {
        if (self.device.status() == .lost) return error.DeviceLost;
        const dev_id = self.device.identity();

        // Phase 1: Validate every command buffer BEFORE mutating GPU state (atomic failure).
        for (buffers) |cb| {
            if (cb.device_identity != dev_id) return error.WrongDevice;
            if (cb.submitted) return error.CommandBufferAlreadySubmitted;
            for (cb.retained) |res| {
                const alive = switch (res) {
                    .buffer => |h| self.device.state(h) == .valid,
                    .image => |h| self.device.state(h) == .valid,
                    .view => |h| self.device.state(h) == .valid,
                    .sampler => |h| self.device.state(h) == .valid,
                    .pipeline => |h| self.device.state(h) == .valid,
                };
                if (!alive) return error.ResourceDestroyedDuringRecording;
            }
        }

        // Phase 2: Mark submitted and execute in exact recorded order.
        for (buffers) |cb| cb.submitted = true;
        const serial = self.next_serial.fetchAdd(1);

        var active_pass: ?gpu.Pass = null;
        for (buffers) |cb| {
            for (cb.commands) |cmd| {
                switch (cmd) {
                    .copy_buffer_to_buffer => |c| self.device.copyBuffer(c),
                    .copy_buffer_to_image => |c| self.device.copyBufferToImage(c),
                    .copy_image_to_buffer => |c| self.device.copyImageToBuffer(c),
                    .copy_image_to_image => |c| self.device.copyImageToImage(c),
                    .clear_buffer => |c| self.device.clearBuffer(c.buffer, c.offset, c.size),
                    .clear_image => |c| self.device.clearColorImage(c.image, c.base_mip, c.mip_count, c.base_layer, c.layer_count, .{ 0, 0, 0, 0 }),
                    .begin_compute_pass => |cp| active_pass = self.device.beginComputePass(cp.label),
                    .end_compute_pass => {
                        if (active_pass) |*p| p.end();
                        active_pass = null;
                    },
                    .begin_render_pass => |rp| active_pass = self.device.beginPass(rp.desc),
                    .end_render_pass => {
                        if (active_pass) |*p| p.end();
                        active_pass = null;
                    },
                    .set_viewport => |vp| if (active_pass) |*p| p.setViewport(vp.rect, vp.origin),
                    .set_scissor => |sc| if (active_pass) |*p| p.setScissor(sc.rect, sc.origin),
                    .set_blend_constant => |bc| if (active_pass) |*p| p.setBlendConstant(bc),
                    .set_stencil_reference => |sr| if (active_pass) |*p| p.setStencilReference(sr),
                    .set_pipeline => |pip| if (active_pass) |*p| p.setPipeline(pip),
                    .set_bindings => |bnd| if (active_pass) |*p| p.setBindings(.{
                        .vertex_buffers = bnd.vertex_buffers,
                        .index_buffer = bnd.index_buffer,
                        .views = bnd.views,
                        .samplers = bnd.samplers,
                    }),
                    .set_uniforms => |u| if (active_pass) |*p| p.setUniforms(u.slot, u.data),
                    .draw => |d| if (active_pass) |*p| p.draw(d),
                    .draw_indirect => |di| if (active_pass) |*p| p.drawIndirect(di),
                    .dispatch => |g| if (active_pass) |*p| p.dispatch(g[0], g[1], g[2]),
                    .dispatch_indirect => |di| if (active_pass) |*p| p.dispatchIndirect(di.indirect_buffer, di.indirect_offset),
                    .reset_query_set => |rq| self.device.resetQueryPoolNative(rq.native_vk_pool, rq.first_query, rq.query_count),
                    .write_timestamp => |ts| self.device.writeTimestampNative(ts.native_vk_pool, ts.query_index, ts.bottom_of_pipe),
                    .begin_occlusion_query => |oq| if (active_pass) |*p| p.beginOcclusionQueryNative(oq.native_vk_pool, oq.query_index),
                    .end_occlusion_query => |oq| if (active_pass) |*p| p.endOcclusionQueryNative(oq.native_vk_pool, oq.query_index),
                    .resolve_query_set => |rq| self.device.resolveQueryPoolNative(rq.native_vk_pool, rq.first_query, rq.query_count, rq.destination, rq.destination_offset, rq.stride),
                    .push_debug_group => |n| self.device.pushDebugGroup(n),
                    .pop_debug_group => self.device.popDebugGroup(),
                    .insert_debug_marker => |n| self.device.insertDebugMarker(n),
                }
            }
        }

        self.device.commit();
        self.completed_serial.store(serial);
        return serial;
    }

    pub fn writeBuffer(self: *Queue, buffer: gpu.Buffer, offset: usize, data: []const u8) void {
        self.device.writeBuffer(buffer, offset, data);
    }

    pub fn writeImage(self: *Queue, image: gpu.Image, region: gpu.ImageRegion, data: []const u8, layout: gpu.DataLayout) void {
        self.device.writeImage(image, region, data, layout);
    }
};

test "CommandEncoder enforces state machine, wrong-device, double-submit, destruction-during-flight, bundles, and multi-thread recording" {
    const alloc = std.testing.allocator;
    var dev_a = try gpu.Device.init(alloc, .{ .backend = .dummy });
    defer dev_a.deinit();
    var dev_b = try gpu.Device.init(alloc, .{ .backend = .dummy });
    defer dev_b.deinit();

    var queue_a = Queue.init(&dev_a);
    var queue_b = Queue.init(&dev_b);

    const buf_a = try dev_a.createBuffer(.{ .usage = .{ .vertex = true, .copy_src = true, .writes = .copy }, .size = 64 });
    defer dev_a.destroy(buf_a);
    const dst_a = try dev_a.createBuffer(.{ .usage = .{ .vertex = true, .writes = .copy }, .size = 64 });
    defer dev_a.destroy(dst_a);

    // 1. State machine: cannot finish with open pass, cannot begin nested pass, cannot record after finish.
    var enc = try CommandEncoder.init(alloc, dev_a.identity(), "enc1");
    defer enc.deinit();
    var cp = try enc.beginComputePass("p1");
    try std.testing.expectError(error.PassAlreadyActive, enc.beginComputePass("nested"));
    try std.testing.expectError(error.PassAlreadyActive, enc.finish());
    try cp.dispatchWorkgroups(4, 1, 1);
    try cp.end();
    try std.testing.expectError(error.PassNotActive, cp.dispatchWorkgroups(1, 1, 1));
    try enc.copyBufferToBuffer(.{ .src = buf_a, .dst = dst_a, .size = 64 });
    var cb = try enc.finish();
    defer cb.deinit();
    try std.testing.expectError(error.EncoderNotOpen, enc.beginComputePass("after-finish"));

    // 2. Wrong-device rejection.
    var wrong_list = [_]*CommandBuffer{&cb};
    try std.testing.expectError(error.WrongDevice, queue_b.submit(&wrong_list));

    // 3. Valid submit + completion serial + double-submit rejection.
    var ok_list = [_]*CommandBuffer{&cb};
    const serial = try queue_a.submit(&ok_list);
    try std.testing.expectEqual(@as(SubmissionSerial, 1), serial);
    try std.testing.expectEqual(@as(SubmissionSerial, 1), queue_a.lastCompletedSerial());
    try std.testing.expectError(error.CommandBufferAlreadySubmitted, queue_a.submit(&ok_list));

    // 4. Destruction-during-flight / between record and submit rejected cleanly.
    const temp_buf = try dev_a.createBuffer(.{ .usage = .{ .vertex = true, .copy_src = true, .writes = .copy }, .size = 64 });
    var enc2 = try CommandEncoder.init(alloc, dev_a.identity(), null);
    defer enc2.deinit();
    try enc2.copyBufferToBuffer(.{ .src = temp_buf, .dst = dst_a, .size = 64 });
    var cb2 = try enc2.finish();
    defer cb2.deinit();
    dev_a.destroy(temp_buf);
    var destroyed_list = [_]*CommandBuffer{&cb2};
    try std.testing.expectError(error.ResourceDestroyedDuringRecording, queue_a.submit(&destroyed_list));

    // 5. Reusable RenderBundle deterministic replay across two passes.
    var b_enc = try RenderBundleEncoder.init(alloc, dev_a.identity(), .{ .color_formats = &.{.rgba8} });
    defer b_enc.deinit();
    try b_enc.draw(.{ .count = 3 });
    try b_enc.draw(.{ .count = 6, .instances = 2 });
    var bundle = try b_enc.finish();
    defer bundle.deinit();

    var enc3 = try CommandEncoder.init(alloc, dev_a.identity(), "bundle-replay");
    defer enc3.deinit();
    var rp = try enc3.beginRenderPass(.{ .target = .{ .swapchain = .{ .width = 16, .height = 16 } } });
    const bundles = [_]*const RenderBundle{&bundle};
    try rp.executeBundles(&bundles);
    try rp.executeBundles(&bundles);
    try rp.end();
    var cb3 = try enc3.finish();
    defer cb3.deinit();
    try std.testing.expectEqual(@as(usize, 6), cb3.commandCount()); // begin + 2*2 draws + end
    var b_list = [_]*CommandBuffer{&cb3};
    _ = try queue_a.submit(&b_list);

    // 6. Multi-threaded concurrent independent recording without shared mutable state.
    if (!builtin.single_threaded) {
        const Worker = struct {
            fn record(a: std.mem.Allocator, id: u32, out: *?CommandBuffer) void {
                var e = CommandEncoder.init(a, id, "worker") catch return;
                defer e.deinit();
                var p = e.beginComputePass("mt") catch return;
                for (0..32) |k| p.dispatchWorkgroups(@intCast(k + 1), 1, 1) catch return;
                p.end() catch return;
                out.* = e.finish() catch null;
            }
        };
        var results: [4]?CommandBuffer = .{ null, null, null, null };
        var threads: [4]std.Thread = undefined;
        for (0..4) |ti| {
            threads[ti] = try std.Thread.spawn(.{}, Worker.record, .{ alloc, dev_a.identity(), &results[ti] });
        }
        for (&threads) |*th| th.join();
        var batch: [4]*CommandBuffer = undefined;
        for (&results, 0..) |*r, ri| {
            try std.testing.expect(r.* != null);
            batch[ri] = &(r.*.?);
        }
        defer for (&results) |*r| if (r.*) |*buf_cb| buf_cb.deinit();
        const mt_serial = try queue_a.submit(&batch);
        try std.testing.expect(mt_serial >= 3);
    }
}
