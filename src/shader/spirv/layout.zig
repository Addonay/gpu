//! SPIR-V binding interface & pipeline layout derivation.
//!
//! Derives both a target-independent multi-set pipeline layout (matching
//! wgpu/Naga's descriptor set model) and a compatibility `gpu.ShaderDesc`
//! (set 0 uniforms, set 1 views/samplers) directly from SPIR-V reflection,
//! rejecting malformed bytecode, missing/ambiguous entry points, invalid
//! workgroup sizes, conflicting slots, and unsupported layouts with structured
//! diagnostics.
const std = @import("std");
const gpu = @import("../../root.zig");
const spec = @import("spec.zig");
const types = @import("types.zig");
const reflect = @import("reflect.zig");
const module_builder = @import("module.zig");

pub const DeriveError = error{
    MalformedSpirv,
    MissingEntryPoint,
    AmbiguousEntryPoint,
    WrongExecutionModel,
    InvalidWorkgroupSize,
    MissingBindingDecoration,
    ConflictingBindingSlot,
    UnsupportedLayout,
    OutOfMemory,
};

pub const DeriveOptions = struct {
    /// Optional explicit entry point name; null auto-selects when there is
    /// exactly one compute entry point in the module.
    entry_point: ?[]const u8 = null,
    /// Optional shader debug label forwarded to `gpu.ShaderDesc`.
    label: ?[:0]const u8 = null,
    /// When true (default), require that every binding fits the compatibility
    /// two-set `gpu.ShaderDesc` ABI (set 0 uniform buffers, set 1 views/samplers).
    /// When false, `derivePipelineLayout` allows arbitrary sets 0..max_sets.
    require_shader_desc_compat: bool = true,
    /// Maximum supported descriptor sets for general pipeline layout derivation.
    max_descriptor_sets: u32 = 4,
};

pub const StageMask = packed struct(u8) {
    vertex: bool = false,
    fragment: bool = false,
    compute: bool = false,
    task: bool = false,
    mesh: bool = false,
    ray_gen: bool = false,
    _pad: u2 = 0,
};

pub const DerivedBinding = struct {
    set: u32,
    binding: u32,
    var_id: u32,
    name: ?[]const u8 = null,
    resource_kind: types.ResourceKind,
    access: types.StorageAccess,
    min_binding_size: u64 = 0,
    element_stride: u32 = 0,
    member_offsets: []u32 = &.{},
    stage: StageMask = .{},
    image_dim: ?spec.Dim = null,
    image_arrayed: bool = false,
    image_multisampled: bool = false,
    image_depth: bool = false,
    image_sample_kind: ?types.SampleKind = null,
    image_format: ?spec.ImageFormat = null,
    is_comparison_sampler: bool = false,
    array_len: ?u32 = null,
    is_runtime_array: bool = false,
    /// Assigned compatibility `gpu.ShaderDesc` slots when lowered.
    view_slot: ?u5 = null,
    uniform_slot: ?u3 = null,
    sampler_slot: ?u4 = null,
};

pub const DerivedBindGroupLayout = struct {
    set: u32,
    /// Slice into parent `bindings` array covering all bindings in this set.
    entries: []const DerivedBinding,
};

/// Derived compute shader interface and pipeline layout owned by the caller's
/// allocator. Call `deinit()` once done (after `Device.createShader` copies
/// descriptor data).
pub const ComputeInterface = struct {
    allocator: std.mem.Allocator,
    entry_point: [:0]u8,
    execution_model: spec.ExecutionModel,
    workgroup_size: [3]u32,
    bindings: []DerivedBinding,
    groups: []DerivedBindGroupLayout,
    uniform_blocks: []gpu.ShaderUniformBlock,
    views: []gpu.ShaderView,
    samplers: []gpu.ShaderSampler,
    texture_sampler_pairs: []gpu.TextureSamplerPair,
    shader_desc_compatible: bool,

    pub fn deinit(self: *ComputeInterface) void {
        self.allocator.free(self.entry_point);
        for (self.bindings) |b| {
            if (b.name) |n| self.allocator.free(n);
            if (b.member_offsets.len > 0) self.allocator.free(b.member_offsets);
        }
        self.allocator.free(self.bindings);
        self.allocator.free(self.groups);
        self.allocator.free(self.uniform_blocks);
        self.allocator.free(self.views);
        self.allocator.free(self.samplers);
        self.allocator.free(self.texture_sampler_pairs);
        self.* = undefined;
    }

    pub fn findBinding(self: *const ComputeInterface, set: u32, binding: u32) ?DerivedBinding {
        for (self.bindings) |b| {
            if (b.set == set and b.binding == binding) return b;
        }
        return null;
    }

    pub fn viewSlotFor(self: *const ComputeInterface, set: u32, binding: u32) ?u5 {
        const b = self.findBinding(set, binding) orelse return null;
        return b.view_slot;
    }

    pub fn uniformSlotFor(self: *const ComputeInterface, set: u32, binding: u32) ?u3 {
        const b = self.findBinding(set, binding) orelse return null;
        return b.uniform_slot;
    }

    pub fn samplerSlotFor(self: *const ComputeInterface, set: u32, binding: u32) ?u4 {
        const b = self.findBinding(set, binding) orelse return null;
        return b.sampler_slot;
    }

    pub fn bindGroupLayout(self: *const ComputeInterface, group_index: u32) ?DerivedBindGroupLayout {
        if (group_index >= self.groups.len) return null;
        return self.groups[group_index];
    }

    /// Build a `gpu.ShaderDesc` borrowing slices from `self` and `bytecode`.
    /// Valid until `self.deinit()` and `bytecode` release.
    pub fn shaderDesc(self: *const ComputeInterface, bytecode: []const u8, label: ?[:0]const u8) gpu.ShaderDesc {
        return .{
            .stages = .{ .compute = .{
                .function = .{
                    .code = .{ .bytecode = bytecode },
                    .entry = self.entry_point,
                },
                .threads_per_threadgroup = self.workgroup_size,
            } },
            .uniform_blocks = self.uniform_blocks,
            .views = self.views,
            .samplers = self.samplers,
            .texture_sampler_pairs = self.texture_sampler_pairs,
            .label = label,
        };
    }

    /// Verifies that a host Zig `extern struct` matches the reflected SPIR-V
    /// uniform block ABI (resource kind, member count, every member byte offset,
    /// and minimum block size).
    pub fn checkHostUniformAbi(self: *const ComputeInterface, comptime HostType: type, set: u32, binding: u32) AbiCheckError!void {
        const b = self.findBinding(set, binding) orelse return error.BindingNotFound;
        return checkDerivedUniformAbi(HostType, b);
    }

    /// Verifies that a host Zig element type matches the reflected SPIR-V
    /// storage buffer element stride (or block size for non-array storage structs).
    pub fn checkHostStorageAbi(self: *const ComputeInterface, comptime HostElem: type, set: u32, binding: u32) AbiCheckError!void {
        const b = self.findBinding(set, binding) orelse return error.BindingNotFound;
        return checkDerivedStorageAbi(HostElem, b);
    }
};

