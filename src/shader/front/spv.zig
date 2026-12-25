//! Pure-Zig SPIR-V binary -> Portable Shader IR (`ir.Module`) frontend.
//!
//! Translates validated binary SPIR-V (1.0–1.5) into `ir.Module`, preserving
//! types, structs, layouts, buffers, textures, samplers, constants, spec
//! constants (as `ir.Override`), entry points, execution modes, stage IO,
//! functions, structured control flow, expressions, `GLSL.std.450` math,
//! atomics, barriers, and word-offset source spans.
const std = @import("std");
const ir = @import("../ir.zig");
const spec = @import("../spirv/spec.zig");
const spv_validator = @import("../spirv/validator.zig");
const spv_types = @import("../spirv/types.zig");

pub const ParseError = error{
    MalformedSpirv,
    UnsupportedInstruction,
    InvalidType,
    RecursionLimit,
    OutOfMemory,
};

pub const Diagnostic = struct {
    word_offset: ?usize = null,
    id: ?u32 = null,
    detail: []const u8 = "",
};

const SpvDec = struct {
    set: ?u32 = null,
    binding: ?u32 = null,
    location: ?u32 = null,
    built_in: ?spec.BuiltIn = null,
    block: bool = false,
    buffer_block: bool = false,
    non_writable: bool = false,
    non_readable: bool = false,
    flat: bool = false,
    no_perspective: bool = false,
    array_stride: ?u32 = null,
    spec_id: ?u16 = null,
};

const SpvMemberDec = struct {
    offset: ?u32 = null,
    location: ?u32 = null,
    built_in: ?spec.BuiltIn = null,
    non_writable: bool = false,
    non_readable: bool = false,
    flat: bool = false,
    no_perspective: bool = false,
};

const MemberKey = struct { sid: u32, member: u32 };

const RawInst = struct {
    word_offset: usize,
    op: spec.Op,
    words: []const u32,
};

fn setDiag(diag: ?*Diagnostic, word_offset: ?usize, id: ?u32, detail: []const u8) void {
    if (diag) |d| d.* = .{ .word_offset = word_offset, .id = id, .detail = detail };
}

fn readStringAndWords(words: []const u32, allocator: std.mem.Allocator) !struct { text: []u8, word_len: usize } {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (words, 0..) |w, wi| {
        for (0..4) |bi| {
            const ch: u8 = @truncate(w >> @intCast(bi * 8));
            if (ch == 0) return .{ .text = try out.toOwnedSlice(allocator), .word_len = wi + 1 };
            try out.append(allocator, ch);
        }
    }
    return error.MalformedSpirv;
}

fn mapStage(model: spec.ExecutionModel) ?ir.ShaderStage {
    return switch (model) {
        .vertex => .vertex,
        .fragment => .fragment,
        .gl_compute => .compute,
        .task_ext => .task,
        .mesh_ext => .mesh,
        .ray_generation_khr => .ray_generation,
        .any_hit_khr => .any_hit,
        .closest_hit_khr => .closest_hit,
        .miss_khr => .miss,
        else => null,
    };
}

fn mapBuiltIn(bi: spec.BuiltIn) ?ir.BuiltIn {
    return switch (bi) {
        .position => .position,
        .point_size => .point_size,
        .clip_distance => .clip_distance,
        .cull_distance => .cull_distance,
        .vertex_id, .vertex_index => .vertex_index,
        .instance_id, .instance_index => .instance_index,
        .primitive_id => .primitive_index,
        .frag_coord => .position,
        .point_coord => .point_coord,
        .front_facing => .front_facing,
        .sample_id => .sample_index,
        .sample_mask => .sample_mask,
        .frag_depth => .frag_depth,
        .num_workgroups => .num_workgroups,
        .workgroup_id => .workgroup_id,
        .local_invocation_id => .local_invocation_id,
        .global_invocation_id => .global_invocation_id,
        .local_invocation_index => .local_invocation_index,
        .subgroup_size => .subgroup_size,
        .num_subgroups => .num_subgroups,
        .subgroup_id => .subgroup_id,
        .subgroup_local_invocation_id => .subgroup_invocation_id,
        .draw_index => .draw_index,
        .view_index => .view_index,
        .bary_coord_khr => .barycentric,
        else => null,
    };
}

fn mapDim(d: spec.Dim) ?ir.ImageDimension {
    return switch (d) {
        .@"1d" => .d1,
        .@"2d" => .d2,
        .@"3d" => .d3,
        .cube => .cube,
        else => null,
    };
}

fn mapStorageFormat(f: spec.ImageFormat) ir.StorageFormat {
    return switch (f) {
        .r8 => .r8_unorm,
        .r8_snorm => .r8_snorm,
        .r8ui => .r8_uint,
        .r8i => .r8_sint,
        .r16ui => .r16_uint,
        .r16i => .r16_sint,
        .r16f => .r16_float,
        .rg8 => .rg8_unorm,
        .rg8_snorm => .rg8_snorm,
        .rg8ui => .rg8_uint,
        .rg8i => .rg8_sint,
        .r32ui => .r32_uint,
        .r32i => .r32_sint,
        .r32f => .r32_float,
        .rg16ui => .rg16_uint,
        .rg16i => .rg16_sint,
        .rg16f => .rg16_float,
        .rgba8 => .rgba8_unorm,
        .rgba8_snorm => .rgba8_snorm,
        .rgba8ui => .rgba8_uint,
        .rgba8i => .rgba8_sint,
        .rgb10a2 => .rgb10a2_unorm,
        .rgb10a2ui => .rgb10a2_uint,
        .r11f_g11f_b10f => .rg11b10_ufloat,
        .r64ui => .r64_uint,
        .rg32ui => .rg32_uint,
        .rg32i => .rg32_sint,
        .rg32f => .rg32_float,
        .rgba16ui => .rgba16_uint,
        .rgba16i => .rgba16_sint,
        .rgba16f => .rgba16_float,
        .rgba32ui => .rgba32_uint,
        .rgba32i => .rgba32_sint,
        .rgba32f => .rgba32_float,
        .r16 => .r16_unorm,
        .r16_snorm => .r16_snorm,
        .rg16 => .rg16_unorm,
        .rg16_snorm => .rg16_snorm,
        .rgba16 => .rgba16_unorm,
        .rgba16_snorm => .rgba16_snorm,
        else => .rgba8_unorm,
    };
}

