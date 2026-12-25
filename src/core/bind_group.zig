//! Public wgpu-aligned BindGroupLayout, PipelineLayout, BindGroup, dynamic
//! offsets, binding arrays, partial binding, immediate (push-constant) ranges,
//! and automatic derivation / compatibility validation against `gpu.shader`.
const std = @import("std");
const gpu = @import("../root.zig");
const caps = @import("capabilities.zig");
const shader_pass = @import("../shader/pass.zig");
const shader_ir = @import("../shader/ir.zig");

pub const BindGroupError = error{
    DuplicateBinding,
    InvalidBindingCount,
    UnsupportedFeature,
    LimitExceeded,
    IncompatibleResourceType,
    MissingBindingEntry,
    UnexpectedBindingEntry,
    InvalidBufferOffsetAlignment,
    BufferBindingTooSmall,
    InvalidBufferUsage,
    WrongDevice,
    InvalidDynamicOffsetCount,
    InvalidImmediateSize,
    LayoutMismatch,
    OutOfMemory,
};

pub const ShaderStageFlags = packed struct(u32) {
    vertex: bool = false,
    fragment: bool = false,
    compute: bool = false,
    task: bool = false,
    mesh: bool = false,
    ray_generation: bool = false,
    any_hit: bool = false,
    closest_hit: bool = false,
    miss: bool = false,
    intersection: bool = false,
    _pad: u22 = 0,

    pub const none: ShaderStageFlags = .{};
    pub const all_graphics: ShaderStageFlags = .{ .vertex = true, .fragment = true };
    pub const all: ShaderStageFlags = .{ .vertex = true, .fragment = true, .compute = true };

    pub fn bits(self: ShaderStageFlags) u32 {
        return @bitCast(self);
    }

    pub fn contains(self: ShaderStageFlags, req: ShaderStageFlags) bool {
        return (self.bits() & req.bits()) == req.bits();
    }

    pub fn unionWith(self: ShaderStageFlags, other: ShaderStageFlags) ShaderStageFlags {
        return @bitCast(self.bits() | other.bits());
    }
};

pub const BufferBindingType = enum {
    uniform,
    storage,
    read_only_storage,
};

pub const SamplerBindingType = enum {
    filtering,
    non_filtering,
    comparison,
};

pub const TextureSampleType = enum {
    float,
    unfilterable_float,
    depth,
    sint,
    uint,
};

pub const TextureViewDimension = enum {
    d1,
    d2,
    d2_array,
    cube,
    cube_array,
    d3,
};

pub const StorageTextureAccess = enum {
    write_only,
    read_only,
    read_write,
};

pub const BindingType = union(enum) {
    buffer: struct {
        ty: BufferBindingType = .uniform,
        has_dynamic_offset: bool = false,
        min_binding_size: u64 = 0,
    },
    sampler: SamplerBindingType,
    texture: struct {
        sample_type: TextureSampleType = .float,
        view_dimension: TextureViewDimension = .d2,
        multisampled: bool = false,
    },
    storage_texture: struct {
        access: StorageTextureAccess = .write_only,
        format: gpu.PixelFormat = .rgba8,
        view_dimension: TextureViewDimension = .d2,
    },
    external_texture,
    acceleration_structure: struct {
        vertex_return: bool = false,
    },
};

pub const BindGroupLayoutEntry = struct {
    binding: u32,
    visibility: ShaderStageFlags,
    ty: BindingType,
    /// Non-null declares a binding array of `count` descriptors (requires
    /// `texture_binding_array` or `buffer_binding_array`).
    count: ?u32 = null,
    /// Allows unbound array slots (requires `partially_bound_binding_array`).
    partially_bound: bool = false,
    /// Requires `non_uniform_indexing` when indexed dynamically in shaders.
    non_uniform_indexing: bool = false,
};

pub const BindGroupLayoutDesc = struct {
    label: ?[]const u8 = null,
    entries: []const BindGroupLayoutEntry,
};