pub const AbiCheckError = error{
    BindingNotFound,
    WrongResourceKind,
    SizeMismatch,
    MemberCountMismatch,
    MemberOffsetMismatch,
    StrideMismatch,
};

pub fn checkDerivedUniformAbi(comptime HostType: type, b: DerivedBinding) AbiCheckError!void {
    const ti = @typeInfo(HostType);
    if (ti != .@"struct" or ti.@"struct".layout != .@"extern") {
        @compileError("Host uniform ABI type must be an `extern struct`: " ++ @typeName(HostType));
    }
    if (b.resource_kind != .uniform_buffer) return error.WrongResourceKind;
    if (b.min_binding_size > 0 and @sizeOf(HostType) < b.min_binding_size) {
        return error.SizeMismatch;
    }
    if (b.member_offsets.len > 0) {
        const field_names = ti.@"struct".field_names;
        if (b.member_offsets.len != field_names.len) return error.MemberCountMismatch;
        inline for (field_names, 0..) |fname, fi| {
            if (b.member_offsets[fi] != @offsetOf(HostType, fname)) {
                return error.MemberOffsetMismatch;
            }
        }
        if (b.min_binding_size > 0 and field_names.len > 0) {
            const last_name = field_names[field_names.len - 1];
            const host_end = @offsetOf(HostType, last_name) + @sizeOf(@FieldType(HostType, last_name));
            if (host_end != b.min_binding_size and @sizeOf(HostType) != b.min_binding_size) {
                return error.SizeMismatch;
            }
        }
    }
}

pub fn checkDerivedStorageAbi(comptime HostElem: type, b: DerivedBinding) AbiCheckError!void {
    if (b.resource_kind != .storage_buffer) return error.WrongResourceKind;
    if (b.element_stride > 0) {
        if (b.element_stride != @sizeOf(HostElem)) return error.StrideMismatch;
    } else if (b.min_binding_size > 0 and b.min_binding_size != @sizeOf(HostElem)) {
        return error.SizeMismatch;
    }
}

/// Verifies a host `extern struct` directly against any reflected SPIR-V module
/// (compute, vertex, or fragment) at `(set, binding)`.
pub fn checkModuleUniformAbi(comptime HostType: type, mod: *const types.ModuleReflection, set: u32, binding: u32) AbiCheckError!void {
    const rb = mod.findBinding(set, binding) orelse return error.BindingNotFound;
    return checkDerivedUniformAbi(HostType, .{
        .set = rb.set,
        .binding = rb.binding,
        .var_id = rb.var_id,
        .resource_kind = rb.resource_kind,
        .access = rb.access,
        .min_binding_size = rb.min_binding_size,
        .element_stride = rb.element_stride,
        .member_offsets = rb.member_offsets,
    });
}

/// Verifies a host storage element type directly against any reflected SPIR-V module.
pub fn checkModuleStorageAbi(comptime HostElem: type, mod: *const types.ModuleReflection, set: u32, binding: u32) AbiCheckError!void {
    const rb = mod.findBinding(set, binding) orelse return error.BindingNotFound;
    return checkDerivedStorageAbi(HostElem, .{
        .set = rb.set,
        .binding = rb.binding,
        .var_id = rb.var_id,
        .resource_kind = rb.resource_kind,
        .access = rb.access,
        .min_binding_size = rb.min_binding_size,
        .element_stride = rb.element_stride,
        .member_offsets = rb.member_offsets,
    });
}

fn setDiag(
    diag: ?*types.Diagnostic,
    kind: types.DiagnosticKind,
    id: ?u32,
    set: ?u32,
    binding: ?u32,
    detail: []const u8,
) void {
    if (diag) |d| {
        d.* = .{
            .kind = kind,
            .id = id,
            .set = set,
            .binding = binding,
            .detail = detail,
        };
    }
}

