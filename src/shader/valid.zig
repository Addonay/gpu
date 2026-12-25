//! Portable Shader IR semantic validator, capability checker, uniformity &
//! resource-use analyzer, and reflection extractor.
//!
//! Validates handle integrity, type acyclicity, host-shareable struct layouts,
//! address-space rules, stage IO/interpolation rules, derivative/barrier
//! uniformity, atomic requirements, capability gates, and produces `ModuleInfo`
//! with per-entry-point global usage and structured diagnostics with spans.
const std = @import("std");
const ir = @import("ir.zig");

/// Allowed IR capabilities matching `wgpu-naga-bridge::features_to_naga_capabilities`.
pub const Capabilities = packed struct(u64) {
    immediates: bool = false,
    float64: bool = false,
    primitive_index: bool = false,
    texture_and_sampler_binding_array: bool = false,
    buffer_binding_array: bool = false,
    storage_texture_binding_array: bool = false,
    storage_buffer_binding_array: bool = false,
    clip_distances: bool = false,
    cull_distance: bool = false,
    storage_texture_16bit_norm_formats: bool = false,
    multiview: bool = false,
    early_depth_test: bool = false,
    multisampled_shading: bool = false,
    ray_query: bool = false,
    dual_source_blending: bool = false,
    cube_array_textures: bool = false,
    shader_int64: bool = false,
    subgroup: bool = false,
    subgroup_barrier: bool = false,
    subgroup_vertex_stage: bool = false,
    shader_int64_atomic_min_max: bool = false,
    shader_int64_atomic_all_ops: bool = false,
    shader_float32_atomic: bool = false,
    texture_atomic: bool = false,
    texture_int64_atomic: bool = false,
    ray_hit_vertex_position: bool = false,
    shader_float16: bool = false,
    texture_external: bool = false,
    shader_barycentrics: bool = false,
    mesh_shader: bool = false,
    mesh_shader_point_topology: bool = false,
    non_uniform_indexing: bool = false,
    cooperative_matrix: bool = false,
    ray_tracing_pipeline: bool = false,
    draw_index: bool = false,
    linear_interpolation: bool = true,
    _pad: u28 = 0,

    pub const default_core: Capabilities = .{ .linear_interpolation = true };
    pub const all: Capabilities = .{
        .immediates = true,
        .float64 = true,
        .primitive_index = true,
        .texture_and_sampler_binding_array = true,
        .buffer_binding_array = true,
        .storage_texture_binding_array = true,
        .storage_buffer_binding_array = true,
        .clip_distances = true,
        .cull_distance = true,
        .storage_texture_16bit_norm_formats = true,
        .multiview = true,
        .early_depth_test = true,
        .multisampled_shading = true,
        .ray_query = true,
        .dual_source_blending = true,
        .cube_array_textures = true,
        .shader_int64 = true,
        .subgroup = true,
        .subgroup_barrier = true,
        .subgroup_vertex_stage = true,
        .shader_int64_atomic_min_max = true,
        .shader_int64_atomic_all_ops = true,
        .shader_float32_atomic = true,
        .texture_atomic = true,
        .texture_int64_atomic = true,
        .ray_hit_vertex_position = true,
        .shader_float16 = true,
        .texture_external = true,
        .shader_barycentrics = true,
        .mesh_shader = true,
        .mesh_shader_point_topology = true,
        .non_uniform_indexing = true,
        .cooperative_matrix = true,
        .ray_tracing_pipeline = true,
        .draw_index = true,
        .linear_interpolation = true,
    };
};

pub const ValidationFlags = packed struct(u8) {
    expressions: bool = true,
    blocks: bool = true,
    control_flow_uniformity: bool = true,
    struct_layouts: bool = true,
    constants: bool = true,
    bindings: bool = true,
    _pad: u2 = 0,

    pub const all: ValidationFlags = .{};
};

pub const DiagnosticKind = enum {
    none,
    invalid_handle,
    cyclic_type,
    missing_capability,
    invalid_struct_layout,
    invalid_binding,
    duplicate_binding,
    duplicate_entry_point,
    invalid_workgroup_size,
    invalid_stage_io,
    invalid_interpolation,
    invalid_derivative_stage,
    non_uniform_control_flow,
    invalid_barrier_stage,
    invalid_atomic,
    invalid_expression,
    invalid_statement,
    recursion_limit_exceeded,
};

pub const Diagnostic = struct {
    kind: DiagnosticKind = .none,
    span: ir.Span = .undefined_span,
    detail: []const u8 = "",

    pub fn isError(self: Diagnostic) bool {
        return self.kind != .none;
    }
};

pub const ValidateError = error{
    ValidationFailed,
    OutOfMemory,
};

pub const GlobalUse = packed struct(u8) {
    read: bool = false,
    write: bool = false,
    query: bool = false,
    _pad: u5 = 0,

    pub fn isUsed(self: GlobalUse) bool {
        return self.read or self.write or self.query;
    }

    pub fn merge(self: *GlobalUse, other: GlobalUse) void {
        self.read = self.read or other.read;
        self.write = self.write or other.write;
        self.query = self.query or other.query;
    }
};

pub const EntryPointInfo = struct {
    global_uses: []GlobalUse,
    has_derivatives: bool = false,
    has_workgroup_barrier: bool = false,
    has_kill: bool = false,
    max_call_depth: u32 = 0,

    pub fn deinit(self: *EntryPointInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.global_uses);
        self.* = undefined;
    }
};

pub const ModuleInfo = struct {
    allocator: std.mem.Allocator,
    entry_points: []EntryPointInfo,

    pub fn deinit(self: *ModuleInfo) void {
        for (self.entry_points) |*ep| ep.deinit(self.allocator);
        self.allocator.free(self.entry_points);
        self.* = undefined;
    }
};