pub const BindGroupLayout = struct {
    allocator: std.mem.Allocator,
    device_identity: u32,
    entries: []BindGroupLayoutEntry,
    dynamic_uniform_count: u32 = 0,
    dynamic_storage_count: u32 = 0,
    hash: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        device_identity: u32,
        features: caps.FeatureSet,
        limits: caps.GranularLimits,
        desc: BindGroupLayoutDesc,
    ) BindGroupError!BindGroupLayout {
        if (desc.entries.len > limits.max_bindings_per_bind_group) return error.LimitExceeded;

        // Validate duplicates, features, and dynamic offsets.
        var dyn_uniform: u32 = 0;
        var dyn_storage: u32 = 0;
        for (desc.entries, 0..) |entry, i| {
            for (desc.entries[0..i]) |prev| {
                if (prev.binding == entry.binding) return error.DuplicateBinding;
            }
            if (entry.partially_bound and !features.partially_bound_binding_array) return error.UnsupportedFeature;
            if (entry.non_uniform_indexing and !features.non_uniform_indexing) return error.UnsupportedFeature;
            if (entry.count) |cnt| {
                if (cnt == 0) return error.InvalidBindingCount;
                switch (entry.ty) {
                    .texture, .sampler => if (!features.texture_binding_array) return error.UnsupportedFeature,
                    .storage_texture => if (!features.texture_binding_array or !features.storage_resource_binding_array) return error.UnsupportedFeature,
                    .buffer => |b| {
                        if (!features.buffer_binding_array) return error.UnsupportedFeature;
                        if (b.ty != .uniform and !features.storage_resource_binding_array) return error.UnsupportedFeature;
                    },
                    else => return error.UnsupportedFeature,
                }
            }
            switch (entry.ty) {
                .buffer => |b| {
                    if (b.has_dynamic_offset) {
                        if (b.ty == .uniform) dyn_uniform += 1 else dyn_storage += 1;
                    }
                    if (b.ty == .storage and entry.visibility.vertex and !features.vertex_writable_storage) {
                        return error.UnsupportedFeature;
                    }
                },
                .external_texture => if (!features.external_texture) return error.UnsupportedFeature,
                .acceleration_structure => |as| {
                    if (!features.experimental_ray_query and !features.experimental_ray_tracing_pipelines) return error.UnsupportedFeature;
                    if (as.vertex_return and !features.experimental_ray_hit_vertex_return) return error.UnsupportedFeature;
                },
                else => {},
            }
        }

        const owned = try allocator.dupe(BindGroupLayoutEntry, desc.entries);
        // Sort by binding index for deterministic hashing & compatibility matching.
        std.mem.sort(BindGroupLayoutEntry, owned, {}, struct {
            fn lt(_: void, a: BindGroupLayoutEntry, b: BindGroupLayoutEntry) bool {
                return a.binding < b.binding;
            }
        }.lt);

        var hasher = std.hash.Wyhash.init(0xB1AD_6800);
        for (owned) |e| {
            std.hash.autoHash(&hasher, e.binding);
            std.hash.autoHash(&hasher, e.visibility.bits());
            std.hash.autoHash(&hasher, std.meta.activeTag(e.ty));
            std.hash.autoHash(&hasher, e.count orelse 1);
            std.hash.autoHash(&hasher, e.partially_bound);
            switch (e.ty) {
                .buffer => |b| {
                    std.hash.autoHash(&hasher, b.ty);
                    std.hash.autoHash(&hasher, b.has_dynamic_offset);
                },
                .sampler => |s| std.hash.autoHash(&hasher, s),
                .texture => |tx| {
                    std.hash.autoHash(&hasher, tx.sample_type);
                    std.hash.autoHash(&hasher, tx.view_dimension);
                    std.hash.autoHash(&hasher, tx.multisampled);
                },
                .storage_texture => |st| {
                    std.hash.autoHash(&hasher, st.access);
                    std.hash.autoHash(&hasher, st.format);
                    std.hash.autoHash(&hasher, st.view_dimension);
                },
                else => {},
            }
        }

        return .{
            .allocator = allocator,
            .device_identity = device_identity,
            .entries = owned,
            .dynamic_uniform_count = dyn_uniform,
            .dynamic_storage_count = dyn_storage,
            .hash = hasher.final(),
        };
    }

    pub fn deinit(self: *BindGroupLayout) void {
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    pub fn findEntry(self: *const BindGroupLayout, binding: u32) ?BindGroupLayoutEntry {
        for (self.entries) |e| if (e.binding == binding) return e;
        return null;
    }

    pub fn dynamicOffsetCount(self: *const BindGroupLayout) u32 {
        return self.dynamic_uniform_count + self.dynamic_storage_count;
    }
};