fn bindingLessThan(_: void, a: DerivedBinding, b: DerivedBinding) bool {
    if (a.set != b.set) return a.set < b.set;
    if (a.binding != b.binding) return a.binding < b.binding;
    return a.var_id < b.var_id;
}

fn mapImageType(dim: spec.Dim, arrayed: bool) ?gpu.ImageType {
    return switch (dim) {
        .@"2d" => if (arrayed) .array else .@"2d",
        .cube => if (arrayed) null else .cube,
        .@"3d" => if (arrayed) null else .@"3d",
        else => null,
    };
}

fn mapSampleType(kind: types.SampleKind) gpu.ImageSampleType {
    return switch (kind) {
        .float => .float,
        .sint => .sint,
        .uint => .uint,
        .depth => .depth,
    };
}

pub fn mapStorageImageFormat(fmt: spec.ImageFormat) ?gpu.PixelFormat {
    return switch (fmt) {
        .rgba32f => .rgba32f,
        .rgba16f => .rgba16f,
        .r32f => .r32f,
        .rgba8 => .rgba8,
        .rgba8_snorm => .rgba8sn,
        .rg32f => .rg32f,
        .rg16f => .rg16f,
        .r11f_g11f_b10f => .rg11b10f,
        .r16f => .r16f,
        .rgba16 => .rgba16,
        .rgb10a2 => .rgb10a2,
        .rg16 => .rg16,
        .rg8 => .rg8,
        .r16 => .r16,
        .r8 => .r8,
        .rgba16_snorm => .rgba16sn,
        .rg16_snorm => .rg16sn,
        .rg8_snorm => .rg8sn,
        .r16_snorm => .r16sn,
        .r8_snorm => .r8sn,
        .rgba32i => .rgba32si,
        .rgba16i => .rgba16si,
        .rgba8i => .rgba8si,
        .r32i => .r32si,
        .rg32i => .rg32si,
        .rg16i => .rg16si,
        .rg8i => .rg8si,
        .r16i => .r16si,
        .r8i => .r8si,
        .rgba32ui => .rgba32ui,
        .rgba16ui => .rgba16ui,
        .rgba8ui => .rgba8ui,
        .r32ui => .r32ui,
        .rg32ui => .rg32ui,
        .rg16ui => .rg16ui,
        .rg8ui => .rg8ui,
        .r16ui => .r16ui,
        .r8ui => .r8ui,
        else => null,
    };
}

/// Derive a compute shader's entry point, workgroup dimensions, multi-set
/// pipeline layout, and (when `options.require_shader_desc_compat` is true)
/// its `gpu.ShaderDesc` binding arrays from raw SPIR-V bytes.
pub fn deriveComputeInterface(
    allocator: std.mem.Allocator,
    spirv_bytes: []const u8,
    options: DeriveOptions,
    diag: ?*types.Diagnostic,
) DeriveError!ComputeInterface {
    var mod = reflect.reflectBytes(allocator, spirv_bytes, diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSpirv => return error.MalformedSpirv,
    };
    defer mod.deinit();

    return deriveComputeInterfaceFromReflection(allocator, &mod, options, diag);
}