fn mapGlslMath(op: spec.GlslStd450) ?ir.MathFunction {
    return switch (op) {
        .f_abs => .abs,
        .f_sign => .sign,
        .floor => .floor,
        .ceil => .ceil,
        .fract => .fract,
        .sin => .sin,
        .cos => .cos,
        .pow => .pow,
        .exp => .exp,
        .log => .log,
        .sqrt => .sqrt,
        .inverse_sqrt => .inverse_sqrt,
        .f_min => .min,
        .f_max => .max,
        .f_clamp => .clamp,
        .f_mix => .mix,
        .step => .step,
        .smooth_step => .smooth_step,
        .length => .length,
        .distance => .distance,
        .cross => .cross,
        .normalize => .normalize,
        .reflect => .reflect,
        _ => null,
    };
}

pub fn parseBytes(allocator: std.mem.Allocator, bytes: []const u8, diag: ?*Diagnostic) ParseError!ir.Module {
    if (bytes.len < 20 or bytes.len % 4 != 0) {
        setDiag(diag, 0, null, "invalid SPIR-V byte length");
        return error.MalformedSpirv;
    }
    const word_count = bytes.len / 4;
    const words = try allocator.alloc(u32, word_count);
    defer allocator.free(words);
    for (0..word_count) |idx| {
        words[idx] = std.mem.readInt(u32, bytes[idx * 4 ..][0..4], .little);
    }
    return parseWords(allocator, words, diag);
}