pub const PipelineLayoutDesc = struct {
    label: ?[]const u8 = null,
    /// Sparse or dense bind group layouts indexed by descriptor set `0..max_bind_groups`.
    bind_group_layouts: []const ?*const BindGroupLayout = &.{},
    /// Push constant / immediate data size in bytes (must be a multiple of 4).
    immediate_size: u32 = 0,
};

pub const PipelineLayout = struct {
    allocator: std.mem.Allocator,
    device_identity: u32,
    bind_group_layouts: []?*const BindGroupLayout,
    immediate_size: u32,

    pub fn init(
        allocator: std.mem.Allocator,
        device_identity: u32,
        features: caps.FeatureSet,
        limits: caps.GranularLimits,
        desc: PipelineLayoutDesc,
    ) BindGroupError!PipelineLayout {
        if (desc.bind_group_layouts.len > limits.max_bind_groups) return error.LimitExceeded;
        if (desc.immediate_size > 0) {
            if (!features.immediates) return error.UnsupportedFeature;
            if (desc.immediate_size % 4 != 0) return error.InvalidImmediateSize;
            if (desc.immediate_size > limits.max_immediate_size) return error.LimitExceeded;
        }
        var total_dyn_u: u32 = 0;
        var total_dyn_s: u32 = 0;
        for (desc.bind_group_layouts) |maybe_bgl| {
            if (maybe_bgl) |bgl| {
                if (bgl.device_identity != device_identity) return error.WrongDevice;
                total_dyn_u += bgl.dynamic_uniform_count;
                total_dyn_s += bgl.dynamic_storage_count;
            }
        }
        if (total_dyn_u > limits.max_dynamic_uniform_buffers_per_pipeline_layout) return error.LimitExceeded;
        if (total_dyn_s > limits.max_dynamic_storage_buffers_per_pipeline_layout) return error.LimitExceeded;

        const copy = try allocator.alloc(?*const BindGroupLayout, desc.bind_group_layouts.len);
        for (desc.bind_group_layouts, 0..) |bgl, i| copy[i] = bgl;
        return .{
            .allocator = allocator,
            .device_identity = device_identity,
            .bind_group_layouts = copy,
            .immediate_size = desc.immediate_size,
        };
    }

    pub fn deinit(self: *PipelineLayout) void {
        self.allocator.free(self.bind_group_layouts);
        self.* = undefined;
    }

    /// Validates that an explicit `PipelineLayout` satisfies every binding and
    /// immediate-data requirement reflected from a compiled shader module.
    pub fn validateAgainstReflectedShader(self: *const PipelineLayout, reflected: *const shader_pass.ReflectedModule) BindGroupError!void {
        if (reflected.immediate_size > self.immediate_size) return error.LayoutMismatch;
        for (reflected.resources) |rb| {
            if (rb.group >= self.bind_group_layouts.len) return error.LayoutMismatch;
            const bgl = self.bind_group_layouts[rb.group] orelse return error.LayoutMismatch;
            const entry = bgl.findEntry(rb.binding) orelse return error.LayoutMismatch;
            switch (rb.space) {
                .uniform => switch (entry.ty) {
                    .buffer => |b| if (b.ty != .uniform) return error.LayoutMismatch,
                    else => return error.LayoutMismatch,
                },
                .storage => |acc| switch (entry.ty) {
                    .buffer => |b| {
                        if (acc.store and b.ty != .storage) return error.LayoutMismatch;
                        if (!acc.store and b.ty == .uniform) return error.LayoutMismatch;
                    },
                    else => return error.LayoutMismatch,
                },
                else => {},
            }
        }
    }
};