pub fn deriveComputeInterfaceFromReflection(
    allocator: std.mem.Allocator,
    mod: *const types.ModuleReflection,
    options: DeriveOptions,
    diag: ?*types.Diagnostic,
) DeriveError!ComputeInterface {
    // 1. Select compute entry point.
    var selected: ?types.ReflectedEntry = null;
    if (options.entry_point) |wanted| {
        for (mod.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, wanted)) {
                if (entry.model != .gl_compute) {
                    setDiag(diag, .entry_point_not_compute, entry.func_id, null, null, "selected entry point is not a GLCompute shader");
                    return error.WrongExecutionModel;
                }
                selected = entry;
                break;
            }
        }
        if (selected == null) {
            setDiag(diag, .missing_entry_point, null, null, null, "requested compute entry point not found in SPIR-V module");
            return error.MissingEntryPoint;
        }
    } else {
        var compute_count: usize = 0;
        var non_compute_seen = false;
        for (mod.entries.items) |entry| {
            if (entry.model == .gl_compute) {
                selected = entry;
                compute_count += 1;
            } else {
                non_compute_seen = true;
            }
        }
        if (compute_count == 0) {
            if (non_compute_seen) {
                setDiag(diag, .entry_point_not_compute, null, null, null, "SPIR-V module has no GLCompute entry point");
                return error.WrongExecutionModel;
            }
            setDiag(diag, .missing_entry_point, null, null, null, "SPIR-V module contains no entry points");
            return error.MissingEntryPoint;
        }
        if (compute_count > 1) {
            setDiag(diag, .ambiguous_entry_point, null, null, null, "multiple GLCompute entry points present; specify options.entry_point");
            return error.AmbiguousEntryPoint;
        }
    }

    const entry = selected.?;

    // 2. Validate workgroup dimensions.
    const wg = entry.local_size orelse {
        setDiag(diag, .missing_workgroup_size, entry.func_id, null, null, "compute entry point missing LocalSize execution mode or WorkgroupSize built-in");
        return error.InvalidWorkgroupSize;
    };
    if (wg[0] == 0 or wg[1] == 0 or wg[2] == 0) {
        setDiag(diag, .invalid_workgroup_size, entry.func_id, null, null, "compute workgroup dimensions must all be greater than zero");
        return error.InvalidWorkgroupSize;
    }

    // 3. Collect statically used resource bindings for this entry point.
    var used_set: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer used_set.deinit(allocator);
    for (entry.used_bindings) |vid| try used_set.put(allocator, vid, {});

    var derived_list: std.ArrayList(DerivedBinding) = .empty;
    errdefer {
        for (derived_list.items) |b| {
            if (b.name) |n| allocator.free(n);
            if (b.member_offsets.len > 0) allocator.free(b.member_offsets);
        }
        derived_list.deinit(allocator);
    }

    for (mod.bindings.items) |b| {
        // Ignore stage IO and workgroup shared memory; only descriptor / push-constant resources form bindings.
        switch (b.resource_kind) {
            .stage_input, .stage_output, .workgroup => continue,
            else => {},
        }
        // Only include resources used by the selected entry point (unless the module has a single entry point and no call-graph refs were recorded).
        if (mod.entries.items.len > 1 and !used_set.contains(b.var_id)) continue;
        if (entry.used_bindings.len > 0 and !used_set.contains(b.var_id)) continue;

        if (b.resource_kind == .push_constant) {
            if (options.require_shader_desc_compat) {
                setDiag(diag, .unsupported_resource_type, b.var_id, null, null, "push constants are not representable in compatibility ShaderDesc");
                return error.UnsupportedLayout;
            }
            continue;
        }
        if (b.resource_kind == .unknown) {
            setDiag(diag, .unsupported_resource_type, b.var_id, b.set, b.binding, "unrecognized SPIR-V resource variable type");
            return error.UnsupportedLayout;
        }
        if (!b.has_set or !b.has_binding) {
            setDiag(diag, .missing_binding_decoration, b.var_id, if (b.has_set) b.set else null, if (b.has_binding) b.binding else null, "resource variable missing DescriptorSet or Binding decoration");
            return error.MissingBindingDecoration;
        }
        if (b.set >= options.max_descriptor_sets) {
            setDiag(diag, .unsupported_descriptor_set, b.var_id, b.set, b.binding, "descriptor set index exceeds configured limit");
            return error.UnsupportedLayout;
        }

        const name_copy: ?[]u8 = if (b.name) |n| try allocator.dupe(u8, n) else null;
        errdefer if (name_copy) |n| allocator.free(n);
        const offsets_copy: []u32 = if (b.member_offsets.len > 0) try allocator.dupe(u32, b.member_offsets) else &.{};
        errdefer if (offsets_copy.len > 0) allocator.free(offsets_copy);

        try derived_list.append(allocator, .{
            .set = b.set,
            .binding = b.binding,
            .var_id = b.var_id,
            .name = name_copy,
            .resource_kind = b.resource_kind,
            .access = b.access,
            .min_binding_size = b.min_binding_size,
            .element_stride = b.element_stride,
            .member_offsets = offsets_copy,
            .stage = .{ .compute = true },
            .image_dim = b.image_dim,
            .image_arrayed = b.image_arrayed,
            .image_multisampled = b.image_multisampled,
            .image_depth = b.image_depth,
            .image_sample_kind = b.image_sample_kind,
            .image_format = b.image_format,
            .is_comparison_sampler = b.is_comparison_sampler,
            .array_len = b.array_len,
            .is_runtime_array = b.is_runtime_array,
        });
    }

    // 4. Sort deterministically by (set, binding) and reject conflicting slots.
    std.mem.sort(DerivedBinding, derived_list.items, {}, bindingLessThan);
    for (derived_list.items, 0..) |cur, idx| {
        if (idx > 0) {
            const prev = derived_list.items[idx - 1];
            if (prev.set == cur.set and prev.binding == cur.binding) {
                setDiag(diag, .conflicting_binding_slot, cur.var_id, cur.set, cur.binding, "duplicate (set, binding) slot collision in compute shader");
                return error.ConflictingBindingSlot;
            }
        }
    }

    // 5. Lower to compatibility gpu.ShaderDesc arrays (set 0 = UBs, set 1 = views/samplers).
    var ub_list: std.ArrayList(gpu.ShaderUniformBlock) = .empty;
    errdefer ub_list.deinit(allocator);
    var view_list: std.ArrayList(gpu.ShaderView) = .empty;
    errdefer view_list.deinit(allocator);
    var smp_list: std.ArrayList(gpu.ShaderSampler) = .empty;
    errdefer smp_list.deinit(allocator);
    var pair_list: std.ArrayList(gpu.TextureSamplerPair) = .empty;
    errdefer pair_list.deinit(allocator);

    var compat = true;
    for (derived_list.items) |*b| {
        if (b.array_len != null or b.is_runtime_array) {
            compat = false;
            if (options.require_shader_desc_compat) {
                setDiag(diag, .unsupported_resource_type, b.var_id, b.set, b.binding, "binding arrays require explicit bind group layouts rather than legacy ShaderDesc");
                return error.UnsupportedLayout;
            }
            continue;
        }
        switch (b.resource_kind) {
            .uniform_buffer => {
                if (b.set != 0) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_descriptor_set, b.var_id, b.set, b.binding, "legacy ShaderDesc requires uniform buffers in descriptor set 0");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (b.binding >= gpu.max_uniform_blocks * 2) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_binding_index, b.var_id, b.set, b.binding, "uniform buffer SPIR-V binding index exceeds legacy set 0 range (0..15)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (ub_list.items.len >= gpu.max_uniform_blocks) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .too_many_bindings, b.var_id, b.set, b.binding, "exceeded max uniform block slots (8)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                const slot: u3 = @intCast(ub_list.items.len);
                b.uniform_slot = slot;
                const ub_size: u32 = @intCast(@max(b.min_binding_size, 16));
                try ub_list.append(allocator, .{
                    .slot = slot,
                    .stage = .compute,
                    .size = ub_size,
                    .layout = .std140,
                    .bindings = .{
                        .spirv = @intCast(b.binding),
                        .wgsl = @intCast(b.binding),
                        .hlsl = @intCast(b.binding),
                        .msl = @intCast(b.binding),
                    },
                });
            },
            .storage_buffer => {
                if (b.set != 1) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_descriptor_set, b.var_id, b.set, b.binding, "legacy ShaderDesc requires storage buffers in descriptor set 1");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (b.binding >= 128) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_binding_index, b.var_id, b.set, b.binding, "storage buffer SPIR-V binding index exceeds range (0..127)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (view_list.items.len >= gpu.max_views) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .too_many_bindings, b.var_id, b.set, b.binding, "exceeded max view slots (32)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                const slot: u5 = @intCast(view_list.items.len);
                b.view_slot = slot;
                try view_list.append(allocator, .{
                    .slot = slot,
                    .stage = .compute,
                    .kind = .{ .storage_buffer = .{ .readonly = b.access == .read_only } },
                    .bindings = .{
                        .spirv = @intCast(b.binding),
                        .wgsl = @intCast(b.binding),
                        .glsl = @intCast(b.binding),
                        .hlsl = @intCast(b.binding),
                        .hlsl_uav = @intCast(b.binding),
                        .msl = @intCast(8 + slot),
                    },
                });
            },
            .storage_image => {
                if (b.set != 1) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_descriptor_set, b.var_id, b.set, b.binding, "legacy ShaderDesc requires storage images in descriptor set 1");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (b.binding >= 128) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_binding_index, b.var_id, b.set, b.binding, "storage image SPIR-V binding index exceeds range (0..127)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (view_list.items.len >= gpu.max_views) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .too_many_bindings, b.var_id, b.set, b.binding, "exceeded max view slots (32)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                const img_type = mapImageType(b.image_dim orelse .@"2d", b.image_arrayed) orelse {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_resource_type, b.var_id, b.set, b.binding, "unsupported storage image dimensionality");
                        return error.UnsupportedLayout;
                    }
                    continue;
                };
                const pix_fmt = mapStorageImageFormat(b.image_format orelse .unknown) orelse {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_storage_format, b.var_id, b.set, b.binding, "unsupported or unknown storage image format");
                        return error.UnsupportedLayout;
                    }
                    continue;
                };
                const slot: u5 = @intCast(view_list.items.len);
                b.view_slot = slot;
                try view_list.append(allocator, .{
                    .slot = slot,
                    .stage = .compute,
                    .kind = .{ .storage_image = .{
                        .image_type = img_type,
                        .access_format = pix_fmt,
                        .writeonly = b.access == .write_only,
                    } },
                    .bindings = .{
                        .spirv = @intCast(b.binding),
                        .wgsl = @intCast(b.binding),
                        .glsl = @intCast(b.binding),
                        .hlsl_uav = @intCast(b.binding),
                        .msl = @intCast(slot),
                    },
                });
            },
            .sampled_texture => {
                if (b.set != 1) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_descriptor_set, b.var_id, b.set, b.binding, "legacy ShaderDesc requires sampled textures in descriptor set 1");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (b.binding >= 128) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_binding_index, b.var_id, b.set, b.binding, "sampled texture SPIR-V binding index exceeds range (0..127)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (view_list.items.len >= gpu.max_views) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .too_many_bindings, b.var_id, b.set, b.binding, "exceeded max view slots (32)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                const img_type = mapImageType(b.image_dim orelse .@"2d", b.image_arrayed) orelse {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_resource_type, b.var_id, b.set, b.binding, "unsupported sampled texture dimensionality");
                        return error.UnsupportedLayout;
                    }
                    continue;
                };
                const slot: u5 = @intCast(view_list.items.len);
                b.view_slot = slot;
                try view_list.append(allocator, .{
                    .slot = slot,
                    .stage = .compute,
                    .kind = .{ .texture = .{
                        .image_type = img_type,
                        .sample_type = mapSampleType(b.image_sample_kind orelse .float),
                        .multisampled = b.image_multisampled,
                    } },
                    .bindings = .{
                        .spirv = @intCast(b.binding),
                        .wgsl = @intCast(b.binding),
                        .hlsl = @intCast(b.binding),
                        .msl = @intCast(slot),
                    },
                });
            },
            .sampler => {
                if (b.set != 1) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_descriptor_set, b.var_id, b.set, b.binding, "legacy ShaderDesc requires samplers in descriptor set 1");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (b.binding >= 128) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .unsupported_binding_index, b.var_id, b.set, b.binding, "sampler SPIR-V binding index exceeds range (0..127)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                if (smp_list.items.len >= gpu.max_samplers) {
                    compat = false;
                    if (options.require_shader_desc_compat) {
                        setDiag(diag, .too_many_bindings, b.var_id, b.set, b.binding, "exceeded max sampler slots (12)");
                        return error.UnsupportedLayout;
                    }
                    continue;
                }
                const slot: u4 = @intCast(smp_list.items.len);
                b.sampler_slot = slot;
                try smp_list.append(allocator, .{
                    .slot = slot,
                    .stage = .compute,
                    .type = if (b.is_comparison_sampler) .comparison else .filtering,
                    .bindings = .{
                        .spirv = @intCast(b.binding),
                        .wgsl = @intCast(b.binding),
                        .hlsl = @intCast(b.binding),
                        .msl = @intCast(slot),
                    },
                });
            },
            .combined_image_sampler, .acceleration_structure => {
                compat = false;
                if (options.require_shader_desc_compat) {
                    setDiag(diag, .unsupported_resource_type, b.var_id, b.set, b.binding, "resource type not supported by compatibility ShaderDesc");
                    return error.UnsupportedLayout;
                }
            },
            else => {},
        }
    }

    // 6. Partition sorted bindings into contiguous per-set BindGroupLayouts (0..=max_set).
    const bindings_slice = try derived_list.toOwnedSlice(allocator);
    errdefer {
        for (bindings_slice) |b| {
            if (b.name) |n| allocator.free(n);
            if (b.member_offsets.len > 0) allocator.free(b.member_offsets);
        }
        allocator.free(bindings_slice);
    }

    const num_groups: usize = if (bindings_slice.len == 0) 0 else @as(usize, bindings_slice[bindings_slice.len - 1].set) + 1;
    const groups_slice = try allocator.alloc(DerivedBindGroupLayout, num_groups);
    errdefer allocator.free(groups_slice);
    var cursor: usize = 0;
    for (0..num_groups) |gidx| {
        const start = cursor;
        while (cursor < bindings_slice.len and bindings_slice[cursor].set == gidx) : (cursor += 1) {}
        groups_slice[gidx] = .{
            .set = @intCast(gidx),
            .entries = bindings_slice[start..cursor],
        };
    }

    const entry_z = try allocator.allocSentinel(u8, entry.name.len, 0);
    errdefer allocator.free(entry_z);
    @memcpy(entry_z, entry.name);

    return .{
        .allocator = allocator,
        .entry_point = entry_z,
        .execution_model = entry.model,
        .workgroup_size = wg,
        .bindings = bindings_slice,
        .groups = groups_slice,
        .uniform_blocks = try ub_list.toOwnedSlice(allocator),
        .views = try view_list.toOwnedSlice(allocator),
        .samplers = try smp_list.toOwnedSlice(allocator),
        .texture_sampler_pairs = try pair_list.toOwnedSlice(allocator),
        .shader_desc_compatible = compat,
    };
}