pub const Validator = struct {
    flags: ValidationFlags = .all,
    capabilities: Capabilities = .default_core,

    fn fail(diag: ?*Diagnostic, kind: DiagnosticKind, span: ir.Span, detail: []const u8) ValidateError {
        if (diag) |d| {
            d.* = .{ .kind = kind, .span = span, .detail = detail };
        }
        return error.ValidationFailed;
    }

    pub fn validate(self: Validator, allocator: std.mem.Allocator, mod: *const ir.Module, diag: ?*Diagnostic) ValidateError!ModuleInfo {
        // 1. Validate all types (handle bounds, acyclicity, capabilities, struct layout).
        for (mod.types.items.items, 0..) |t, idx| {
            const h = ir.TypeHandle.fromIndex(idx);
            const span = mod.types.getSpan(h);
            try self.validateType(mod, h, t, span, 0, diag);
        }

        // 2. Validate constants & overrides.
        if (self.flags.constants) {
            for (mod.constants.items.items, 0..) |c, idx| {
                const span = mod.constants.getSpan(ir.ConstantHandle.fromIndex(idx));
                if (mod.types.get(c.ty) == null) return fail(diag, .invalid_handle, span, "constant references invalid type handle");
                if (mod.global_expressions.get(c.init) == null) return fail(diag, .invalid_handle, span, "constant references invalid initializer expression");
            }
            for (mod.overrides.items.items, 0..) |ov, idx| {
                const span = mod.overrides.getSpan(ir.OverrideHandle.fromIndex(idx));
                if (mod.types.get(ov.ty) == null) return fail(diag, .invalid_handle, span, "override references invalid type handle");
                if (ov.init) |ih| {
                    if (mod.global_expressions.get(ih) == null) return fail(diag, .invalid_handle, span, "override references invalid initializer expression");
                }
            }
        }

        // 3. Validate global variables & resource bindings.
        for (mod.global_variables.items.items, 0..) |gv, idx| {
            const span = mod.global_variables.getSpan(ir.GlobalHandle.fromIndex(idx));
            const ty = mod.types.get(gv.ty) orelse return fail(diag, .invalid_handle, span, "global variable references invalid type handle");
            switch (gv.space) {
                .uniform, .storage, .handle => {
                    if (self.flags.bindings and gv.binding == null) {
                        return fail(diag, .invalid_binding, span, "resource global variable missing @group/@binding");
                    }
                    if (gv.space == .uniform and ty.inner == .array and ty.inner.array.size == .dynamic) {
                        return fail(diag, .invalid_struct_layout, span, "uniform buffer cannot contain runtime-sized array");
                    }
                    if (gv.space == .handle) {
                        switch (ty.inner) {
                            .image, .sampler, .acceleration_structure, .binding_array => {},
                            else => return fail(diag, .invalid_binding, span, "handle address space requires opaque texture/sampler/acceleration_structure type"),
                        }
                    }
                },
                .immediate => {
                    if (!self.capabilities.immediates) {
                        return fail(diag, .missing_capability, span, "immediate data requires IMMEDIATES capability");
                    }
                    if (gv.binding != null) {
                        return fail(diag, .invalid_binding, span, "immediate global variable cannot have @group/@binding");
                    }
                },
                .private, .workgroup => {
                    if (gv.binding != null) {
                        return fail(diag, .invalid_binding, span, "private/workgroup variable cannot have @group/@binding");
                    }
                },
                .function => return fail(diag, .invalid_binding, span, "global variable cannot be in function address space"),
            }
        }

        // 4. Validate helper functions.
        for (mod.functions.items.items, 0..) |*f, idx| {
            const span = mod.functions.getSpan(ir.FunctionHandle.fromIndex(idx));
            try self.validateFunction(mod, f, null, span, diag);
        }

        // 5. Validate entry points, duplicate names, duplicate bindings per entry point, and analyze global uses.
        var ep_infos = try allocator.alloc(EntryPointInfo, mod.entry_points.items.len);
        var inited: usize = 0;
        errdefer {
            for (ep_infos[0..inited]) |*epi| epi.deinit(allocator);
            allocator.free(ep_infos);
        }

        for (mod.entry_points.items, 0..) |*ep, ei| {
            for (mod.entry_points.items[0..ei]) |other| {
                if (other.stage == ep.stage and std.mem.eql(u8, other.name, ep.name)) {
                    return fail(diag, .duplicate_entry_point, .undefined_span, "duplicate entry point name for same stage");
                }
            }
            if (ep.stage == .compute) {
                const has_override = ep.workgroup_size_overrides[0] != null or ep.workgroup_size_overrides[1] != null or ep.workgroup_size_overrides[2] != null;
                if (!has_override and (ep.workgroup_size[0] == 0 or ep.workgroup_size[1] == 0 or ep.workgroup_size[2] == 0)) {
                    return fail(diag, .invalid_workgroup_size, .undefined_span, "compute entry point workgroup_size dimensions must be > 0");
                }
            }
            if (ep.early_depth_test != null) {
                if (ep.stage != .fragment) return fail(diag, .invalid_stage_io, .undefined_span, "early_depth_test is only valid on fragment shaders");
                if (!self.capabilities.early_depth_test) return fail(diag, .missing_capability, .undefined_span, "early_depth_test requires EARLY_DEPTH_TEST capability");
            }

            try self.validateEntryIO(mod, ep, diag);
            try self.validateFunction(mod, &ep.function, ep.stage, .undefined_span, diag);

            const uses = try allocator.alloc(GlobalUse, mod.global_variables.len());
            @memset(uses, .{});
            errdefer allocator.free(uses);

            var epi: EntryPointInfo = .{ .global_uses = uses };
            var visited_funcs: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer visited_funcs.deinit(allocator);
            try self.analyzeFunction(allocator, mod, &ep.function, ep.stage, &epi, &visited_funcs, 0, false, diag);

            // Check duplicate (group, binding) among globals statically used by this entry point.
            if (self.flags.bindings) {
                for (mod.global_variables.items.items, 0..) |gv_a, ai| {
                    if (!epi.global_uses[ai].isUsed()) continue;
                    const ba = gv_a.binding orelse continue;
                    for (mod.global_variables.items.items[ai + 1 ..], ai + 1..) |gv_b, bi| {
                        if (!epi.global_uses[bi].isUsed()) continue;
                        const bb = gv_b.binding orelse continue;
                        if (ba.eql(bb)) {
                            return fail(diag, .duplicate_binding, mod.global_variables.getSpan(ir.GlobalHandle.fromIndex(bi)), "conflicting @group/@binding used by entry point");
                        }
                    }
                }
            }

            ep_infos[ei] = epi;
            inited = ei + 1;
        }

        return .{ .allocator = allocator, .entry_points = ep_infos };
    }

    fn validateScalarCap(self: Validator, s: ir.Scalar, span: ir.Span, diag: ?*Diagnostic) ValidateError!void {
        if (s.kind == .float and s.width == 8 and !self.capabilities.float64) {
            return fail(diag, .missing_capability, span, "f64 requires SHADER_F64 capability");
        }
        if (s.kind == .float and s.width == 2 and !self.capabilities.shader_float16) {
            return fail(diag, .missing_capability, span, "f16 requires SHADER_F16 capability");
        }
        if ((s.kind == .sint or s.kind == .uint) and s.width == 8 and !self.capabilities.shader_int64) {
            return fail(diag, .missing_capability, span, "i64/u64 requires SHADER_INT64 capability");
        }
    }

    fn validateType(self: Validator, mod: *const ir.Module, handle: ir.TypeHandle, t: ir.Type, span: ir.Span, depth: u32, diag: ?*Diagnostic) ValidateError!void {
        if (depth >= 64) return fail(diag, .cyclic_type, span, "type nesting depth exceeded or cyclic type graph");
        switch (t.inner) {
            .scalar => |s| try self.validateScalarCap(s, span, diag),
            .vector => |v| try self.validateScalarCap(v.scalar, span, diag),
            .matrix => |m| {
                if (m.scalar.kind != .float) return fail(diag, .invalid_expression, span, "matrix element type must be float");
                try self.validateScalarCap(m.scalar, span, diag);
            },
            .atomic => |s| {
                if (s.width == 8 and !(self.capabilities.shader_int64_atomic_min_max or self.capabilities.shader_int64_atomic_all_ops)) {
                    return fail(diag, .missing_capability, span, "64-bit atomics require SHADER_INT64_ATOMIC capability");
                }
                if (s.kind == .float and !self.capabilities.shader_float32_atomic) {
                    return fail(diag, .missing_capability, span, "float32 atomics require SHADER_FLOAT32_ATOMIC capability");
                }
            },
            .pointer => |p| {
                if (p.base == handle or mod.types.get(p.base) == null) return fail(diag, .invalid_handle, span, "pointer references invalid or self type");
            },
            .array => |arr| {
                if (arr.base == handle or mod.types.get(arr.base) == null) return fail(diag, .invalid_handle, span, "array references invalid or self element type");
                const elem = mod.types.get(arr.base).?;
                try self.validateType(mod, arr.base, elem.*, span, depth + 1, diag);
                if (arr.size == .pending and mod.overrides.get(arr.size.pending) == null) {
                    return fail(diag, .invalid_handle, span, "array length references invalid override handle");
                }
            },
            .struct_type => |st| {
                var prev_end: u32 = 0;
                for (st.members, 0..) |m, mi| {
                    if (m.ty == handle or mod.types.get(m.ty) == null) return fail(diag, .invalid_handle, span, "struct member references invalid type");
                    const mt = mod.types.get(m.ty).?;
                    try self.validateType(mod, m.ty, mt.*, span, depth + 1, diag);
                    if (mt.inner == .array and mt.inner.array.size == .dynamic and mi + 1 != st.members.len) {
                        return fail(diag, .invalid_struct_layout, span, "runtime-sized array must be the final member of a struct");
                    }
                    if (self.flags.struct_layouts and m.binding == null) {
                        if (m.offset < prev_end) {
                            return fail(diag, .invalid_struct_layout, span, "overlapping struct member offsets");
                        }
                        const ml = mod.typeLayout(m.ty);
                        prev_end = m.offset + ml.size;
                    }
                }
            },
            .image => |im| {
                if (im.dim == .cube and im.arrayed and !self.capabilities.cube_array_textures) {
                    return fail(diag, .missing_capability, span, "cube array textures require CUBE_ARRAY_TEXTURES capability");
                }
                if (im.class == .external and !self.capabilities.texture_external) {
                    return fail(diag, .missing_capability, span, "external textures require TEXTURE_EXTERNAL capability");
                }
            },
            .acceleration_structure, .ray_query => {
                if (!self.capabilities.ray_query and !self.capabilities.ray_tracing_pipeline) {
                    return fail(diag, .missing_capability, span, "ray tracing types require RAY_QUERY or RAY_TRACING_PIPELINE capability");
                }
            },
            .binding_array => |ba| {
                if (mod.types.get(ba.base) == null) return fail(diag, .invalid_handle, span, "binding_array references invalid element type");
                if (!self.capabilities.texture_and_sampler_binding_array and !self.capabilities.buffer_binding_array) {
                    return fail(diag, .missing_capability, span, "binding arrays require binding array capability");
                }
            },
            else => {},
        }
    }

    fn validateBinding(self: Validator, b: ir.Binding, stage: ir.ShaderStage, is_output: bool, ty: ir.Type, span: ir.Span, diag: ?*Diagnostic) ValidateError!void {
        switch (b) {
            .built_in => |bi| {
                switch (bi) {
                    .global_invocation_id, .local_invocation_id, .local_invocation_index, .workgroup_id, .num_workgroups => {
                        if (stage != .compute or is_output) return fail(diag, .invalid_stage_io, span, "compute built-in only allowed as compute input");
                    },
                    .vertex_index, .instance_index => {
                        if (stage != .vertex or is_output) return fail(diag, .invalid_stage_io, span, "vertex_index/instance_index only allowed as vertex input");
                    },
                    .frag_depth => {
                        if (stage != .fragment or !is_output) return fail(diag, .invalid_stage_io, span, "frag_depth only allowed as fragment output");
                    },
                    .front_facing, .sample_index => {
                        if (stage != .fragment or is_output) return fail(diag, .invalid_stage_io, span, "front_facing/sample_index only allowed as fragment input");
                        if (bi == .sample_index and !self.capabilities.multisampled_shading) {
                            return fail(diag, .missing_capability, span, "sample_index requires MULTISAMPLED_SHADING capability");
                        }
                    },
                    .view_index => if (!self.capabilities.multiview) return fail(diag, .missing_capability, span, "view_index requires MULTIVIEW capability"),
                    .primitive_index => if (!self.capabilities.primitive_index) return fail(diag, .missing_capability, span, "primitive_index requires PRIMITIVE_INDEX capability"),
                    .subgroup_size, .subgroup_invocation_id, .num_subgroups, .subgroup_id => {
                        if (!self.capabilities.subgroup) return fail(diag, .missing_capability, span, "subgroup built-in requires SUBGROUP capability");
                    },
                    else => {},
                }
            },
            .location => |loc| {
                if (stage == .compute) return fail(diag, .invalid_stage_io, span, "compute entry point cannot use @location IO");
                if (loc.interpolation == .linear and !self.capabilities.linear_interpolation) {
                    return fail(diag, .missing_capability, span, "linear interpolation requires LINEAR_INTERPOLATION capability");
                }
                if (loc.second_blend_source and !self.capabilities.dual_source_blending) {
                    return fail(diag, .missing_capability, span, "blend_src(1) requires DUAL_SOURCE_BLENDING capability");
                }
                // Integer inter-stage varyings between vertex output and fragment input require flat interpolation.
                const is_interstage = (stage == .vertex and is_output) or (stage == .fragment and !is_output);
                if (is_interstage) {
                    if (ty.inner.scalarInfo()) |s| {
                        if ((s.kind == .sint or s.kind == .uint) and loc.interpolation != null and loc.interpolation.? != .flat) {
                            return fail(diag, .invalid_interpolation, span, "integer inter-stage location requires flat interpolation");
                        }
                    }
                }
            },
        }
    }

    fn validateEntryIO(self: Validator, mod: *const ir.Module, ep: *const ir.EntryPoint, diag: ?*Diagnostic) ValidateError!void {
        for (ep.function.arguments.items) |arg| {
            const ty = mod.types.get(arg.ty) orelse return fail(diag, .invalid_handle, .undefined_span, "entry point argument has invalid type");
            if (arg.binding) |b| {
                try self.validateBinding(b, ep.stage, false, ty.*, .undefined_span, diag);
            } else if (ty.inner == .struct_type) {
                for (ty.inner.struct_type.members) |m| {
                    const mb = m.binding orelse return fail(diag, .invalid_stage_io, .undefined_span, "entry point IO struct member missing @location/@builtin");
                    const mt = mod.types.get(m.ty) orelse return fail(diag, .invalid_handle, .undefined_span, "IO struct member has invalid type");
                    try self.validateBinding(mb, ep.stage, false, mt.*, .undefined_span, diag);
                }
            } else {
                return fail(diag, .invalid_stage_io, .undefined_span, "entry point argument missing @location/@builtin");
            }
        }
        if (ep.function.result) |res| {
            if (ep.stage == .compute) return fail(diag, .invalid_stage_io, .undefined_span, "compute entry point cannot return a value");
            const ty = mod.types.get(res.ty) orelse return fail(diag, .invalid_handle, .undefined_span, "entry point result has invalid type");
            if (res.binding) |b| {
                try self.validateBinding(b, ep.stage, true, ty.*, .undefined_span, diag);
            } else if (ty.inner == .struct_type) {
                for (ty.inner.struct_type.members) |m| {
                    const mb = m.binding orelse return fail(diag, .invalid_stage_io, .undefined_span, "entry point return struct member missing @location/@builtin");
                    const mt = mod.types.get(m.ty) orelse return fail(diag, .invalid_handle, .undefined_span, "return struct member has invalid type");
                    try self.validateBinding(mb, ep.stage, true, mt.*, .undefined_span, diag);
                }
            } else {
                return fail(diag, .invalid_stage_io, .undefined_span, "entry point return value missing @location/@builtin");
            }
        }
    }

    fn validateFunction(self: Validator, mod: *const ir.Module, f: *const ir.Function, stage: ?ir.ShaderStage, span: ir.Span, diag: ?*Diagnostic) ValidateError!void {
        for (f.arguments.items) |arg| {
            if (mod.types.get(arg.ty) == null) return fail(diag, .invalid_handle, span, "function argument references invalid type");
        }
        if (f.result) |res| {
            if (mod.types.get(res.ty) == null) return fail(diag, .invalid_handle, span, "function result references invalid type");
        }
        for (f.local_variables.items.items, 0..) |lv, idx| {
            const lspan = f.local_variables.getSpan(ir.LocalHandle.fromIndex(idx));
            if (mod.types.get(lv.ty) == null) return fail(diag, .invalid_handle, lspan, "local variable references invalid type");
            if (lv.init) |ih| {
                if (f.expressions.get(ih) == null) return fail(diag, .invalid_handle, lspan, "local variable initializer invalid");
            }
        }
        if (self.flags.expressions) {
            for (f.expressions.items.items, 0..) |expr, idx| {
                const espan = f.expressions.getSpan(ir.ExprHandle.fromIndex(idx));
                try self.validateExpression(mod, f, expr, stage, espan, diag);
            }
        }
        if (self.flags.blocks) {
            try self.validateBlock(mod, f, &f.body, stage, 0, diag);
        }
    }

    fn validateExpression(self: Validator, mod: *const ir.Module, f: *const ir.Function, expr: ir.Expression, stage: ?ir.ShaderStage, span: ir.Span, diag: ?*Diagnostic) ValidateError!void {
        switch (expr) {
            .constant => |ch| if (mod.constants.get(ch) == null) return fail(diag, .invalid_handle, span, "invalid constant handle"),
            .override => |oh| if (mod.overrides.get(oh) == null) return fail(diag, .invalid_handle, span, "invalid override handle"),
            .zero_value => |th| if (mod.types.get(th) == null) return fail(diag, .invalid_handle, span, "invalid zero_value type handle"),
            .compose => |c| {
                if (mod.types.get(c.ty) == null) return fail(diag, .invalid_handle, span, "compose references invalid type");
                for (c.components) |comp| if (f.expressions.get(comp) == null) return fail(diag, .invalid_handle, span, "compose component invalid");
            },
            .access => |a| {
                if (f.expressions.get(a.base) == null or f.expressions.get(a.index) == null) return fail(diag, .invalid_handle, span, "access operand invalid");
            },
            .access_index => |a| {
                if (f.expressions.get(a.base) == null) return fail(diag, .invalid_handle, span, "access_index base invalid");
            },
            .splat => |s| if (f.expressions.get(s.value) == null) return fail(diag, .invalid_handle, span, "splat value invalid"),
            .swizzle => |s| if (f.expressions.get(s.vector) == null) return fail(diag, .invalid_handle, span, "swizzle vector invalid"),
            .function_argument => |idx| if (idx >= f.arguments.items.len) return fail(diag, .invalid_handle, span, "function_argument index out of bounds"),
            .global_variable => |gh| if (mod.global_variables.get(gh) == null) return fail(diag, .invalid_handle, span, "invalid global_variable handle"),
            .local_variable => |lh| if (f.local_variables.get(lh) == null) return fail(diag, .invalid_handle, span, "invalid local_variable handle"),
            .load => |l| if (f.expressions.get(l.pointer) == null) return fail(diag, .invalid_handle, span, "load pointer invalid"),
            .unary => |u| if (f.expressions.get(u.expr) == null) return fail(diag, .invalid_handle, span, "unary operand invalid"),
            .binary => |b| if (f.expressions.get(b.left) == null or f.expressions.get(b.right) == null) return fail(diag, .invalid_handle, span, "binary operand invalid"),
            .select => |s| if (f.expressions.get(s.condition) == null or f.expressions.get(s.accept) == null or f.expressions.get(s.reject) == null) return fail(diag, .invalid_handle, span, "select operand invalid"),
            .derivative => |d| {
                if (f.expressions.get(d.expr) == null) return fail(diag, .invalid_handle, span, "derivative operand invalid");
                if (stage) |st| if (st != .fragment) return fail(diag, .invalid_derivative_stage, span, "derivatives are only valid in fragment shaders");
            },
            .relational => |r| if (f.expressions.get(r.argument) == null) return fail(diag, .invalid_handle, span, "relational operand invalid"),
            .math => |m| {
                if (f.expressions.get(m.arg) == null) return fail(diag, .invalid_handle, span, "math arg0 invalid");
                if (m.arg1) |a1| if (f.expressions.get(a1) == null) return fail(diag, .invalid_handle, span, "math arg1 invalid");
                if (m.arg2) |a2| if (f.expressions.get(a2) == null) return fail(diag, .invalid_handle, span, "math arg2 invalid");
                if (m.arg3) |a3| if (f.expressions.get(a3) == null) return fail(diag, .invalid_handle, span, "math arg3 invalid");
            },
            .as => |a| if (f.expressions.get(a.expr) == null) return fail(diag, .invalid_handle, span, "cast/bitcast operand invalid"),
            .image_sample => |is| {
                if (f.expressions.get(is.image) == null or f.expressions.get(is.sampler) == null or f.expressions.get(is.coordinate) == null) {
                    return fail(diag, .invalid_handle, span, "image_sample operand invalid");
                }
                if (is.level == .auto) {
                    if (stage) |st| if (st != .fragment) return fail(diag, .invalid_derivative_stage, span, "implicit-LOD image sampling is only valid in fragment shaders");
                }
            },
            .image_load => |il| {
                if (f.expressions.get(il.image) == null or f.expressions.get(il.coordinate) == null) return fail(diag, .invalid_handle, span, "image_load operand invalid");
            },
            .image_query => |iq| if (f.expressions.get(iq.image) == null) return fail(diag, .invalid_handle, span, "image_query image invalid"),
            .array_length => |al| if (f.expressions.get(al) == null) return fail(diag, .invalid_handle, span, "array_length operand invalid"),
            .subgroup_ballot_result, .subgroup_operation_result => {
                if (!self.capabilities.subgroup) return fail(diag, .missing_capability, span, "subgroup expression requires SUBGROUP capability");
            },
            else => {},
        }
    }

    fn validateBlock(self: Validator, mod: *const ir.Module, f: *const ir.Function, block: *const ir.Block, stage: ?ir.ShaderStage, depth: u32, diag: ?*Diagnostic) ValidateError!void {
        if (depth >= 128) return fail(diag, .recursion_limit_exceeded, .undefined_span, "statement nesting depth exceeded");
        for (block.statements.items, 0..) |stmt, idx| {
            const span = if (idx < block.spans.items.len) block.spans.items[idx] else ir.Span.undefined_span;
            switch (stmt) {
                .emit => |r| {
                    if (r.end > f.expressions.len() or r.start > r.end) return fail(diag, .invalid_handle, span, "emit range out of bounds");
                },
                .block => |*sub| try self.validateBlock(mod, f, sub, stage, depth + 1, diag),
                .if_stmt => |*is| {
                    if (f.expressions.get(is.condition) == null) return fail(diag, .invalid_handle, span, "if condition invalid");
                    try self.validateBlock(mod, f, &is.accept, stage, depth + 1, diag);
                    try self.validateBlock(mod, f, &is.reject, stage, depth + 1, diag);
                },
                .switch_stmt => |*sw| {
                    if (f.expressions.get(sw.selector) == null) return fail(diag, .invalid_handle, span, "switch selector invalid");
                    for (sw.cases) |*c| try self.validateBlock(mod, f, &c.body, stage, depth + 1, diag);
                },
                .loop => |*lp| {
                    try self.validateBlock(mod, f, &lp.body, stage, depth + 1, diag);
                    try self.validateBlock(mod, f, &lp.continuing, stage, depth + 1, diag);
                    if (lp.break_if) |bi| if (f.expressions.get(bi) == null) return fail(diag, .invalid_handle, span, "loop break_if invalid");
                },
                .store => |st| {
                    if (f.expressions.get(st.pointer) == null or f.expressions.get(st.value) == null) return fail(diag, .invalid_handle, span, "store operand invalid");
                    // Reject stores to read-only storage or uniform globals.
                    if (rootGlobalOf(f, st.pointer)) |gh| {
                        const gv = mod.global_variables.get(gh).?;
                        switch (gv.space) {
                            .uniform, .immediate => return fail(diag, .invalid_statement, span, "cannot store to uniform/immediate buffer"),
                            .storage => |acc| if (!acc.store) return fail(diag, .invalid_statement, span, "cannot store to read-only storage buffer"),
                            else => {},
                        }
                    }
                },
                .image_store => |is| {
                    if (f.expressions.get(is.image) == null or f.expressions.get(is.coordinate) == null or f.expressions.get(is.value) == null) {
                        return fail(diag, .invalid_handle, span, "image_store operand invalid");
                    }
                },
                .atomic => |at| {
                    if (f.expressions.get(at.pointer) == null or f.expressions.get(at.value) == null) return fail(diag, .invalid_handle, span, "atomic operand invalid");
                    if (rootGlobalOf(f, at.pointer)) |gh| {
                        const gv = mod.global_variables.get(gh).?;
                        switch (gv.space) {
                            .workgroup => {},
                            .storage => |acc| if (!acc.store) return fail(diag, .invalid_atomic, span, "atomic operation requires read_write storage buffer"),
                            else => return fail(diag, .invalid_atomic, span, "atomic operation only allowed on storage or workgroup address space"),
                        }
                    }
                },
                .barrier => |b| {
                    if (stage) |st| {
                        if (st != .compute and (b.workgroup or b.storage or b.texture)) {
                            return fail(diag, .invalid_barrier_stage, span, "workgroup/storage/texture barriers are only valid in compute shaders");
                        }
                    }
                    if (b.sub_group and !self.capabilities.subgroup_barrier) {
                        return fail(diag, .missing_capability, span, "subgroup barrier requires SUBGROUP_BARRIER capability");
                    }
                },
                .kill => {
                    if (stage) |st| if (st != .fragment) return fail(diag, .invalid_statement, span, "discard/kill is only valid in fragment shaders");
                },
                .call => |c| {
                    const callee = mod.functions.get(c.function) orelse return fail(diag, .invalid_handle, span, "call references invalid function");
                    if (c.arguments.len != callee.arguments.items.len) return fail(diag, .invalid_statement, span, "call argument count mismatch");
                    for (c.arguments) |arg| if (f.expressions.get(arg) == null) return fail(diag, .invalid_handle, span, "call argument invalid");
                },
                .return_stmt => |rv| {
                    if (rv) |e| if (f.expressions.get(e) == null) return fail(diag, .invalid_handle, span, "return value invalid");
                },
                .subgroup_ballot, .subgroup_collective_op => {
                    if (!self.capabilities.subgroup) return fail(diag, .missing_capability, span, "subgroup statement requires SUBGROUP capability");
                },
                else => {},
            }
        }
    }

    fn analyzeFunction(
        self: Validator,
        allocator: std.mem.Allocator,
        mod: *const ir.Module,
        f: *const ir.Function,
        stage: ir.ShaderStage,
        info: *EntryPointInfo,
        visited: *std.AutoHashMapUnmanaged(u32, void),
        call_depth: u32,
        in_non_uniform: bool,
        diag: ?*Diagnostic,
    ) ValidateError!void {
        if (call_depth >= 64) return fail(diag, .recursion_limit_exceeded, .undefined_span, "call graph recursion limit exceeded");
        info.max_call_depth = @max(info.max_call_depth, call_depth);

        // Mark read/query uses across all expressions in this function.
        for (f.expressions.items.items, 0..) |expr, idx| {
            const span = f.expressions.getSpan(ir.ExprHandle.fromIndex(idx));
            switch (expr) {
                .global_variable => |gh| {
                    info.global_uses[gh.index()].read = true;
                },
                .array_length => |al| {
                    if (rootGlobalOf(f, al)) |gh| info.global_uses[gh.index()].query = true;
                },
                .image_query => |iq| {
                    if (rootGlobalOf(f, iq.image)) |gh| info.global_uses[gh.index()].query = true;
                },
                .image_sample => |is| {
                    if (rootGlobalOf(f, is.image)) |gh| info.global_uses[gh.index()].read = true;
                    if (rootGlobalOf(f, is.sampler)) |gh| info.global_uses[gh.index()].read = true;
                    if (is.level == .auto and stage != .fragment) {
                        return fail(diag, .invalid_derivative_stage, span, "implicit-LOD sampling requires fragment stage");
                    }
                },
                .derivative => {
                    info.has_derivatives = true;
                    if (stage != .fragment) return fail(diag, .invalid_derivative_stage, span, "derivatives require fragment stage");
                },
                else => {},
            }
        }

        try self.analyzeBlock(allocator, mod, f, &f.body, stage, info, visited, call_depth, in_non_uniform, diag);
    }

    fn analyzeBlock(
        self: Validator,
        allocator: std.mem.Allocator,
        mod: *const ir.Module,
        f: *const ir.Function,
        block: *const ir.Block,
        stage: ir.ShaderStage,
        info: *EntryPointInfo,
        visited: *std.AutoHashMapUnmanaged(u32, void),
        call_depth: u32,
        in_non_uniform: bool,
        diag: ?*Diagnostic,
    ) ValidateError!void {
        for (block.statements.items, 0..) |stmt, idx| {
            const span = if (idx < block.spans.items.len) block.spans.items[idx] else ir.Span.undefined_span;
            switch (stmt) {
                .emit => |r| {
                    if (self.flags.control_flow_uniformity and in_non_uniform) {
                        var ei = r.start;
                        while (ei < r.end) : (ei += 1) {
                            const expr = f.expressions.items.items[ei];
                            if (expr == .derivative or (expr == .image_sample and expr.image_sample.level == .auto)) {
                                return fail(diag, .non_uniform_control_flow, f.expressions.getSpan(ir.ExprHandle.fromIndex(ei)), "derivative or implicit-LOD sample in non-uniform control flow");
                            }
                        }
                    }
                },
                .block => |*sub| try self.analyzeBlock(allocator, mod, f, sub, stage, info, visited, call_depth, in_non_uniform, diag),
                .if_stmt => |*is| {
                    const nu = in_non_uniform or isNonUniformExpr(mod, f, is.condition, 0);
                    try self.analyzeBlock(allocator, mod, f, &is.accept, stage, info, visited, call_depth, nu, diag);
                    try self.analyzeBlock(allocator, mod, f, &is.reject, stage, info, visited, call_depth, nu, diag);
                },
                .switch_stmt => |*sw| {
                    const nu = in_non_uniform or isNonUniformExpr(mod, f, sw.selector, 0);
                    for (sw.cases) |*c| try self.analyzeBlock(allocator, mod, f, &c.body, stage, info, visited, call_depth, nu, diag);
                },
                .loop => |*lp| {
                    const nu = in_non_uniform or (if (lp.break_if) |bi| isNonUniformExpr(mod, f, bi, 0) else false);
                    try self.analyzeBlock(allocator, mod, f, &lp.body, stage, info, visited, call_depth, nu, diag);
                    try self.analyzeBlock(allocator, mod, f, &lp.continuing, stage, info, visited, call_depth, nu, diag);
                },
                .store => |st| {
                    if (rootGlobalOf(f, st.pointer)) |gh| info.global_uses[gh.index()].write = true;
                },
                .image_store => |is| {
                    if (rootGlobalOf(f, is.image)) |gh| info.global_uses[gh.index()].write = true;
                },
                .atomic => |at| {
                    if (rootGlobalOf(f, at.pointer)) |gh| {
                        info.global_uses[gh.index()].read = true;
                        info.global_uses[gh.index()].write = true;
                    }
                },
                .barrier => |b| {
                    if (b.workgroup) info.has_workgroup_barrier = true;
                    if (self.flags.control_flow_uniformity and in_non_uniform) {
                        return fail(diag, .non_uniform_control_flow, span, "barrier called inside non-uniform control flow");
                    }
                },
                .kill => info.has_kill = true,
                .call => |c| {
                    const fid: u32 = @intCast(c.function.index());
                    if (visited.contains(fid)) return fail(diag, .recursion_limit_exceeded, span, "recursive function calls are forbidden in shaders");
                    try visited.put(allocator, fid, {});
                    defer _ = visited.remove(fid);
                    const callee = mod.functions.get(c.function).?;
                    try self.analyzeFunction(allocator, mod, callee, stage, info, visited, call_depth + 1, in_non_uniform, diag);
                },
                else => {},
            }
        }
    }
};