/// Derives per-set `BindGroupLayout`s directly from `gpu.shader.pass.ReflectedModule`
/// (supports sparse sets up to `max_bind_groups`).
pub fn deriveLayoutsFromShader(
    allocator: std.mem.Allocator,
    device_identity: u32,
    features: caps.FeatureSet,
    limits: caps.GranularLimits,
    reflected: *const shader_pass.ReflectedModule,
) BindGroupError![]?BindGroupLayout {
    var max_group: usize = 0;
    var any = false;
    for (reflected.resources) |b| {
        any = true;
        if (b.group > max_group) max_group = b.group;
    }
    if (!any) return try allocator.alloc(?BindGroupLayout, 0);
    if (max_group + 1 > limits.max_bind_groups) return error.LimitExceeded;

    const layouts = try allocator.alloc(?BindGroupLayout, max_group + 1);
    @memset(layouts, null);
    errdefer {
        for (layouts) |*l| if (l.*) |*bgl| bgl.deinit();
        allocator.free(layouts);
    }

    for (0..max_group + 1) |g| {
        var entries: std.ArrayList(BindGroupLayoutEntry) = .empty;
        defer entries.deinit(allocator);
        for (reflected.resources) |rb| {
            if (rb.group != g) continue;
            const ty: BindingType = switch (rb.space) {
                .uniform => .{ .buffer = .{ .ty = .uniform, .min_binding_size = rb.min_binding_size } },
                .storage => |acc| .{ .buffer = .{
                    .ty = if (acc.store) .storage else .read_only_storage,
                    .min_binding_size = rb.min_binding_size,
                } },
                .handle => .{ .texture = .{} },
                else => continue,
            };
            try entries.append(allocator, .{
                .binding = rb.binding,
                .visibility = .{
                    .vertex = rb.visibility.vertex,
                    .fragment = rb.visibility.fragment,
                    .compute = rb.visibility.compute,
                },
                .ty = ty,
            });
        }
        if (entries.items.len > 0) {
            layouts[g] = try BindGroupLayout.init(allocator, device_identity, features, limits, .{
                .entries = entries.items,
            });
        }
    }
    return layouts;
}

pub const BufferBindingRange = struct {
    buffer: gpu.Buffer,
    offset: u64 = 0,
    size: ?u64 = null,
};

pub const BindingResource = union(enum) {
    buffer: BufferBindingRange,
    sampler: gpu.Sampler,
    texture_view: gpu.View,
    buffer_array: []const BufferBindingRange,
    texture_view_array: []const gpu.View,
};

pub const BindGroupEntry = struct {
    binding: u32,
    resource: BindingResource,
};

pub const BindGroupDesc = struct {
    label: ?[]const u8 = null,
    layout: *const BindGroupLayout,
    entries: []const BindGroupEntry,
};