// ---------------------------------------------------------------- tests

fn buildSyntheticComputeSpirv(
    allocator: std.mem.Allocator,
    opts: struct {
        entry_name: []const u8 = "main",
        model: spec.ExecutionModel = .gl_compute,
        local_size: ?[3]u32 = .{ 64, 1, 1 },
        set0: u32 = 1,
        binding0: u32 = 0,
        add_second_binding: bool = false,
        set1: u32 = 1,
        binding1: u32 = 0,
        omit_binding_dec: bool = false,
        readonly0: bool = false,
    },
) ![]align(4) u8 {
    var mb = module_builder.ModuleBuilder.init(allocator);
    defer mb.deinit();
    try mb.addCapability(.shader);
    try mb.setMemoryModel(.logical, .glsl450);

    const void_t = try mb.typeVoid();
    const u32_t = try mb.typeInt(32, false);
    const fn_t = try mb.typeFunction(void_t, &.{});
    const rt_arr = try mb.typeRuntimeArray(u32_t);
    try mb.decorate(rt_arr.raw(), .array_stride, &.{4});
    const st_t = try mb.typeStruct(&.{rt_arr});
    try mb.decorate(st_t.raw(), .block, &.{});
    try mb.memberDecorate(st_t, 0, .offset, &.{0});

    const ptr_ssbo = try mb.typePointer(.storage_buffer, st_t);
    const var0 = try mb.globalVar(ptr_ssbo, .storage_buffer);
    if (!opts.omit_binding_dec) {
        try mb.decorate(var0.raw(), .descriptor_set, &.{opts.set0});
        try mb.decorate(var0.raw(), .binding, &.{opts.binding0});
    }
    if (opts.readonly0) try mb.decorate(var0.raw(), .non_writable, &.{});

    var var1: ?types.VarId = null;
    if (opts.add_second_binding) {
        const v1 = try mb.globalVar(ptr_ssbo, .storage_buffer);
        try mb.decorate(v1.raw(), .descriptor_set, &.{opts.set1});
        try mb.decorate(v1.raw(), .binding, &.{opts.binding1});
        var1 = v1;
    }

    const fn_id = try mb.beginFunction(void_t, fn_t);
    _ = try mb.label();
    const zero = try mb.constU32(0);
    const ptr_u32 = try mb.typePointer(.storage_buffer, u32_t);
    const elem0 = try mb.accessChain(ptr_u32, var0.raw(), &.{ zero.raw(), zero.raw() });
    _ = try mb.load(u32_t, elem0.raw());
    if (var1) |v1| {
        const elem1 = try mb.accessChain(ptr_u32, v1.raw(), &.{ zero.raw(), zero.raw() });
        _ = try mb.load(u32_t, elem1.raw());
    }
    try mb.ret();
    try mb.endFunction();

    try mb.addEntryPoint(opts.model, fn_id, opts.entry_name, &.{});
    if (opts.local_size) |ls| {
        try mb.addExecutionMode(fn_id, .local_size, &ls);
    }
    return mb.finalizeBytes(allocator);
}