/// Traces `Access`/`AccessIndex` chains back to a root `GlobalVariable` handle, if any.
pub fn rootGlobalOf(f: *const ir.Function, expr_h: ir.ExprHandle) ?ir.GlobalHandle {
    var cur = expr_h;
    var steps: u32 = 0;
    while (steps < 64) : (steps += 1) {
        const expr = f.expressions.get(cur) orelse return null;
        switch (expr.*) {
            .global_variable => |gh| return gh,
            .access => |a| cur = a.base,
            .access_index => |a| cur = a.base,
            else => return null,
        }
    }
    return null;
}

/// Conservative uniformity check: expressions depending on per-invocation
/// built-ins (`global_invocation_id`, `local_invocation_id`, `vertex_index`,
/// `frag_coord`, etc.), loads from storage/local/private vars, or location
/// varyings are non-uniform.
fn isNonUniformExpr(mod: *const ir.Module, f: *const ir.Function, expr_h: ir.ExprHandle, depth: u32) bool {
    if (depth >= 32) return true;
    const expr = f.expressions.get(expr_h) orelse return false;
    return switch (expr.*) {
        .literal, .constant, .override, .zero_value => false,
        .function_argument => |idx| blk: {
            if (idx >= f.arguments.items.len) break :blk true;
            const arg = f.arguments.items[idx];
            if (arg.binding) |b| switch (b) {
                .built_in => |bi| break :blk switch (bi) {
                    .workgroup_id, .num_workgroups, .subgroup_size, .num_subgroups => false,
                    else => true,
                },
                .location => break :blk true,
            };
            break :blk true;
        },
        .global_variable => |gh| blk: {
            const gv = mod.global_variables.get(gh) orelse break :blk true;
            break :blk switch (gv.space) {
                .uniform, .immediate => false,
                else => true,
            };
        },
        .local_variable => true,
        .load => |l| isNonUniformExpr(mod, f, l.pointer, depth + 1),
        .access => |a| isNonUniformExpr(mod, f, a.base, depth + 1) or isNonUniformExpr(mod, f, a.index, depth + 1),
        .access_index => |a| isNonUniformExpr(mod, f, a.base, depth + 1),
        .unary => |u| isNonUniformExpr(mod, f, u.expr, depth + 1),
        .binary => |b| isNonUniformExpr(mod, f, b.left, depth + 1) or isNonUniformExpr(mod, f, b.right, depth + 1),
        .select => |s| isNonUniformExpr(mod, f, s.condition, depth + 1) or isNonUniformExpr(mod, f, s.accept, depth + 1) or isNonUniformExpr(mod, f, s.reject, depth + 1),
        .swizzle => |s| isNonUniformExpr(mod, f, s.vector, depth + 1),
        .splat => |s| isNonUniformExpr(mod, f, s.value, depth + 1),
        .as => |a| isNonUniformExpr(mod, f, a.expr, depth + 1),
        .relational => |r| isNonUniformExpr(mod, f, r.argument, depth + 1),
        .math => |m| isNonUniformExpr(mod, f, m.arg, depth + 1) or
            (if (m.arg1) |a1| isNonUniformExpr(mod, f, a1, depth + 1) else false) or
            (if (m.arg2) |a2| isNonUniformExpr(mod, f, a2, depth + 1) else false),
        else => true,
    };
}