pub const BindGroup = struct {
    allocator: std.mem.Allocator,
    device_identity: u32,
    layout_hash: u64,
    dynamic_offset_count: u32,
    entries: []BindGroupEntry,

    pub fn init(
        allocator: std.mem.Allocator,
        device: *const gpu.Device,
        limits: caps.GranularLimits,
        desc: BindGroupDesc,
    ) BindGroupError!BindGroup {
        const dev_id = device.identity();
        if (desc.layout.device_identity != dev_id) return error.WrongDevice;

        // Check every provided entry against the layout.
        for (desc.entries, 0..) |entry, i| {
            for (desc.entries[0..i]) |prev| {
                if (prev.binding == entry.binding) return error.DuplicateBinding;
            }
            const layout_entry = desc.layout.findEntry(entry.binding) orelse return error.UnexpectedBindingEntry;
            try validateResource(device, limits, layout_entry, entry.resource);
        }

        // Verify all required (non-partially-bound) entries are supplied.
        for (desc.layout.entries) |le| {
            if (le.partially_bound) continue;
            var found = false;
            for (desc.entries) |e| {
                if (e.binding == le.binding) {
                    found = true;
                    break;
                }
            }
            if (!found) return error.MissingBindingEntry;
        }

        return .{
            .allocator = allocator,
            .device_identity = dev_id,
            .layout_hash = desc.layout.hash,
            .dynamic_offset_count = desc.layout.dynamicOffsetCount(),
            .entries = try allocator.dupe(BindGroupEntry, desc.entries),
        };
    }

    pub fn deinit(self: *BindGroup) void {
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    pub fn validateCompatibility(
        self: *const BindGroup,
        expected_layout: *const BindGroupLayout,
        dynamic_offsets: []const u32,
        limits: caps.GranularLimits,
    ) BindGroupError!void {
        if (self.device_identity != expected_layout.device_identity) return error.WrongDevice;
        if (self.layout_hash != expected_layout.hash) return error.LayoutMismatch;
        if (dynamic_offsets.len != self.dynamic_offset_count) return error.InvalidDynamicOffsetCount;
        var off_idx: usize = 0;
        for (expected_layout.entries) |le| {
            if (le.ty == .buffer and le.ty.buffer.has_dynamic_offset) {
                const align_req = if (le.ty.buffer.ty == .uniform)
                    limits.min_uniform_buffer_offset_alignment
                else
                    limits.min_storage_buffer_offset_alignment;
                if (align_req > 0 and dynamic_offsets[off_idx] % align_req != 0) {
                    return error.InvalidBufferOffsetAlignment;
                }
                off_idx += 1;
            }
        }
    }

    fn validateResource(
        device: *const gpu.Device,
        limits: caps.GranularLimits,
        le: BindGroupLayoutEntry,
        res: BindingResource,
    ) BindGroupError!void {
        switch (le.ty) {
            .buffer => |b| switch (res) {
                .buffer => |br| {
                    const info = device.bufferInfo(br.buffer) orelse return error.WrongDevice;
                    const align_req: u64 = if (b.ty == .uniform) limits.min_uniform_buffer_offset_alignment else limits.min_storage_buffer_offset_alignment;
                    if (align_req > 0 and br.offset % align_req != 0) return error.InvalidBufferOffsetAlignment;
                    if (br.offset > info.size) return error.BufferBindingTooSmall;
                    const eff_size = br.size orelse (info.size - br.offset);
                    if (eff_size == 0 or br.offset + eff_size > info.size) return error.BufferBindingTooSmall;
                    if (eff_size < b.min_binding_size) return error.BufferBindingTooSmall;
                    const max_bind: u64 = if (b.ty == .uniform) limits.max_uniform_buffer_binding_size else limits.max_storage_buffer_binding_size;
                    if (eff_size > max_bind) return error.LimitExceeded;
                },
                .buffer_array => |arr| {
                    const max_cnt = le.count orelse return error.IncompatibleResourceType;
                    if (!le.partially_bound and arr.len != max_cnt) return error.InvalidBindingCount;
                    if (arr.len > max_cnt) return error.InvalidBindingCount;
                },
                else => return error.IncompatibleResourceType,
            },
            .sampler => switch (res) {
                .sampler => |s| if (device.state(s) != .valid) return error.WrongDevice,
                else => return error.IncompatibleResourceType,
            },
            .texture, .storage_texture => switch (res) {
                .texture_view => |v| if (device.state(v) != .valid) return error.WrongDevice,
                .texture_view_array => |arr| {
                    const max_cnt = le.count orelse return error.IncompatibleResourceType;
                    if (!le.partially_bound and arr.len != max_cnt) return error.InvalidBindingCount;
                    if (arr.len > max_cnt) return error.InvalidBindingCount;
                },
                else => return error.IncompatibleResourceType,
            },
            else => {},
        }
    }
};

// ---------------------------------------------------------------- tests

test "BindGroupLayout, PipelineLayout, BindGroup validate dynamic offsets, sparse sets, arrays, and shader derivation" {
    const alloc = std.testing.allocator;
    var dev = try gpu.Device.init(alloc, .{ .backend = .dummy });
    defer dev.deinit();
    var other_dev = try gpu.Device.init(alloc, .{ .backend = .dummy });
    defer other_dev.deinit();

    const base_features: caps.FeatureSet = .{ .immediates = true };
    var limits = caps.GranularLimits.defaultWebgpu();
    limits.max_immediate_size = 128;

    // 1. Dynamic uniform buffer + storage buffer layout.
    var bgl0 = try BindGroupLayout.init(alloc, dev.identity(), base_features, limits, .{
        .entries = &.{
            .{ .binding = 0, .visibility = .all, .ty = .{ .buffer = .{ .ty = .uniform, .has_dynamic_offset = true, .min_binding_size = 16 } } },
        },
    });
    defer bgl0.deinit();

    // 2. Duplicate binding rejected.
    try std.testing.expectError(error.DuplicateBinding, BindGroupLayout.init(alloc, dev.identity(), base_features, limits, .{
        .entries = &.{
            .{ .binding = 2, .visibility = .all, .ty = .{ .buffer = .{ .ty = .uniform } } },
            .{ .binding = 2, .visibility = .all, .ty = .{ .sampler = .filtering } },
        },
    }));

    // 3. Binding array without feature rejected; succeeds with feature.
    try std.testing.expectError(error.UnsupportedFeature, BindGroupLayout.init(alloc, dev.identity(), base_features, limits, .{
        .entries = &.{.{ .binding = 0, .visibility = .all, .ty = .{ .texture = .{} }, .count = 4 }},
    }));
    const array_features: caps.FeatureSet = .{ .texture_binding_array = true, .partially_bound_binding_array = true };
    var arr_bgl = try BindGroupLayout.init(alloc, dev.identity(), array_features, limits, .{
        .entries = &.{.{ .binding = 0, .visibility = .all, .ty = .{ .texture = .{} }, .count = 4, .partially_bound = true }},
    });
    defer arr_bgl.deinit();

    // 4. Sparse PipelineLayout (set 0 = null, set 1 = bgl0) + immediate data validation.
    try std.testing.expectError(error.InvalidImmediateSize, PipelineLayout.init(alloc, dev.identity(), base_features, limits, .{
        .bind_group_layouts = &.{ null, &bgl0 },
        .immediate_size = 6, // not multiple of 4
    }));
    var pip_layout = try PipelineLayout.init(alloc, dev.identity(), base_features, limits, .{
        .bind_group_layouts = &.{ null, &bgl0 },
        .immediate_size = 64,
    });
    defer pip_layout.deinit();

    // 5. BindGroup alignment, min size, foreign handle, and dynamic offset checks.
    const buf = try dev.createBuffer(.{ .usage = .{ .vertex = true, .writes = .copy }, .size = 1024 });
    defer dev.destroy(buf);
    const foreign_buf = try other_dev.createBuffer(.{ .usage = .{ .vertex = true, .writes = .copy }, .size = 1024 });
    defer other_dev.destroy(foreign_buf);

    try std.testing.expectError(error.WrongDevice, BindGroup.init(alloc, &dev, limits, .{
        .layout = &bgl0,
        .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = foreign_buf } } }},
    }));
    try std.testing.expectError(error.InvalidBufferOffsetAlignment, BindGroup.init(alloc, &dev, limits, .{
        .layout = &bgl0,
        .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = buf, .offset = 16 } } }},
    }));
    try std.testing.expectError(error.BufferBindingTooSmall, BindGroup.init(alloc, &dev, limits, .{
        .layout = &bgl0,
        .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = buf, .offset = 0, .size = 8 } } }},
    }));
    try std.testing.expectError(error.MissingBindingEntry, BindGroup.init(alloc, &dev, limits, .{
        .layout = &bgl0,
        .entries = &.{},
    }));

    var bg = try BindGroup.init(alloc, &dev, limits, .{
        .layout = &bgl0,
        .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = buf, .offset = 256, .size = 64 } } }},
    });
    defer bg.deinit();
    try bg.validateCompatibility(&bgl0, &.{256}, limits);
    try std.testing.expectError(error.InvalidDynamicOffsetCount, bg.validateCompatibility(&bgl0, &.{}, limits));
    try std.testing.expectError(error.InvalidBufferOffsetAlignment, bg.validateCompatibility(&bgl0, &.{64}, limits));
    try std.testing.expectError(error.LayoutMismatch, bg.validateCompatibility(&arr_bgl, &.{256}, limits));

    // 6. Shader reflection -> automatic sparse BindGroupLayout derivation.
    const wgsl =
        \\@group(1) @binding(0) var<storage, read_write> out_buf: array<u32>;
        \\@compute @workgroup_size(64, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) { out_buf[id.x] = id.x; }
    ;
    var mod = try gpu.shader.front.wgsl.parse(alloc, wgsl, null);
    defer mod.deinit();
    const v: gpu.shader.valid.Validator = .{ .capabilities = .default_core };
    var info = try v.validate(alloc, &mod, null);
    defer info.deinit();
    var reflected = try shader_pass.reflectModule(alloc, &mod, &info);
    defer reflected.deinit();

    const derived = try deriveLayoutsFromShader(alloc, dev.identity(), base_features, limits, &reflected);
    defer {
        for (derived) |*l| if (l.*) |*b| b.deinit();
        alloc.free(derived);
    }
    try std.testing.expectEqual(@as(usize, 2), derived.len);
    try std.testing.expect(derived[0] == null);
    try std.testing.expect(derived[1] != null);
    try std.testing.expectEqual(@as(usize, 1), derived[1].?.entries.len);
    try std.testing.expectEqual(@as(u32, 0), derived[1].?.entries[0].binding);
}