pub fn parseWords(allocator: std.mem.Allocator, words: []const u32, diag: ?*Diagnostic) ParseError!ir.Module {
    var vdiag: spv_types.Diagnostic = .{};
    _ = spv_validator.validateWithDiagnostic(allocator, words, &vdiag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            setDiag(diag, vdiag.word_offset, vdiag.id, vdiag.detail);
            return error.MalformedSpirv;
        },
    };

    var mod = ir.Module.init(allocator);
    errdefer mod.deinit();

    var decs: std.AutoHashMapUnmanaged(u32, SpvDec) = .empty;
    defer decs.deinit(allocator);
    var mdecs: std.AutoHashMapUnmanaged(MemberKey, SpvMemberDec) = .empty;
    defer mdecs.deinit(allocator);
    var names: std.AutoHashMapUnmanaged(u32, []u8) = .empty;
    defer {
        var it = names.valueIterator();
        while (it.next()) |n| allocator.free(n.*);
        names.deinit(allocator);
    }
    var member_names: std.AutoHashMapUnmanaged(MemberKey, []u8) = .empty;
    defer {
        var it = member_names.valueIterator();
        while (it.next()) |n| allocator.free(n.*);
        member_names.deinit(allocator);
    }

    const RawEntry = struct { model: spec.ExecutionModel, func_id: u32, name: []u8, iface: []u32 };
    var raw_entries: std.ArrayList(RawEntry) = .empty;
    defer {
        for (raw_entries.items) |re| {
            allocator.free(re.name);
            allocator.free(re.iface);
        }
        raw_entries.deinit(allocator);
    }
    var local_sizes: std.AutoHashMapUnmanaged(u32, [3]u32) = .empty;
    defer local_sizes.deinit(allocator);
    var early_depth: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer early_depth.deinit(allocator);

    // Map SPIR-V type ID -> IR TypeHandle (null for OpTypeVoid / OpTypeFunction).
    var type_map: std.AutoHashMapUnmanaged(u32, ir.TypeHandle) = .empty;
    defer type_map.deinit(allocator);
    // Track pointer type metadata (pointee spv id + storage class).
    const PtrMeta = struct { pointee_spv: u32, storage: spec.StorageClass };
    var ptr_meta: std.AutoHashMapUnmanaged(u32, PtrMeta) = .empty;
    defer ptr_meta.deinit(allocator);
    // Map SPIR-V constant/spec_constant ID -> (type_id, literal or global expr handle, u32 value).
    const ConstMeta = struct { ty: ir.TypeHandle, gexpr: ir.ExprHandle, u32_val: ?u32 = null, override_h: ?ir.OverrideHandle = null };
    var const_map: std.AutoHashMapUnmanaged(u32, ConstMeta) = .empty;
    defer const_map.deinit(allocator);

    // Global variable info: either mapped to a GlobalHandle, or a stage IO variable (input/output).
    const StageVarMeta = struct {
        is_output: bool,
        ty: ir.TypeHandle,
        binding: ir.Binding,
        name: ?[]const u8,
    };
    var global_map: std.AutoHashMapUnmanaged(u32, ir.GlobalHandle) = .empty;
    defer global_map.deinit(allocator);
    var stage_vars: std.AutoHashMapUnmanaged(u32, StageVarMeta) = .empty;
    defer stage_vars.deinit(allocator);

    // Collect instructions per function for second pass.
    const RawFunc = struct {
        id: u32,
        ret_type_spv: u32,
        insts: std.ArrayList(RawInst) = .empty,
    };
    var raw_funcs: std.ArrayList(RawFunc) = .empty;
    defer {
        for (raw_funcs.items) |*rf| rf.insts.deinit(allocator);
        raw_funcs.deinit(allocator);
    }

    var glsl_ext_id: u32 = 0;
    var cur_func_idx: ?usize = null;

    // Pass 1: header, names, decorations, types, constants, globals, collect function bodies.
    var i: usize = 5;
    while (i < words.len) {
        const hw = words[i];
        const wc = spec.decodeWordCount(hw);
        const op: spec.Op = @enumFromInt(spec.decodeOpcode(hw));
        const inst = words[i .. i + wc];
        const span: ir.Span = .{ .start = @intCast(i), .end = @intCast(i + wc) };

        if (cur_func_idx) |fi| {
            if (op == .function_end) {
                cur_func_idx = null;
            } else {
                try raw_funcs.items[fi].insts.append(allocator, .{ .word_offset = i, .op = op, .words = inst });
            }
            i += wc;
            continue;
        }

        switch (op) {
            .ext_inst_import => if (wc >= 3) {
                const s = try readStringAndWords(inst[2..], allocator);
                defer allocator.free(s.text);
                if (std.mem.eql(u8, s.text, "GLSL.std.450")) glsl_ext_id = inst[1];
            },
            .entry_point => if (wc >= 4) {
                const s = try readStringAndWords(inst[3..], allocator);
                errdefer allocator.free(s.text);
                const iface_start = 3 + s.word_len;
                const iface = if (iface_start < wc) try allocator.dupe(u32, inst[iface_start..wc]) else try allocator.alloc(u32, 0);
                errdefer allocator.free(iface);
                try raw_entries.append(allocator, .{
                    .model = @enumFromInt(inst[1]),
                    .func_id = inst[2],
                    .name = s.text,
                    .iface = iface,
                });
            },
            .execution_mode => if (wc >= 3) {
                const mode: spec.ExecutionMode = @enumFromInt(inst[2]);
                if (mode == .local_size and wc >= 6) {
                    try local_sizes.put(allocator, inst[1], .{ inst[3], inst[4], inst[5] });
                } else if (mode == .early_fragment_tests) {
                    try early_depth.put(allocator, inst[1], {});
                }
            },
            .name => if (wc >= 3) {
                const s = try readStringAndWords(inst[2..], allocator);
                if (names.fetchPut(allocator, inst[1], s.text) catch |err| {
                    allocator.free(s.text);
                    return err;
                }) |old| allocator.free(old.value);
            },
            .member_name => if (wc >= 4) {
                const s = try readStringAndWords(inst[3..], allocator);
                const key: MemberKey = .{ .sid = inst[1], .member = inst[2] };
                if (member_names.fetchPut(allocator, key, s.text) catch |err| {
                    allocator.free(s.text);
                    return err;
                }) |old| allocator.free(old.value);
            },
            .decorate => if (wc >= 3) {
                const dec: spec.Decoration = @enumFromInt(inst[2]);
                const gop = try decs.getOrPutValue(allocator, inst[1], .{});
                switch (dec) {
                    .descriptor_set => if (wc >= 4) {
                        gop.value_ptr.set = inst[3];
                    },
                    .binding => if (wc >= 4) {
                        gop.value_ptr.binding = inst[3];
                    },
                    .location => if (wc >= 4) {
                        gop.value_ptr.location = inst[3];
                    },
                    .built_in => if (wc >= 4) {
                        gop.value_ptr.built_in = @enumFromInt(inst[3]);
                    },
                    .block => gop.value_ptr.block = true,
                    .buffer_block => gop.value_ptr.buffer_block = true,
                    .non_writable => gop.value_ptr.non_writable = true,
                    .non_readable => gop.value_ptr.non_readable = true,
                    .flat => gop.value_ptr.flat = true,
                    .no_perspective => gop.value_ptr.no_perspective = true,
                    .array_stride => if (wc >= 4) {
                        gop.value_ptr.array_stride = inst[3];
                    },
                    .spec_id => if (wc >= 4) {
                        gop.value_ptr.spec_id = std.math.cast(u16, inst[3]);
                    },
                    else => {},
                }
            },
            .member_decorate => if (wc >= 4) {
                const key: MemberKey = .{ .sid = inst[1], .member = inst[2] };
                const dec: spec.Decoration = @enumFromInt(inst[3]);
                const gop = try mdecs.getOrPutValue(allocator, key, .{});
                switch (dec) {
                    .offset => if (wc >= 5) {
                        gop.value_ptr.offset = inst[4];
                    },
                    .location => if (wc >= 5) {
                        gop.value_ptr.location = inst[4];
                    },
                    .built_in => if (wc >= 5) {
                        gop.value_ptr.built_in = @enumFromInt(inst[4]);
                    },
                    .non_writable => gop.value_ptr.non_writable = true,
                    .non_readable => gop.value_ptr.non_readable = true,
                    .flat => gop.value_ptr.flat = true,
                    .no_perspective => gop.value_ptr.no_perspective = true,
                    else => {},
                }
            },
            .type_bool => try type_map.put(allocator, inst[1], try mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, span)),
            .type_int => if (wc >= 4) {
                const width: u8 = @intCast(@max(inst[2] / 8, 1));
                const sc: ir.Scalar = .{ .kind = if (inst[3] != 0) .sint else .uint, .width = width };
                try type_map.put(allocator, inst[1], try mod.internType(.{ .scalar = sc }, null, span));
            },
            .type_float => if (wc >= 3) {
                const width: u8 = @intCast(@max(inst[2] / 8, 2));
                const sc: ir.Scalar = .{ .kind = .float, .width = width };
                try type_map.put(allocator, inst[1], try mod.internType(.{ .scalar = sc }, null, span));
            },
            .type_vector => if (wc >= 4) {
                const elem_h = type_map.get(inst[2]) orelse return error.InvalidType;
                const elem_sc = mod.types.get(elem_h).?.inner.scalarInfo() orelse return error.InvalidType;
                const vs = ir.VectorSize.fromCount(inst[3]) orelse return error.InvalidType;
                try type_map.put(allocator, inst[1], try mod.internType(.{ .vector = .{ .size = vs, .scalar = elem_sc } }, null, span));
            },
            .type_matrix => if (wc >= 4) {
                const col_h = type_map.get(inst[2]) orelse return error.InvalidType;
                const col_t = mod.types.get(col_h).?.inner;
                if (col_t != .vector) return error.InvalidType;
                const cols = ir.VectorSize.fromCount(inst[3]) orelse return error.InvalidType;
                try type_map.put(allocator, inst[1], try mod.internType(.{ .matrix = .{ .columns = cols, .rows = col_t.vector.size, .scalar = col_t.vector.scalar } }, null, span));
            },
            .type_array => if (wc >= 4) {
                const elem_h = type_map.get(inst[2]) orelse return error.InvalidType;
                const d = decs.get(inst[1]) orelse SpvDec{};
                const el = mod.typeLayout(elem_h);
                const stride = d.array_stride orelse ir.alignUp(el.size, el.alignment);
                const len_c = const_map.get(inst[3]) orelse return error.InvalidType;
                const arr_sz: ir.ArraySize = if (len_c.override_h) |oh| .{ .pending = oh } else .{ .constant = len_c.u32_val orelse 1 };
                try type_map.put(allocator, inst[1], try mod.internType(.{ .array = .{ .base = elem_h, .size = arr_sz, .stride = stride } }, null, span));
            },
            .type_runtime_array => if (wc >= 3) {
                const elem_h = type_map.get(inst[2]) orelse return error.InvalidType;
                const d = decs.get(inst[1]) orelse SpvDec{};
                const el = mod.typeLayout(elem_h);
                const stride = d.array_stride orelse ir.alignUp(el.size, el.alignment);
                try type_map.put(allocator, inst[1], try mod.internType(.{ .array = .{ .base = elem_h, .size = .dynamic, .stride = stride } }, null, span));
            },
            .type_struct => if (wc >= 2) {
                const mcount = wc - 2;
                const members = try allocator.alloc(ir.StructMember, mcount);
                defer allocator.free(members);
                var max_end: u32 = 0;
                for (0..mcount) |mi| {
                    const mt_h = type_map.get(inst[2 + mi]) orelse return error.InvalidType;
                    const md = mdecs.get(.{ .sid = inst[1], .member = @intCast(mi) }) orelse SpvMemberDec{};
                    const ml = mod.typeLayout(mt_h);
                    const off = md.offset orelse ir.alignUp(max_end, ml.alignment);
                    max_end = @max(max_end, off + ml.size);
                    const bind: ?ir.Binding = if (md.built_in) |bi|
                        (if (mapBuiltIn(bi)) |mbi| .{ .built_in = mbi } else null)
                    else if (md.location) |loc| .{ .location = .{
                        .location = loc,
                        .interpolation = if (md.flat) .flat else if (md.no_perspective) .linear else null,
                    } } else null;
                    members[mi] = .{
                        .name = member_names.get(.{ .sid = inst[1], .member = @intCast(mi) }),
                        .ty = mt_h,
                        .binding = bind,
                        .offset = off,
                    };
                }
                const st_h = try mod.addStructType(names.get(inst[1]), members, max_end, span);
                try type_map.put(allocator, inst[1], st_h);
            },
            .type_image => if (wc >= 9) {
                const dim = mapDim(@enumFromInt(inst[3])) orelse .d2;
                const sampled_h = type_map.get(inst[2]) orelse return error.InvalidType;
                const sc = mod.types.get(sampled_h).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
                const is_depth = inst[4] == 1;
                const arrayed = inst[5] != 0;
                const multi = inst[6] != 0;
                const sampled = inst[7];
                const class: ir.ImageClass = if (sampled == 2) .{ .storage = .{
                    .format = mapStorageFormat(@enumFromInt(inst[8])),
                    .access = ir.StorageAccess.read_write,
                } } else if (is_depth) .{ .depth = .{ .multi = multi } } else .{ .sampled = .{ .kind = sc.kind, .multi = multi } };
                try type_map.put(allocator, inst[1], try mod.internType(.{ .image = .{ .dim = dim, .arrayed = arrayed, .class = class } }, null, span));
            },
            .type_sampler => try type_map.put(allocator, inst[1], try mod.internType(.{ .sampler = .{ .comparison = false } }, null, span)),
            .type_sampled_image => if (wc >= 3) {
                // Record underlying image type so handles resolve cleanly.
                if (type_map.get(inst[2])) |ih| try type_map.put(allocator, inst[1], ih);
            },
            .type_pointer => if (wc >= 4) {
                const sc: spec.StorageClass = @enumFromInt(inst[2]);
                try ptr_meta.put(allocator, inst[1], .{ .pointee_spv = inst[3], .storage = sc });
                if (type_map.get(inst[3])) |inner_h| {
                    const space: ir.AddressSpace = switch (sc) {
                        .uniform => .uniform,
                        .storage_buffer => .{ .storage = ir.StorageAccess.read_write },
                        .workgroup => .workgroup,
                        .private => .private,
                        .function => .function,
                        .push_constant => .immediate,
                        else => .handle,
                    };
                    try type_map.put(allocator, inst[1], try mod.internType(.{ .pointer = .{ .base = inner_h, .space = space } }, null, span));
                }
            },
            .constant_true, .constant_false => if (wc >= 3) {
                const ty_h = type_map.get(inst[1]) orelse return error.InvalidType;
                const gexpr = try mod.global_expressions.append(allocator, .{ .literal = .{ .bool = op == .constant_true } }, span);
                try const_map.put(allocator, inst[2], .{ .ty = ty_h, .gexpr = gexpr, .u32_val = if (op == .constant_true) 1 else 0 });
            },
            .constant, .spec_constant => if (wc >= 4) {
                const ty_h = type_map.get(inst[1]) orelse return error.InvalidType;
                const sc = mod.types.get(ty_h).?.inner.scalarInfo() orelse return error.InvalidType;
                const lit: ir.Literal = switch (sc.kind) {
                    .float => if (sc.width == 4) .{ .f32 = @bitCast(inst[3]) } else .{ .f64 = @bitCast((@as(u64, if (wc >= 5) inst[4] else 0) << 32) | inst[3]) },
                    .sint => if (sc.width == 4) .{ .i32 = @bitCast(inst[3]) } else .{ .i64 = @bitCast((@as(u64, if (wc >= 5) inst[4] else 0) << 32) | inst[3]) },
                    .uint => if (sc.width == 4) .{ .u32 = inst[3] } else .{ .u64 = (@as(u64, if (wc >= 5) inst[4] else 0) << 32) | inst[3] },
                    else => .{ .u32 = inst[3] },
                };
                const gexpr = try mod.global_expressions.append(allocator, .{ .literal = lit }, span);
                var ov_h: ?ir.OverrideHandle = null;
                if (op == .spec_constant) {
                    const d = decs.get(inst[2]) orelse SpvDec{};
                    ov_h = try mod.addOverride(names.get(inst[2]), d.spec_id, ty_h, gexpr, span);
                }
                try const_map.put(allocator, inst[2], .{ .ty = ty_h, .gexpr = gexpr, .u32_val = inst[3], .override_h = ov_h });
            },
            .constant_composite => if (wc >= 3) {
                const ty_h = type_map.get(inst[1]) orelse return error.InvalidType;
                const comps = try allocator.alloc(ir.ExprHandle, wc - 3);
                errdefer allocator.free(comps);
                for (inst[3..wc], 0..) |cid, ci| {
                    const cm = const_map.get(cid) orelse return error.InvalidType;
                    comps[ci] = cm.gexpr;
                }
                const gexpr = try mod.global_expressions.append(allocator, .{ .compose = .{ .ty = ty_h, .components = comps } }, span);
                try const_map.put(allocator, inst[2], .{ .ty = ty_h, .gexpr = gexpr });
            },
            .variable => if (wc >= 4) {
                const pm = ptr_meta.get(inst[1]) orelse return error.InvalidType;
                const pointee_h = type_map.get(pm.pointee_spv) orelse return error.InvalidType;
                const sc: spec.StorageClass = @enumFromInt(inst[3]);
                const d = decs.get(inst[2]) orelse SpvDec{};
                const pd = decs.get(pm.pointee_spv) orelse SpvDec{};

                if (sc == .input or sc == .output) {
                    const bind: ?ir.Binding = if (d.built_in) |bi|
                        (if (mapBuiltIn(bi)) |mbi| .{ .built_in = mbi } else null)
                    else if (d.location) |loc| .{ .location = .{
                        .location = loc,
                        .interpolation = if (d.flat) .flat else if (d.no_perspective) .linear else null,
                    } } else null;
                    if (bind) |b| {
                        try stage_vars.put(allocator, inst[2], .{
                            .is_output = sc == .output,
                            .ty = pointee_h,
                            .binding = b,
                            .name = names.get(inst[2]),
                        });
                    }
                } else {
                    const space: ir.AddressSpace = switch (sc) {
                        .storage_buffer => .{ .storage = spvAccess(d, pd, pm.pointee_spv, mod.types.get(pointee_h).?.*, &mdecs) },
                        .uniform => if (pd.buffer_block)
                            .{ .storage = spvAccess(d, pd, pm.pointee_spv, mod.types.get(pointee_h).?.*, &mdecs) }
                        else
                            .uniform,
                        .uniform_constant => .handle,
                        .workgroup => .workgroup,
                        .private => .private,
                        .push_constant => .immediate,
                        else => .private,
                    };
                    const rbind: ?ir.ResourceBinding = if (d.set != null or d.binding != null)
                        .{ .group = d.set orelse 0, .binding = d.binding orelse 0 }
                    else
                        null;
                    const gh = try mod.addGlobal(.{
                        .name = names.get(inst[2]),
                        .space = space,
                        .binding = rbind,
                        .ty = pointee_h,
                    }, span);
                    try global_map.put(allocator, inst[2], gh);
                }
            },
            .function => if (wc >= 5) {
                cur_func_idx = raw_funcs.items.len;
                try raw_funcs.append(allocator, .{ .id = inst[2], .ret_type_spv = inst[1] });
            },
            else => {},
        }
        i += wc;
    }

    // Pass 2: translate each entry point function body into `ir.EntryPoint`.
    for (raw_entries.items) |re| {
        const stage = mapStage(re.model) orelse {
            setDiag(diag, null, re.func_id, "unsupported SPIR-V execution model");
            return error.UnsupportedInstruction;
        };
        var raw_fn: ?*const RawFunc = null;
        for (raw_funcs.items) |*rf| {
            if (rf.id == re.func_id) {
                raw_fn = rf;
                break;
            }
        }
        const rf = raw_fn orelse return error.MalformedSpirv;

        var ep: ir.EntryPoint = .{
            .name = try allocator.dupe(u8, re.name),
            .stage = stage,
            .early_depth_test = if (early_depth.contains(re.func_id)) .force else null,
            .workgroup_size = local_sizes.get(re.func_id) orelse .{ 0, 0, 0 },
        };
        errdefer ep.deinit(allocator);

        // Map entry-point stage input variables to FunctionArguments, and output variables to local variables returned at exit.
        var input_var_arg_idx: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer input_var_arg_idx.deinit(allocator);
        const OutSlot = struct { spv_var: u32, local: ir.LocalHandle, meta: StageVarMeta };
        var out_slots: std.ArrayList(OutSlot) = .empty;
        defer out_slots.deinit(allocator);

        for (re.iface) |vid| {
            if (stage_vars.get(vid)) |svm| {
                if (!svm.is_output) {
                    const arg_idx: u32 = @intCast(ep.function.arguments.items.len);
                    try ep.function.arguments.append(allocator, .{
                        .name = if (svm.name) |n| try allocator.dupe(u8, n) else null,
                        .ty = svm.ty,
                        .binding = svm.binding,
                    });
                    try input_var_arg_idx.put(allocator, vid, arg_idx);
                } else {
                    const lh = try ep.function.local_variables.append(allocator, .{
                        .name = if (svm.name) |n| try allocator.dupe(u8, n) else null,
                        .ty = svm.ty,
                    }, .{});
                    try out_slots.append(allocator, .{ .spv_var = vid, .local = lh, .meta = svm });
                }
            }
        }

        // Determine entry point return type from outputs (0 -> void, 1 -> direct, >1 -> struct).
        var out_struct_ty: ?ir.TypeHandle = null;
        if (out_slots.items.len == 1) {
            ep.function.result = .{ .ty = out_slots.items[0].meta.ty, .binding = out_slots.items[0].meta.binding };
        } else if (out_slots.items.len > 1) {
            const members = try allocator.alloc(ir.StructMember, out_slots.items.len);
            defer allocator.free(members);
            for (out_slots.items, 0..) |os, oi| {
                members[oi] = .{ .name = os.meta.name, .ty = os.meta.ty, .binding = os.meta.binding, .offset = 0 };
            }
            out_struct_ty = try mod.addStructType("StageOutput", members, 0, .{});
            ep.function.result = .{ .ty = out_struct_ty.? };
        }

        // Translate SPIR-V SSA instructions inside this function into IR expressions & statements.
        var ssa_expr: std.AutoHashMapUnmanaged(u32, ir.ExprHandle) = .empty;
        defer ssa_expr.deinit(allocator);
        // Track whether an SSA ID is a value-pointer directly aliasing an entry input argument (so OpLoad reads directly).
        var direct_input_vals: std.AutoHashMapUnmanaged(u32, ir.ExprHandle) = .empty;
        defer direct_input_vals.deinit(allocator);

        // Pre-bind globals, input arguments, output locals, and constants on demand.
        {
            var it = input_var_arg_idx.iterator();
            while (it.next()) |kv| {
                const eh = try ep.function.appendExpr(allocator, .{ .function_argument = kv.value_ptr.* }, .{});
                try direct_input_vals.put(allocator, kv.key_ptr.*, eh);
                try ssa_expr.put(allocator, kv.key_ptr.*, eh);
            }
        }
        for (out_slots.items) |os| {
            const eh = try ep.function.appendExpr(allocator, .{ .local_variable = os.local }, .{});
            try ssa_expr.put(allocator, os.spv_var, eh);
        }

        const Helper = struct {
            fn resolve(
                a: std.mem.Allocator,
                m: *const ir.Module,
                f: *ir.Function,
                spv_id: u32,
                ssa: *std.AutoHashMapUnmanaged(u32, ir.ExprHandle),
                globals: *const std.AutoHashMapUnmanaged(u32, ir.GlobalHandle),
                consts: *const std.AutoHashMapUnmanaged(u32, ConstMeta),
            ) !ir.ExprHandle {
                if (ssa.get(spv_id)) |eh| return eh;
                if (globals.get(spv_id)) |gh| {
                    const eh = try f.appendExpr(a, .{ .global_variable = gh }, .{});
                    try ssa.put(a, spv_id, eh);
                    return eh;
                }
                if (consts.get(spv_id)) |cm| {
                    if (cm.override_h) |oh| {
                        const eh = try f.appendExpr(a, .{ .override = oh }, .{});
                        try ssa.put(a, spv_id, eh);
                        return eh;
                    }
                    const gexpr = m.global_expressions.get(cm.gexpr).?;
                    const eh = switch (gexpr.*) {
                        .literal => |lit| try f.appendExpr(a, .{ .literal = lit }, .{}),
                        .compose => |c| blk: {
                            const dup = try a.alloc(ir.ExprHandle, c.components.len);
                            errdefer a.free(dup);
                            for (c.components, 0..) |comp_gh, ci| {
                                const cg = m.global_expressions.get(comp_gh).?;
                                dup[ci] = switch (cg.*) {
                                    .literal => |lit| try f.appendExpr(a, .{ .literal = lit }, .{}),
                                    else => try f.appendExpr(a, .{ .zero_value = cm.ty }, .{}),
                                };
                            }
                            break :blk try f.appendExpr(a, .{ .compose = .{ .ty = c.ty, .components = dup } }, .{});
                        },
                        else => try f.appendExpr(a, .{ .zero_value = cm.ty }, .{}),
                    };
                    try ssa.put(a, spv_id, eh);
                    return eh;
                }
                return error.MalformedSpirv;
            }
        };

        // Track combined sampled images (OpSampledImage -> (img_spv, smp_spv))
        const SampledPair = struct { img: u32, smp: u32 };
        var sampled_pairs: std.AutoHashMapUnmanaged(u32, SampledPair) = .empty;
        defer sampled_pairs.deinit(allocator);

        for (rf.insts.items) |ri| {
            const inst = ri.words;
            const wc = inst.len;
            const span: ir.Span = .{ .start = @intCast(ri.word_offset), .end = @intCast(ri.word_offset + wc) };

            switch (ri.op) {
                .label, .nop, .line, .no_line => {},
                .variable => if (wc >= 4) {
                    const pm = ptr_meta.get(inst[1]) orelse return error.InvalidType;
                    const pointee_h = type_map.get(pm.pointee_spv) orelse return error.InvalidType;
                    const lh = try ep.function.local_variables.append(allocator, .{
                        .name = if (names.get(inst[2])) |n| try allocator.dupe(u8, n) else null,
                        .ty = pointee_h,
                    }, span);
                    const eh = try ep.function.appendExpr(allocator, .{ .local_variable = lh }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .access_chain, .in_bounds_access_chain => if (wc >= 4) {
                    const base_spv = inst[3];
                    var cur = try Helper.resolve(allocator, &mod, &ep.function, base_spv, &ssa_expr, &global_map, &const_map);
                    const is_direct_input = direct_input_vals.contains(base_spv);
                    for (inst[4..wc]) |idx_spv| {
                        if (const_map.get(idx_spv)) |cm| {
                            if (cm.u32_val) |uval| {
                                cur = try ep.function.emitExpr(allocator, &ep.function.body, .{ .access_index = .{ .base = cur, .index = uval } }, span);
                                continue;
                            }
                        }
                        const idx_eh = try Helper.resolve(allocator, &mod, &ep.function, idx_spv, &ssa_expr, &global_map, &const_map);
                        cur = try ep.function.emitExpr(allocator, &ep.function.body, .{ .access = .{ .base = cur, .index = idx_eh } }, span);
                    }
                    try ssa_expr.put(allocator, inst[2], cur);
                    if (is_direct_input) try direct_input_vals.put(allocator, inst[2], cur);
                },
                .load => if (wc >= 4) {
                    const ptr_spv = inst[3];
                    if (direct_input_vals.get(ptr_spv)) |direct_eh| {
                        try ssa_expr.put(allocator, inst[2], direct_eh);
                    } else if (global_map.get(ptr_spv)) |gh| {
                        const gv = mod.global_variables.get(gh).?;
                        const eh = try Helper.resolve(allocator, &mod, &ep.function, ptr_spv, &ssa_expr, &global_map, &const_map);
                        if (gv.space == .handle) {
                            try ssa_expr.put(allocator, inst[2], eh);
                        } else {
                            const ld = try ep.function.emitExpr(allocator, &ep.function.body, .{ .load = .{ .pointer = eh } }, span);
                            try ssa_expr.put(allocator, inst[2], ld);
                        }
                    } else {
                        const ptr_eh = try Helper.resolve(allocator, &mod, &ep.function, ptr_spv, &ssa_expr, &global_map, &const_map);
                        const ld = try ep.function.emitExpr(allocator, &ep.function.body, .{ .load = .{ .pointer = ptr_eh } }, span);
                        try ssa_expr.put(allocator, inst[2], ld);
                    }
                },
                .store => if (wc >= 3) {
                    const ptr_eh = try Helper.resolve(allocator, &mod, &ep.function, inst[1], &ssa_expr, &global_map, &const_map);
                    const val_eh = try Helper.resolve(allocator, &mod, &ep.function, inst[2], &ssa_expr, &global_map, &const_map);
                    try ep.function.body.append(allocator, .{ .store = .{ .pointer = ptr_eh, .value = val_eh } }, span);
                },
                .copy_object => if (wc >= 4) {
                    const src = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    try ssa_expr.put(allocator, inst[2], src);
                },
                .composite_construct => if (wc >= 3) {
                    const ty_h = type_map.get(inst[1]) orelse return error.InvalidType;
                    const comps = try allocator.alloc(ir.ExprHandle, wc - 3);
                    errdefer allocator.free(comps);
                    for (inst[3..wc], 0..) |cid, ci| {
                        comps[ci] = try Helper.resolve(allocator, &mod, &ep.function, cid, &ssa_expr, &global_map, &const_map);
                    }
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .compose = .{ .ty = ty_h, .components = comps } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .composite_extract => if (wc >= 5) {
                    var cur = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    for (inst[4..wc]) |idx| {
                        cur = try ep.function.emitExpr(allocator, &ep.function.body, .{ .access_index = .{ .base = cur, .index = idx } }, span);
                    }
                    try ssa_expr.put(allocator, inst[2], cur);
                },
                .vector_shuffle => if (wc >= 7) {
                    const v1 = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    if (inst[3] == inst[4]) {
                        var pat: [4]ir.SwizzleComponent = .{ .x, .x, .x, .x };
                        const n = @min(wc - 5, 4);
                        for (0..n) |ci| pat[ci] = @enumFromInt(@as(u8, @intCast(inst[5 + ci] & 3)));
                        const sz = ir.VectorSize.fromCount(@intCast(n)) orelse .quad;
                        const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .swizzle = .{ .size = sz, .vector = v1, .pattern = pat } }, span);
                        try ssa_expr.put(allocator, inst[2], eh);
                    } else {
                        const ty_h = type_map.get(inst[1]) orelse return error.InvalidType;
                        const v2 = try Helper.resolve(allocator, &mod, &ep.function, inst[4], &ssa_expr, &global_map, &const_map);
                        const comps = try allocator.alloc(ir.ExprHandle, wc - 5);
                        errdefer allocator.free(comps);
                        for (inst[5..wc], 0..) |sel, ci| {
                            const src = if (sel < 4) v1 else v2;
                            comps[ci] = try ep.function.emitExpr(allocator, &ep.function.body, .{ .access_index = .{ .base = src, .index = sel % 4 } }, span);
                        }
                        const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .compose = .{ .ty = ty_h, .components = comps } }, span);
                        try ssa_expr.put(allocator, inst[2], eh);
                    }
                },
                .f_negate, .s_negate, .logical_not, .not => if (wc >= 4) {
                    const operand = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const uop: ir.UnaryOperator = switch (ri.op) {
                        .f_negate, .s_negate => .negate,
                        .logical_not => .logical_not,
                        .not => .bitwise_not,
                        else => unreachable,
                    };
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .unary = .{ .op = uop, .expr = operand } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .i_add, .f_add, .i_sub, .f_sub, .i_mul, .f_mul, .u_div, .s_div, .f_div, .u_mod, .s_rem, .s_mod, .f_rem, .f_mod, .vector_times_scalar, .matrix_times_scalar, .vector_times_matrix, .matrix_times_vector, .matrix_times_matrix, .logical_equal, .logical_not_equal, .logical_or, .logical_and, .i_equal, .i_not_equal, .u_greater_than, .s_greater_than, .u_greater_than_equal, .s_greater_than_equal, .u_less_than, .s_less_than, .u_less_than_equal, .s_less_than_equal, .f_ord_equal, .f_ord_not_equal, .f_ord_less_than, .f_ord_greater_than, .f_ord_less_than_equal, .f_ord_greater_than_equal, .shift_right_logical, .shift_right_arithmetic, .shift_left_logical, .bitwise_or, .bitwise_xor, .bitwise_and => if (wc >= 5) {
                    const lhs = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const rhs = try Helper.resolve(allocator, &mod, &ep.function, inst[4], &ssa_expr, &global_map, &const_map);
                    const bop: ir.BinaryOperator = switch (ri.op) {
                        .i_add, .f_add => .add,
                        .i_sub, .f_sub => .subtract,
                        .i_mul, .f_mul, .vector_times_scalar, .matrix_times_scalar, .vector_times_matrix, .matrix_times_vector, .matrix_times_matrix => .multiply,
                        .u_div, .s_div, .f_div => .divide,
                        .u_mod, .s_rem, .s_mod, .f_rem, .f_mod => .modulo,
                        .logical_equal, .i_equal, .f_ord_equal => .equal,
                        .logical_not_equal, .i_not_equal, .f_ord_not_equal => .not_equal,
                        .u_less_than, .s_less_than, .f_ord_less_than => .less,
                        .u_less_than_equal, .s_less_than_equal, .f_ord_less_than_equal => .less_equal,
                        .u_greater_than, .s_greater_than, .f_ord_greater_than => .greater,
                        .u_greater_than_equal, .s_greater_than_equal, .f_ord_greater_than_equal => .greater_equal,
                        .bitwise_and => .and_op,
                        .bitwise_xor => .exclusive_or,
                        .bitwise_or => .inclusive_or,
                        .logical_and => .logical_and,
                        .logical_or => .logical_or,
                        .shift_left_logical => .shift_left,
                        .shift_right_logical, .shift_right_arithmetic => .shift_right,
                        else => unreachable,
                    };
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .binary = .{ .op = bop, .left = lhs, .right = rhs } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .dot => if (wc >= 5) {
                    const a0 = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const a1 = try Helper.resolve(allocator, &mod, &ep.function, inst[4], &ssa_expr, &global_map, &const_map);
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .math = .{ .fun = .dot, .arg = a0, .arg1 = a1 } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .select => if (wc >= 6) {
                    const cond = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const acc = try Helper.resolve(allocator, &mod, &ep.function, inst[4], &ssa_expr, &global_map, &const_map);
                    const rej = try Helper.resolve(allocator, &mod, &ep.function, inst[5], &ssa_expr, &global_map, &const_map);
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .select = .{ .condition = cond, .accept = acc, .reject = rej } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .convert_f_to_u, .convert_f_to_s, .convert_s_to_f, .convert_u_to_f, .u_convert, .s_convert, .f_convert, .bitcast => if (wc >= 4) {
                    const ty_h = type_map.get(inst[1]) orelse return error.InvalidType;
                    const sc = mod.types.get(ty_h).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
                    const operand = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .as = .{
                        .expr = operand,
                        .kind = sc.kind,
                        .convert = if (ri.op == .bitcast) null else sc.width,
                    } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .dpdx, .dpdy, .fwidth => if (wc >= 4) {
                    const operand = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const axis: ir.DerivativeAxis = switch (ri.op) {
                        .dpdx => .x,
                        .dpdy => .y,
                        .fwidth => .width,
                        else => unreachable,
                    };
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .derivative = .{ .axis = axis, .expr = operand } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .ext_inst => if (wc >= 6 and inst[3] == glsl_ext_id) {
                    const mop = mapGlslMath(@enumFromInt(inst[4])) orelse {
                        setDiag(diag, ri.word_offset, inst[2], "unsupported GLSL.std.450 extended instruction");
                        return error.UnsupportedInstruction;
                    };
                    const a0 = try Helper.resolve(allocator, &mod, &ep.function, inst[5], &ssa_expr, &global_map, &const_map);
                    const a1 = if (wc >= 7) try Helper.resolve(allocator, &mod, &ep.function, inst[6], &ssa_expr, &global_map, &const_map) else null;
                    const a2 = if (wc >= 8) try Helper.resolve(allocator, &mod, &ep.function, inst[7], &ssa_expr, &global_map, &const_map) else null;
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .math = .{ .fun = mop, .arg = a0, .arg1 = a1, .arg2 = a2 } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .sampled_image => if (wc >= 5) {
                    try sampled_pairs.put(allocator, inst[2], .{ .img = inst[3], .smp = inst[4] });
                },
                .image_sample_implicit_lod, .image_sample_explicit_lod => if (wc >= 5) {
                    const pair = sampled_pairs.get(inst[3]) orelse return error.MalformedSpirv;
                    const img_eh = try Helper.resolve(allocator, &mod, &ep.function, pair.img, &ssa_expr, &global_map, &const_map);
                    const smp_eh = try Helper.resolve(allocator, &mod, &ep.function, pair.smp, &ssa_expr, &global_map, &const_map);
                    const coord = try Helper.resolve(allocator, &mod, &ep.function, inst[4], &ssa_expr, &global_map, &const_map);
                    var level: ir.SampleLevel = .auto;
                    if (ri.op == .image_sample_explicit_lod and wc >= 7) {
                        const lod_eh = try Helper.resolve(allocator, &mod, &ep.function, inst[6], &ssa_expr, &global_map, &const_map);
                        level = .{ .exact = lod_eh };
                    }
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .image_sample = .{
                        .image = img_eh,
                        .sampler = smp_eh,
                        .coordinate = coord,
                        .level = level,
                    } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .image_read, .image_fetch => if (wc >= 5) {
                    const img_eh = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const coord = try Helper.resolve(allocator, &mod, &ep.function, inst[4], &ssa_expr, &global_map, &const_map);
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .image_load = .{ .image = img_eh, .coordinate = coord } }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .image_write => if (wc >= 4) {
                    const img_eh = try Helper.resolve(allocator, &mod, &ep.function, inst[1], &ssa_expr, &global_map, &const_map);
                    const coord = try Helper.resolve(allocator, &mod, &ep.function, inst[2], &ssa_expr, &global_map, &const_map);
                    const val = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    try ep.function.body.append(allocator, .{ .image_store = .{ .image = img_eh, .coordinate = coord, .value = val } }, span);
                },
                .array_length => if (wc >= 5) {
                    const base = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const mem = try ep.function.emitExpr(allocator, &ep.function.body, .{ .access_index = .{ .base = base, .index = inst[4] } }, span);
                    const eh = try ep.function.emitExpr(allocator, &ep.function.body, .{ .array_length = mem }, span);
                    try ssa_expr.put(allocator, inst[2], eh);
                },
                .control_barrier => try ep.function.body.append(allocator, .{ .barrier = .{ .workgroup = true, .storage = true } }, span),
                .memory_barrier => try ep.function.body.append(allocator, .{ .barrier = .{ .storage = true } }, span),
                .atomic_i_add, .atomic_i_sub, .atomic_s_min, .atomic_u_min, .atomic_s_max, .atomic_u_max, .atomic_and, .atomic_or, .atomic_xor, .atomic_exchange => if (wc >= 7) {
                    const ty_h = type_map.get(inst[1]) orelse return error.InvalidType;
                    const ptr = try Helper.resolve(allocator, &mod, &ep.function, inst[3], &ssa_expr, &global_map, &const_map);
                    const val = try Helper.resolve(allocator, &mod, &ep.function, inst[6], &ssa_expr, &global_map, &const_map);
                    const res_eh = try ep.function.appendExpr(allocator, .{ .atomic_result = .{ .ty = ty_h } }, span);
                    try ssa_expr.put(allocator, inst[2], res_eh);
                    const afun: ir.AtomicFunction = switch (ri.op) {
                        .atomic_i_add => .add,
                        .atomic_i_sub => .subtract,
                        .atomic_s_min, .atomic_u_min => .min,
                        .atomic_s_max, .atomic_u_max => .max,
                        .atomic_and => .and_op,
                        .atomic_or => .inclusive_or,
                        .atomic_xor => .exclusive_or,
                        .atomic_exchange => .{ .exchange = null },
                        else => unreachable,
                    };
                    try ep.function.body.append(allocator, .{ .atomic = .{ .pointer = ptr, .fun = afun, .value = val, .result = res_eh } }, span);
                },
                .kill, .demote_to_helper_invocation, .terminate_invocation => {
                    try ep.function.body.append(allocator, .kill, span);
                },
                .@"return" => {
                    if (out_slots.items.len == 0) {
                        try ep.function.body.append(allocator, .{ .return_stmt = null }, span);
                    } else if (out_slots.items.len == 1) {
                        const ptr = ssa_expr.get(out_slots.items[0].spv_var).?;
                        const loaded = try ep.function.emitExpr(allocator, &ep.function.body, .{ .load = .{ .pointer = ptr } }, span);
                        try ep.function.body.append(allocator, .{ .return_stmt = loaded }, span);
                    } else {
                        const comps = try allocator.alloc(ir.ExprHandle, out_slots.items.len);
                        errdefer allocator.free(comps);
                        for (out_slots.items, 0..) |os, oi| {
                            const ptr = ssa_expr.get(os.spv_var).?;
                            comps[oi] = try ep.function.emitExpr(allocator, &ep.function.body, .{ .load = .{ .pointer = ptr } }, span);
                        }
                        const ret_val = try ep.function.emitExpr(allocator, &ep.function.body, .{ .compose = .{ .ty = out_struct_ty.?, .components = comps } }, span);
                        try ep.function.body.append(allocator, .{ .return_stmt = ret_val }, span);
                    }
                },
                else => {},
            }
        }

        try mod.entry_points.append(allocator, ep);
    }

    return mod;
}

fn spvAccess(
    var_dec: SpvDec,
    struct_dec: SpvDec,
    struct_id: u32,
    struct_ty: ir.Type,
    mdecs: *const std.AutoHashMapUnmanaged(MemberKey, SpvMemberDec),
) ir.StorageAccess {
    var nw = var_dec.non_writable or struct_dec.non_writable;
    var nr = var_dec.non_readable or struct_dec.non_readable;
    if (struct_ty.inner == .struct_type and struct_ty.inner.struct_type.members.len > 0) {
        var all_nw = true;
        var all_nr = true;
        for (0..struct_ty.inner.struct_type.members.len) |mi| {
            const md = mdecs.get(.{ .sid = struct_id, .member = @intCast(mi) }) orelse SpvMemberDec{};
            if (!md.non_writable) all_nw = false;
            if (!md.non_readable) all_nr = false;
        }
        if (all_nw) nw = true;
        if (all_nr) nr = true;
    }
    return .{ .load = !nr, .store = !nw };
}

test "SPIR-V frontend lifts compare/math.spv and affine3d.spv into valid portable IR" {
    const alloc = std.testing.allocator;
    const valid = @import("../valid.zig");
    const pass = @import("../pass.zig");

    {
        var pdiag: Diagnostic = .{};
        var mod = try parseBytes(alloc, @embedFile("compare_math_spv"), &pdiag);
        defer mod.deinit();

        const v: valid.Validator = .{};
        var vdiag: valid.Diagnostic = .{};
        var info = try v.validate(alloc, &mod, &vdiag);
        defer info.deinit();
        try std.testing.expect(!vdiag.isError());

        var refl = try pass.reflectModule(alloc, &mod, &info);
        defer refl.deinit();
        try std.testing.expectEqual(@as(usize, 1), refl.entry_points.len);
        try std.testing.expectEqualStrings("main", refl.entry_points[0].name);
        try std.testing.expectEqual([3]u32{ 64, 1, 1 }, refl.entry_points[0].workgroup_size);
        const r = refl.findResource(1, 0) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, 4), r.min_binding_size);
        try std.testing.expect(r.space.storage.store and r.space.storage.load);
        try std.testing.expect(r.visibility.compute);
    }

    {
        var pdiag: Diagnostic = .{};
        var mod = try parseBytes(alloc, @embedFile("../spirv/fixtures/affine3d.spv"), &pdiag);
        defer mod.deinit();

        const v: valid.Validator = .{};
        var vdiag: valid.Diagnostic = .{};
        var info = try v.validate(alloc, &mod, &vdiag);
        defer info.deinit();
        try std.testing.expect(!vdiag.isError());

        var refl = try pass.reflectModule(alloc, &mod, &info);
        defer refl.deinit();
        try std.testing.expectEqual([3]u32{ 8, 4, 2 }, refl.entry_points[0].workgroup_size);
        const ub = refl.findResource(0, 2) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, 16), ub.min_binding_size);
        const ro = refl.findResource(1, 3) orelse return error.TestUnexpectedResult;
        try std.testing.expect(ro.space.storage.load and !ro.space.storage.store);
        const rw = refl.findResource(1, 7) orelse return error.TestUnexpectedResult;
        try std.testing.expect(rw.space.storage.load and rw.space.storage.store);
    }
}