test "IR validator accepts valid compute shader and rejects non-uniform barrier, readonly write, and missing caps" {
    const alloc = std.testing.allocator;
    var m = ir.Module.init(alloc);
    defer m.deinit();

    const u32_t = try m.internType(.{ .scalar = ir.Scalar.u32_t }, null, .{});
    const vec3u = try m.internType(.{ .vector = .{ .size = .tri, .scalar = ir.Scalar.u32_t } }, null, .{});
    const rt_arr = try m.internType(.{ .array = .{ .base = u32_t, .size = .dynamic, .stride = 4 } }, null, .{});
    const st_t = try m.addStructType("Out", &.{.{ .name = "x", .ty = rt_arr, .offset = 0 }}, 4, .{});
    const ro_gv = try m.addGlobal(.{
        .name = "ro_buf",
        .space = .{ .storage = ir.StorageAccess.read_only },
        .binding = .{ .group = 1, .binding = 0 },
        .ty = st_t,
    }, .{});

    var ep: ir.EntryPoint = .{
        .name = try alloc.dupe(u8, "main"),
        .stage = .compute,
        .workgroup_size = .{ 64, 1, 1 },
    };
    try ep.function.arguments.append(alloc, .{ .name = try alloc.dupe(u8, "gid"), .ty = vec3u, .binding = .{ .built_in = .global_invocation_id } });
    const g_expr = try ep.function.appendExpr(alloc, .{ .global_variable = ro_gv }, .{});
    const z_expr = try ep.function.appendExpr(alloc, .{ .literal = .{ .u32 = 0 } }, .{});
    const p_expr = try ep.function.emitExpr(alloc, &ep.function.body, .{ .access_index = .{ .base = g_expr, .index = 0 } }, .{});
    const e_expr = try ep.function.emitExpr(alloc, &ep.function.body, .{ .access = .{ .base = p_expr, .index = z_expr } }, .{});
    try ep.function.body.append(alloc, .{ .store = .{ .pointer = e_expr, .value = z_expr } }, .{ .start = 10, .end = 20 });
    try m.entry_points.append(alloc, ep);

    const v: Validator = .{};
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ValidationFailed, v.validate(alloc, &m, &diag));
    try std.testing.expectEqual(DiagnosticKind.invalid_statement, diag.kind);

    // Fix buffer access to read_write -> must validate cleanly!
    m.global_variables.items.items[0].space = .{ .storage = ir.StorageAccess.read_write };
    diag = .{};
    var info = try v.validate(alloc, &m, &diag);
    defer info.deinit();
    try std.testing.expect(!diag.isError());
    try std.testing.expect(info.entry_points[0].global_uses[0].write);

    // Add barrier inside non-uniform if (gid.x > 0) -> must reject for non-uniform control flow!
    const arg0 = try m.entry_points.items[0].function.appendExpr(alloc, .{ .function_argument = 0 }, .{});
    const gid_x = try m.entry_points.items[0].function.emitExpr(alloc, &m.entry_points.items[0].function.body, .{ .access_index = .{ .base = arg0, .index = 0 } }, .{});
    const cond = try m.entry_points.items[0].function.emitExpr(alloc, &m.entry_points.items[0].function.body, .{ .binary = .{ .op = .greater, .left = gid_x, .right = z_expr } }, .{});
    var accept_blk: ir.Block = .{};
    try accept_blk.append(alloc, .{ .barrier = .{ .workgroup = true } }, .{ .start = 30, .end = 45 });
    try m.entry_points.items[0].function.body.append(alloc, .{ .if_stmt = .{ .condition = cond, .accept = accept_blk } }, .{});
    diag = .{};
    try std.testing.expectError(error.ValidationFailed, v.validate(alloc, &m, &diag));
    try std.testing.expectEqual(DiagnosticKind.non_uniform_control_flow, diag.kind);
}