test "deriveComputeInterface matches hand-authored math.spv oracle" {
    const bytes = @embedFile("compare_math_spv");
    var diag: types.Diagnostic = .{};
    var iface = try deriveComputeInterface(std.testing.allocator, bytes, .{}, &diag);
    defer iface.deinit();

    try std.testing.expect(!diag.isError());
    try std.testing.expectEqualStrings("main", iface.entry_point);
    try std.testing.expectEqual(spec.ExecutionModel.gl_compute, iface.execution_model);
    try std.testing.expectEqual([3]u32{ 64, 1, 1 }, iface.workgroup_size);
    try std.testing.expectEqual(@as(usize, 0), iface.uniform_blocks.len);
    try std.testing.expectEqual(@as(usize, 1), iface.views.len);
    try std.testing.expectEqual(@as(usize, 0), iface.samplers.len);
    try std.testing.expectEqual(@as(usize, 2), iface.groups.len);
    try std.testing.expectEqual(@as(usize, 0), iface.groups[0].entries.len);
    try std.testing.expectEqual(@as(usize, 1), iface.groups[1].entries.len);

    // Exact match against hand-authored compare/main.zig ShaderView oracle:
    const v = iface.views[0];
    try std.testing.expectEqual(@as(u5, 0), v.slot);
    try std.testing.expectEqual(gpu.ShaderStage.compute, v.stage);
    try std.testing.expectEqual(false, v.kind.storage_buffer.readonly);
    try std.testing.expectEqual(@as(u8, 0), v.bindings.spirv);
    try std.testing.expectEqual(@as(?u5, 0), iface.viewSlotFor(1, 0));
    try std.testing.expectEqual(@as(u64, 4), iface.bindings[0].min_binding_size);
}

test "deriveComputeInterface rejects malformed words, missing entry, conflicting slots, and unsupported layouts" {
    const alloc = std.testing.allocator;
    var diag: types.Diagnostic = .{};

    // 1. Malformed bytecode (bad magic & unaligned length).
    try std.testing.expectError(error.MalformedSpirv, deriveComputeInterface(alloc, "not-spv", .{}, &diag));
    try std.testing.expectEqual(types.DiagnosticKind.malformed_header, diag.kind);

    diag = .{};
    try std.testing.expectError(error.MalformedSpirv, deriveComputeInterface(alloc, "01234567890123456789X", .{}, &diag));
    try std.testing.expectEqual(types.DiagnosticKind.unaligned_bytecode, diag.kind);

    // 2. Missing requested entry point.
    const math_bytes = @embedFile("compare_math_spv");
    diag = .{};
    try std.testing.expectError(error.MissingEntryPoint, deriveComputeInterface(alloc, math_bytes, .{ .entry_point = "nonexistent" }, &diag));
    try std.testing.expectEqual(types.DiagnosticKind.missing_entry_point, diag.kind);

    // 3. Wrong execution model (fragment shader passed to compute derivation).
    const frag_bytes = @embedFile("fixtures/card.frag.spv");
    diag = .{};
    try std.testing.expectError(error.WrongExecutionModel, deriveComputeInterface(alloc, frag_bytes, .{}, &diag));
    try std.testing.expectEqual(types.DiagnosticKind.entry_point_not_compute, diag.kind);

    // 4. Conflicting (set, binding) slots.
    const conflict_bytes = try buildSyntheticComputeSpirv(alloc, .{
        .set0 = 1,
        .binding0 = 3,
        .add_second_binding = true,
        .set1 = 1,
        .binding1 = 3,
    });
    defer alloc.free(conflict_bytes);
    diag = .{};
    try std.testing.expectError(error.ConflictingBindingSlot, deriveComputeInterface(alloc, conflict_bytes, .{}, &diag));
    try std.testing.expectEqual(types.DiagnosticKind.conflicting_binding_slot, diag.kind);
    try std.testing.expectEqual(@as(?u32, 1), diag.set);
    try std.testing.expectEqual(@as(?u32, 3), diag.binding);

    // 5. Unsupported descriptor set for legacy ShaderDesc (storage buffer in set 0).
    const set0_ssbo = try buildSyntheticComputeSpirv(alloc, .{ .set0 = 0, .binding0 = 0 });
    defer alloc.free(set0_ssbo);
    diag = .{};
    try std.testing.expectError(error.UnsupportedLayout, deriveComputeInterface(alloc, set0_ssbo, .{}, &diag));
    try std.testing.expectEqual(types.DiagnosticKind.unsupported_descriptor_set, diag.kind);
    // Allowed when require_shader_desc_compat = false (general multi-set layout).
    diag = .{};
    var general = try deriveComputeInterface(alloc, set0_ssbo, .{ .require_shader_desc_compat = false }, &diag);
    defer general.deinit();
    try std.testing.expect(!general.shader_desc_compatible);
    try std.testing.expectEqual(@as(usize, 1), general.groups.len);
    try std.testing.expectEqual(@as(u32, 0), general.bindings[0].set);

    // 6. Missing workgroup size.
    const no_wg = try buildSyntheticComputeSpirv(alloc, .{ .local_size = null });
    defer alloc.free(no_wg);
    diag = .{};
    try std.testing.expectError(error.InvalidWorkgroupSize, deriveComputeInterface(alloc, no_wg, .{}, &diag));
    try std.testing.expectEqual(types.DiagnosticKind.missing_workgroup_size, diag.kind);

    // 7. Missing binding decoration.
    const no_bind = try buildSyntheticComputeSpirv(alloc, .{ .omit_binding_dec = true });
    defer alloc.free(no_bind);
    diag = .{};
    try std.testing.expectError(error.MissingBindingDecoration, deriveComputeInterface(alloc, no_bind, .{}, &diag));
    try std.testing.expectEqual(types.DiagnosticKind.missing_binding_decoration, diag.kind);

    // 8. Allocation failure safety (no leaks on any OOM point).
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn run(a: std.mem.Allocator) !void {
            var d: types.Diagnostic = .{};
            var ci = try deriveComputeInterface(a, @embedFile("compare_math_spv"), .{}, &d);
            ci.deinit();
        }
    }.run, .{});
}

test "deriveComputeInterface handles second shader affine3d.spv with 3D workgroup and non-zero bindings" {
    const bytes = @embedFile("fixtures/affine3d.spv");
    var diag: types.Diagnostic = .{};
    var iface = try deriveComputeInterface(std.testing.allocator, bytes, .{}, &diag);
    defer iface.deinit();

    try std.testing.expect(!diag.isError());
    try std.testing.expectEqualStrings("main", iface.entry_point);
    try std.testing.expectEqual(spec.ExecutionModel.gl_compute, iface.execution_model);
    try std.testing.expectEqual([3]u32{ 8, 4, 2 }, iface.workgroup_size);
    try std.testing.expectEqual(@as(usize, 1), iface.uniform_blocks.len);
    try std.testing.expectEqual(@as(usize, 2), iface.views.len);

    // Uniform block at set 0, binding 2, 16 bytes (4 x u32).
    const ub = iface.uniform_blocks[0];
    try std.testing.expectEqual(@as(u3, 0), ub.slot);
    try std.testing.expectEqual(@as(u8, 2), ub.bindings.spirv);
    try std.testing.expectEqual(@as(u32, 16), ub.size);
    try std.testing.expectEqual(@as(?u3, 0), iface.uniformSlotFor(0, 2));

    // Readonly storage buffer at set 1, binding 3 -> slot 0.
    const v0 = iface.views[0];
    try std.testing.expectEqual(@as(u5, 0), v0.slot);
    try std.testing.expectEqual(@as(u8, 3), v0.bindings.spirv);
    try std.testing.expectEqual(true, v0.kind.storage_buffer.readonly);
    try std.testing.expectEqual(@as(?u5, 0), iface.viewSlotFor(1, 3));

    // Read-write storage buffer at set 1, binding 7 -> slot 1.
    const v1 = iface.views[1];
    try std.testing.expectEqual(@as(u5, 1), v1.slot);
    try std.testing.expectEqual(@as(u8, 7), v1.bindings.spirv);
    try std.testing.expectEqual(false, v1.kind.storage_buffer.readonly);
    try std.testing.expectEqual(@as(?u5, 1), iface.viewSlotFor(1, 7));
}

test "checkDerivedUniformAbi and checkDerivedStorageAbi enforce exact size, member offsets, and strides" {
    const GoodUbo = extern struct {
        a: [4]f32 align(16),
        b: u32,
        c: u32,
    };
    const TailPaddedUbo = extern struct {
        a: [4]f32 align(16),
        b: u32,
    };
    const BadOffsetUbo = extern struct {
        a: [4]f32 align(16),
        b: u64,
    };
    const BadCountUbo = extern struct {
        a: [4]f32 align(16),
        bc: u64,
    };
    const BadSizeUbo = extern struct {
        a: [4]f32 align(16),
        b: u16,
    };

    var offsets2 = [_]u32{ 0, 16 };
    var offsets3 = [_]u32{ 0, 16, 20 };

    const ubo_binding: DerivedBinding = .{
        .set = 0,
        .binding = 0,
        .var_id = 1,
        .resource_kind = .uniform_buffer,
        .access = .read_only,
        .min_binding_size = 24,
        .member_offsets = &offsets3,
    };
    try checkDerivedUniformAbi(GoodUbo, ubo_binding);
    try std.testing.expectError(error.MemberCountMismatch, checkDerivedUniformAbi(BadCountUbo, ubo_binding));
    try std.testing.expectError(error.WrongResourceKind, checkDerivedStorageAbi(u32, ubo_binding));

    // Tail-aligned extern struct (32 B size, active end 20 B) matches 20 B SPIR-V block.
    const padded_binding: DerivedBinding = .{
        .set = 0,
        .binding = 1,
        .var_id = 2,
        .resource_kind = .uniform_buffer,
        .access = .read_only,
        .min_binding_size = 20,
        .member_offsets = &offsets2,
    };
    try checkDerivedUniformAbi(TailPaddedUbo, padded_binding);
    try std.testing.expectError(error.SizeMismatch, checkDerivedUniformAbi(BadOffsetUbo, padded_binding));
    try std.testing.expectError(error.SizeMismatch, checkDerivedUniformAbi(BadSizeUbo, padded_binding));

    // Member offset mismatch caught explicitly.
    var shifted_offsets = [_]u32{ 0, 20 };
    const shifted_binding: DerivedBinding = .{
        .set = 0,
        .binding = 2,
        .var_id = 3,
        .resource_kind = .uniform_buffer,
        .access = .read_only,
        .min_binding_size = 24,
        .member_offsets = &shifted_offsets,
    };
    try std.testing.expectError(error.MemberOffsetMismatch, checkDerivedUniformAbi(TailPaddedUbo, shifted_binding));

    // Storage buffer stride check.
    const sb_binding: DerivedBinding = .{
        .set = 1,
        .binding = 0,
        .var_id = 4,
        .resource_kind = .storage_buffer,
        .access = .read_write,
        .element_stride = 4,
    };
    try checkDerivedStorageAbi(u32, sb_binding);
    try std.testing.expectError(error.StrideMismatch, checkDerivedStorageAbi(u64, sb_binding));
    try std.testing.expectError(error.WrongResourceKind, checkDerivedUniformAbi(GoodUbo, sb_binding));
}
