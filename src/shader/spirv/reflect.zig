//! Pure-Zig SPIR-V reflection extracting entry points, execution models,
//! workgroup dimensions, descriptor sets/bindings, storage access, resource
//! kinds, buffer layout sizes, image metadata, input/output locations,
//! built-ins, call-graph reachability, and `GLSL.std.450` imports directly
//! from binary SPIR-V words.
const std = @import("std");
const spec = @import("spec.zig");
const types = @import("types.zig");
const validator = @import("validator.zig");

pub const ReflectError = error{
    InvalidSpirv,
    OutOfMemory,
};

fn readStringAndWords(words: []const u32, allocator: std.mem.Allocator) !struct { text: []u8, word_len: usize } {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (words, 0..) |w, wi| {
        for (0..4) |bi| {
            const ch: u8 = @truncate(w >> @intCast(bi * 8));
            if (ch == 0) {
                return .{ .text = try out.toOwnedSlice(allocator), .word_len = wi + 1 };
            }
            try out.append(allocator, ch);
        }
    }
    return error.InvalidSpirv;
}

const DecorationState = struct {
    set: ?u32 = null,
    binding: ?u32 = null,
    location: ?u32 = null,
    built_in: ?spec.BuiltIn = null,
    block: bool = false,
    buffer_block: bool = false,
    non_writable: bool = false,
    non_readable: bool = false,
    array_stride: ?u32 = null,
    matrix_stride: ?u32 = null,
    spec_id: ?u32 = null,
};

const MemberDecorationState = struct {
    offset: ?u32 = null,
    matrix_stride: ?u32 = null,
    non_writable: bool = false,
    non_readable: bool = false,
    row_major: bool = false,
};

const MemberKey = struct {
    struct_id: u32,
    member: u32,
};

const TypeInfo = union(enum) {
    void,
    bool,
    int: struct { width: u32, signed: bool },
    float: struct { width: u32 },
    vector: struct { elem: u32, count: u32 },
    matrix: struct { col_type: u32, cols: u32 },
    image: struct {
        sampled_type: u32,
        dim: spec.Dim,
        depth: u32,
        arrayed: bool,
        multisampled: bool,
        sampled: u32,
        format: spec.ImageFormat,
        access_qualifier: ?spec.AccessQualifier,
    },
    sampler,
    sampled_image: struct { image_type: u32 },
    array: struct { elem: u32, len_id: u32 },
    runtime_array: struct { elem: u32 },
    struct_type: struct { members: []u32 },
    pointer: struct { storage_class: spec.StorageClass, pointee: u32 },
    acceleration_structure,
};

const ConstVal = union(enum) {
    u64_val: u64,
    composite: []u32,
};

const ExecModeState = struct {
    local_size: ?[3]u32 = null,
    local_size_ids: ?[3]u32 = null,
};

const RawVar = struct {
    var_id: u32,
    ptr_type_id: u32,
    storage_class: spec.StorageClass,
};

const FuncUsage = struct {
    callees: std.ArrayList(u32) = .empty,
    vars: std.ArrayList(u32) = .empty,

    fn deinit(self: *FuncUsage, allocator: std.mem.Allocator) void {
        self.callees.deinit(allocator);
        self.vars.deinit(allocator);
    }
};

fn setDiag(diag: ?*types.Diagnostic, kind: types.DiagnosticKind, word_offset: ?usize, id: ?u32, detail: []const u8) void {
    if (diag) |d| {
        d.* = .{ .kind = kind, .word_offset = word_offset, .id = id, .detail = detail };
    }
}

pub fn reflectBytes(allocator: std.mem.Allocator, bytes: []const u8, diag: ?*types.Diagnostic) ReflectError!types.ModuleReflection {
    if (bytes.len < 20) {
        setDiag(diag, .malformed_header, 0, null, "SPIR-V bytecode shorter than 20-byte header");
        return error.InvalidSpirv;
    }
    if (bytes.len % 4 != 0) {
        setDiag(diag, .unaligned_bytecode, null, null, "SPIR-V bytecode length is not a multiple of 4 bytes");
        return error.InvalidSpirv;
    }
    const word_count = bytes.len / 4;
    const words = try allocator.alloc(u32, word_count);
    defer allocator.free(words);
    for (0..word_count) |idx| {
        words[idx] = std.mem.readInt(u32, bytes[idx * 4 ..][0..4], .little);
    }
    return reflectWithDiagnostic(allocator, words, diag);
}

pub fn reflect(allocator: std.mem.Allocator, words: []const u32) ReflectError!types.ModuleReflection {
    return reflectWithDiagnostic(allocator, words, null);
}

pub fn reflectWithDiagnostic(allocator: std.mem.Allocator, words: []const u32, diag: ?*types.Diagnostic) ReflectError!types.ModuleReflection {
    _ = validator.validateWithDiagnostic(allocator, words, diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSpirv,
    };

    var mod = types.ModuleReflection.init(allocator);
    errdefer mod.deinit();
    mod.version = words[1];
    mod.bound = words[3];

    var decs: std.AutoHashMapUnmanaged(u32, DecorationState) = .empty;
    defer decs.deinit(allocator);

    var member_decs: std.AutoHashMapUnmanaged(MemberKey, MemberDecorationState) = .empty;
    defer member_decs.deinit(allocator);

    var names: std.AutoHashMapUnmanaged(u32, []u8) = .empty;
    defer {
        var it = names.valueIterator();
        while (it.next()) |n| allocator.free(n.*);
        names.deinit(allocator);
    }

    var types_map: std.AutoHashMapUnmanaged(u32, TypeInfo) = .empty;
    defer {
        var it = types_map.valueIterator();
        while (it.next()) |ti| {
            switch (ti.*) {
                .struct_type => |st| allocator.free(st.members),
                else => {},
            }
        }
        types_map.deinit(allocator);
    }

    var consts: std.AutoHashMapUnmanaged(u32, ConstVal) = .empty;
    defer {
        var it = consts.valueIterator();
        while (it.next()) |cv| {
            switch (cv.*) {
                .composite => |c| allocator.free(c),
                else => {},
            }
        }
        consts.deinit(allocator);
    }

    var exec_modes: std.AutoHashMapUnmanaged(u32, ExecModeState) = .empty;
    defer exec_modes.deinit(allocator);

    var raw_vars: std.ArrayList(RawVar) = .empty;
    defer raw_vars.deinit(allocator);
    var global_var_set: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer global_var_set.deinit(allocator);

    var func_usage: std.AutoHashMapUnmanaged(u32, FuncUsage) = .empty;
    defer {
        var it = func_usage.valueIterator();
        while (it.next()) |fu| fu.deinit(allocator);
        func_usage.deinit(allocator);
    }

    // Track sampler loads / sampled images to detect comparison sampler usage.
    var loaded_var_of: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer loaded_var_of.deinit(allocator);
    var sampled_image_sampler_var: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer sampled_image_sampler_var.deinit(allocator);
    var comparison_samplers: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer comparison_samplers.deinit(allocator);

    var current_func: ?u32 = null;
    var workgroup_size_const_id: ?u32 = null;

    var i: usize = 5;
    while (i < words.len) {
        const hw = words[i];
        const wc = spec.decodeWordCount(hw);
        const op: spec.Op = @enumFromInt(spec.decodeOpcode(hw));
        const inst = words[i .. i + wc];

        switch (op) {
            .ext_inst_import => {
                if (wc >= 3) {
                    const str = readStringAndWords(inst[2..], allocator) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            setDiag(diag, .malformed_header, i, inst[1], "unterminated string in OpExtInstImport");
                            return error.InvalidSpirv;
                        },
                    };
                    defer allocator.free(str.text);
                    if (std.mem.eql(u8, str.text, "GLSL.std.450")) mod.uses_glsl_std450 = true;
                }
            },
            .name => {
                if (wc >= 3) {
                    const target = inst[1];
                    const str = readStringAndWords(inst[2..], allocator) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            setDiag(diag, .malformed_header, i, target, "unterminated string in OpName");
                            return error.InvalidSpirv;
                        },
                    };
                    if (names.fetchPut(allocator, target, str.text) catch |err| {
                        allocator.free(str.text);
                        return err;
                    }) |old| {
                        allocator.free(old.value);
                    }
                }
            },
            .entry_point => {
                if (wc < 4) {
                    setDiag(diag, .invalid_word_count, i, null, "OpEntryPoint too short");
                    return error.InvalidSpirv;
                }
                const model: spec.ExecutionModel = @enumFromInt(inst[1]);
                const fid = inst[2];
                const str = readStringAndWords(inst[3..], allocator) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        setDiag(diag, .malformed_header, i, fid, "unterminated entry point name");
                        return error.InvalidSpirv;
                    },
                };
                errdefer allocator.free(str.text);
                const iface_start = 3 + str.word_len;
                const iface_slice: []u32 = if (iface_start < wc) try allocator.dupe(u32, inst[iface_start..wc]) else &.{};
                errdefer if (iface_slice.len > 0) allocator.free(iface_slice);
                try mod.entries.append(allocator, .{
                    .model = model,
                    .func_id = fid,
                    .name = str.text,
                    .interface_vars = iface_slice,
                });
            },
            .execution_mode => {
                if (wc >= 3) {
                    const fid = inst[1];
                    const mode: spec.ExecutionMode = @enumFromInt(inst[2]);
                    const gop = try exec_modes.getOrPutValue(allocator, fid, .{});
                    if (mode == .local_size and wc >= 6) {
                        gop.value_ptr.local_size = .{ inst[3], inst[4], inst[5] };
                    }
                }
            },
            .execution_mode_id => {
                if (wc >= 3) {
                    const fid = inst[1];
                    const mode: spec.ExecutionMode = @enumFromInt(inst[2]);
                    const gop = try exec_modes.getOrPutValue(allocator, fid, .{});
                    if (mode == .local_size_id and wc >= 6) {
                        gop.value_ptr.local_size_ids = .{ inst[3], inst[4], inst[5] };
                    }
                }
            },
            .decorate => {
                if (wc >= 3) {
                    const target = inst[1];
                    const dec: spec.Decoration = @enumFromInt(inst[2]);
                    const gop = try decs.getOrPutValue(allocator, target, .{});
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
                            const bi: spec.BuiltIn = @enumFromInt(inst[3]);
                            gop.value_ptr.built_in = bi;
                            if (bi == .workgroup_size) workgroup_size_const_id = target;
                        },
                        .block => gop.value_ptr.block = true,
                        .buffer_block => gop.value_ptr.buffer_block = true,
                        .non_writable => gop.value_ptr.non_writable = true,
                        .non_readable => gop.value_ptr.non_readable = true,
                        .array_stride => if (wc >= 4) {
                            gop.value_ptr.array_stride = inst[3];
                        },
                        .matrix_stride => if (wc >= 4) {
                            gop.value_ptr.matrix_stride = inst[3];
                        },
                        .spec_id => if (wc >= 4) {
                            gop.value_ptr.spec_id = inst[3];
                        },
                        else => {},
                    }
                }
            },
            .member_decorate => {
                if (wc >= 4) {
                    const key: MemberKey = .{ .struct_id = inst[1], .member = inst[2] };
                    const dec: spec.Decoration = @enumFromInt(inst[3]);
                    const gop = try member_decs.getOrPutValue(allocator, key, .{});
                    switch (dec) {
                        .offset => if (wc >= 5) {
                            gop.value_ptr.offset = inst[4];
                        },
                        .matrix_stride => if (wc >= 5) {
                            gop.value_ptr.matrix_stride = inst[4];
                        },
                        .non_writable => gop.value_ptr.non_writable = true,
                        .non_readable => gop.value_ptr.non_readable = true,
                        .row_major => gop.value_ptr.row_major = true,
                        else => {},
                    }
                }
            },
            .type_void => if (wc >= 2) try types_map.put(allocator, inst[1], .void),
            .type_bool => if (wc >= 2) try types_map.put(allocator, inst[1], .bool),
            .type_int => if (wc >= 4) try types_map.put(allocator, inst[1], .{ .int = .{ .width = inst[2], .signed = inst[3] != 0 } }),
            .type_float => if (wc >= 3) try types_map.put(allocator, inst[1], .{ .float = .{ .width = inst[2] } }),
            .type_vector => if (wc >= 4) try types_map.put(allocator, inst[1], .{ .vector = .{ .elem = inst[2], .count = inst[3] } }),
            .type_matrix => if (wc >= 4) try types_map.put(allocator, inst[1], .{ .matrix = .{ .col_type = inst[2], .cols = inst[3] } }),
            .type_image => if (wc >= 9) try types_map.put(allocator, inst[1], .{ .image = .{
                .sampled_type = inst[2],
                .dim = @enumFromInt(inst[3]),
                .depth = inst[4],
                .arrayed = inst[5] != 0,
                .multisampled = inst[6] != 0,
                .sampled = inst[7],
                .format = @enumFromInt(inst[8]),
                .access_qualifier = if (wc >= 10) @enumFromInt(inst[9]) else null,
            } }),
            .type_sampler => if (wc >= 2) try types_map.put(allocator, inst[1], .sampler),
            .type_sampled_image => if (wc >= 3) try types_map.put(allocator, inst[1], .{ .sampled_image = .{ .image_type = inst[2] } }),
            .type_array => if (wc >= 4) try types_map.put(allocator, inst[1], .{ .array = .{ .elem = inst[2], .len_id = inst[3] } }),
            .type_runtime_array => if (wc >= 3) try types_map.put(allocator, inst[1], .{ .runtime_array = .{ .elem = inst[2] } }),
            .type_struct => if (wc >= 2) {
                const members = try allocator.dupe(u32, inst[2..wc]);
                if (types_map.fetchPut(allocator, inst[1], .{ .struct_type = .{ .members = members } }) catch |err| {
                    allocator.free(members);
                    return err;
                }) |old| {
                    if (old.value == .struct_type) allocator.free(old.value.struct_type.members);
                }
            },
            .type_pointer => if (wc >= 4) try types_map.put(allocator, inst[1], .{
                .pointer = .{ .storage_class = @enumFromInt(inst[2]), .pointee = inst[3] },
            }),
            .type_acceleration_structure_khr => if (wc >= 2) try types_map.put(allocator, inst[1], .acceleration_structure),
            .constant, .spec_constant => if (wc >= 4) {
                const val: u64 = if (wc >= 5)
                    (@as(u64, inst[4]) << 32) | inst[3]
                else
                    inst[3];
                try consts.put(allocator, inst[2], .{ .u64_val = val });
            },
            .constant_composite, .spec_constant_composite => if (wc >= 3) {
                const elems = try allocator.dupe(u32, inst[3..wc]);
                if (consts.fetchPut(allocator, inst[2], .{ .composite = elems }) catch |err| {
                    allocator.free(elems);
                    return err;
                }) |old| {
                    if (old.value == .composite) allocator.free(old.value.composite);
                }
            },
            .variable => {
                if (wc >= 4 and current_func == null) {
                    const ptr_tid = inst[1];
                    const vid = inst[2];
                    const storage: spec.StorageClass = @enumFromInt(inst[3]);
                    if (storage != .function and storage != .private) {
                        try raw_vars.append(allocator, .{
                            .var_id = vid,
                            .ptr_type_id = ptr_tid,
                            .storage_class = storage,
                        });
                        try global_var_set.put(allocator, vid, {});
                    }
                }
            },
            .function => {
                if (wc >= 5) {
                    current_func = inst[2];
                    _ = try func_usage.getOrPutValue(allocator, inst[2], .{});
                }
            },
            .function_end => {
                current_func = null;
            },
            else => {
                if (current_func) |fid| {
                    const fu = func_usage.getPtr(fid).?;
                    if (op == .function_call and wc >= 4) {
                        try fu.callees.append(allocator, inst[3]);
                    }
                    if (op == .load and wc >= 4) {
                        if (global_var_set.contains(inst[3])) {
                            try loaded_var_of.put(allocator, inst[2], inst[3]);
                        }
                    } else if (op == .sampled_image and wc >= 5) {
                        if (loaded_var_of.get(inst[4])) |smp_var| {
                            try sampled_image_sampler_var.put(allocator, inst[2], smp_var);
                        }
                    } else if ((op == .image_sample_dref_implicit_lod or op == .image_sample_dref_explicit_lod or op == .image_dref_gather) and wc >= 4) {
                        if (sampled_image_sampler_var.get(inst[3])) |smp_var| {
                            try comparison_samplers.put(allocator, smp_var, {});
                        }
                    }
                    // Scan operands (skip result type & result id where present) for global variable IDs.
                    const first_op: usize = switch (op) {
                        .store, .control_barrier, .memory_barrier, .image_write => 1,
                        .function_call => 4,
                        else => if (wc >= 4) 3 else 1,
                    };
                    if (first_op < wc) {
                        for (inst[first_op..wc]) |operand| {
                            if (global_var_set.contains(operand)) {
                                try fu.vars.append(allocator, operand);
                            }
                        }
                    }
                }
            },
        }
        i += wc;
    }

    // Resolve WorkgroupSize built-in composite if present.
    var builtin_wg_size: ?[3]u32 = null;
    if (workgroup_size_const_id) |wg_id| {
        if (consts.get(wg_id)) |cv| {
            if (cv == .composite and cv.composite.len == 3) {
                if (resolveConstU32(&consts, cv.composite[0])) |x| {
                    if (resolveConstU32(&consts, cv.composite[1])) |y| {
                        if (resolveConstU32(&consts, cv.composite[2])) |z| {
                            builtin_wg_size = .{ x, y, z };
                        }
                    }
                }
            }
        }
    }

    // Populate entry points with resolved local_size and statically reachable bindings.
    for (mod.entries.items) |*entry| {
        if (exec_modes.get(entry.func_id)) |em| {
            if (em.local_size) |ls| {
                entry.local_size = ls;
            } else if (em.local_size_ids) |ids| {
                if (resolveConstU32(&consts, ids[0])) |x| {
                    if (resolveConstU32(&consts, ids[1])) |y| {
                        if (resolveConstU32(&consts, ids[2])) |z| {
                            entry.local_size = .{ x, y, z };
                        }
                    }
                }
            }
        }
        if (entry.local_size == null and entry.model == .gl_compute) {
            entry.local_size = builtin_wg_size;
        }
        entry.used_bindings = try collectReachableVars(allocator, entry.func_id, entry.interface_vars, &func_usage);
    }

    // Resolve all global variables with full type, access, layout, and image info.
    for (raw_vars.items) |rv| {
        const d = decs.get(rv.var_id) orelse DecorationState{};
        const name_copy: ?[]u8 = if (names.get(rv.var_id)) |n| try allocator.dupe(u8, n) else null;
        errdefer if (name_copy) |n| allocator.free(n);

        var binding: types.ReflectedBinding = .{
            .var_id = rv.var_id,
            .name = name_copy,
            .set = d.set orelse 0,
            .binding = d.binding orelse 0,
            .has_set = d.set != null,
            .has_binding = d.binding != null,
            .storage_class = rv.storage_class,
            .location = d.location,
            .built_in = d.built_in,
        };
        errdefer if (binding.member_offsets.len > 0) allocator.free(binding.member_offsets);

        const ptr_info = types_map.get(rv.ptr_type_id);
        const pointee_id: ?u32 = if (ptr_info) |pi| switch (pi) {
            .pointer => |p| p.pointee,
            else => null,
        } else null;

        if (pointee_id) |pid| {
            // Unwrap outer array / runtime array for descriptor binding arrays.
            var inner_id = pid;
            if (types_map.get(pid)) |ti| switch (ti) {
                .array => |arr| {
                    if (rv.storage_class == .uniform or rv.storage_class == .storage_buffer or rv.storage_class == .uniform_constant) {
                        binding.array_len = resolveConstU32(&consts, arr.len_id);
                        inner_id = arr.elem;
                    }
                },
                .runtime_array => |rarr| {
                    if (rv.storage_class == .uniform or rv.storage_class == .storage_buffer or rv.storage_class == .uniform_constant) {
                        binding.is_runtime_array = true;
                        inner_id = rarr.elem;
                    }
                },
                else => {},
            };

            const inner_dec = decs.get(inner_id) orelse DecorationState{};
            const inner_type = types_map.get(inner_id);

            switch (rv.storage_class) {
                .storage_buffer => {
                    binding.resource_kind = .storage_buffer;
                    binding.access = resolveBufferAccess(d, inner_dec, inner_id, inner_type, &member_decs);
                    const sz = computeTypeMinSize(&types_map, &decs, &member_decs, &consts, inner_id, 0);
                    binding.min_binding_size = sz;
                    binding.struct_size_bytes = std.math.cast(u32, sz) orelse std.math.maxInt(u32);
                    binding.element_stride = resolveElementStride(&types_map, &decs, inner_id);
                    binding.member_offsets = try collectMemberOffsets(allocator, &types_map, &member_decs, inner_id);
                },
                .uniform => {
                    if (inner_dec.buffer_block) {
                        binding.resource_kind = .storage_buffer;
                        binding.access = resolveBufferAccess(d, inner_dec, inner_id, inner_type, &member_decs);
                    } else {
                        binding.resource_kind = .uniform_buffer;
                        binding.access = .read_only;
                    }
                    const sz = computeTypeMinSize(&types_map, &decs, &member_decs, &consts, inner_id, 0);
                    binding.min_binding_size = sz;
                    binding.struct_size_bytes = std.math.cast(u32, sz) orelse std.math.maxInt(u32);
                    binding.element_stride = resolveElementStride(&types_map, &decs, inner_id);
                    binding.member_offsets = try collectMemberOffsets(allocator, &types_map, &member_decs, inner_id);
                },
                .uniform_constant => {
                    if (inner_type) |it| switch (it) {
                        .sampler => {
                            binding.resource_kind = .sampler;
                            binding.is_comparison_sampler = comparison_samplers.contains(rv.var_id);
                        },
                        .image => |img| {
                            binding.image_dim = img.dim;
                            binding.image_arrayed = img.arrayed;
                            binding.image_multisampled = img.multisampled;
                            binding.image_depth = img.depth == 1;
                            binding.image_format = img.format;
                            binding.image_sample_kind = resolveSampleKind(&types_map, img.sampled_type, img.depth == 1);
                            if (img.sampled == 2) {
                                binding.resource_kind = .storage_image;
                                binding.access = resolveImageAccess(d, img.access_qualifier);
                            } else {
                                binding.resource_kind = .sampled_texture;
                                binding.access = .read_only;
                            }
                        },
                        .sampled_image => |si| {
                            binding.resource_kind = .combined_image_sampler;
                            if (types_map.get(si.image_type)) |img_ti| {
                                if (img_ti == .image) {
                                    const img = img_ti.image;
                                    binding.image_dim = img.dim;
                                    binding.image_arrayed = img.arrayed;
                                    binding.image_multisampled = img.multisampled;
                                    binding.image_depth = img.depth == 1;
                                    binding.image_sample_kind = resolveSampleKind(&types_map, img.sampled_type, img.depth == 1);
                                }
                            }
                        },
                        .acceleration_structure => {
                            binding.resource_kind = .acceleration_structure;
                            binding.access = .read_only;
                        },
                        else => binding.resource_kind = .unknown,
                    };
                },
                .push_constant => {
                    binding.resource_kind = .push_constant;
                    binding.access = .read_only;
                    const sz = computeTypeMinSize(&types_map, &decs, &member_decs, &consts, inner_id, 0);
                    binding.min_binding_size = sz;
                    binding.struct_size_bytes = std.math.cast(u32, sz) orelse std.math.maxInt(u32);
                    binding.member_offsets = try collectMemberOffsets(allocator, &types_map, &member_decs, inner_id);
                },
                .input => binding.resource_kind = .stage_input,
                .output => binding.resource_kind = .stage_output,
                .workgroup => binding.resource_kind = .workgroup,
                else => binding.resource_kind = .unknown,
            }
        }

        try mod.bindings.append(allocator, binding);
    }

    return mod;
}

fn collectMemberOffsets(
    allocator: std.mem.Allocator,
    types_map: *const std.AutoHashMapUnmanaged(u32, TypeInfo),
    member_decs: *const std.AutoHashMapUnmanaged(MemberKey, MemberDecorationState),
    struct_id: u32,
) ![]u32 {
    const ti = types_map.get(struct_id) orelse return &.{};
    if (ti != .struct_type or ti.struct_type.members.len == 0) return &.{};
    const out = try allocator.alloc(u32, ti.struct_type.members.len);
    for (0..ti.struct_type.members.len) |mi| {
        const md = member_decs.get(.{ .struct_id = struct_id, .member = @intCast(mi) }) orelse MemberDecorationState{};
        out[mi] = md.offset orelse 0;
    }
    return out;
}

fn resolveElementStride(
    types_map: *const std.AutoHashMapUnmanaged(u32, TypeInfo),
    decs: *const std.AutoHashMapUnmanaged(u32, DecorationState),
    type_id: u32,
) u32 {
    const ti = types_map.get(type_id) orelse return 0;
    switch (ti) {
        .runtime_array, .array => return (decs.get(type_id) orelse DecorationState{}).array_stride orelse 0,
        .struct_type => |st| {
            if (st.members.len == 0) return 0;
            const last = st.members[st.members.len - 1];
            if (types_map.get(last)) |lt| {
                if (lt == .runtime_array or lt == .array) {
                    return (decs.get(last) orelse DecorationState{}).array_stride orelse 0;
                }
            }
            return 0;
        },
        else => return 0,
    }
}

fn resolveConstU32(consts: *const std.AutoHashMapUnmanaged(u32, ConstVal), id: u32) ?u32 {
    const cv = consts.get(id) orelse return null;
    return switch (cv) {
        .u64_val => |v| std.math.cast(u32, v),
        else => null,
    };
}

fn resolveSampleKind(types_map: *const std.AutoHashMapUnmanaged(u32, TypeInfo), sampled_type: u32, is_depth: bool) ?types.SampleKind {
    if (is_depth) return .depth;
    const ti = types_map.get(sampled_type) orelse return null;
    return switch (ti) {
        .float => .float,
        .int => |it| if (it.signed) .sint else .uint,
        else => null,
    };
}

fn resolveImageAccess(d: DecorationState, qualifier: ?spec.AccessQualifier) types.StorageAccess {
    if (qualifier) |q| switch (q) {
        .read_only => return .read_only,
        .write_only => return .write_only,
        .read_write => return .read_write,
        _ => {},
    };
    if (d.non_writable and !d.non_readable) return .read_only;
    if (d.non_readable and !d.non_writable) return .write_only;
    return .read_write;
}

fn resolveBufferAccess(
    var_dec: DecorationState,
    struct_dec: DecorationState,
    struct_id: u32,
    struct_type: ?TypeInfo,
    member_decs: *const std.AutoHashMapUnmanaged(MemberKey, MemberDecorationState),
) types.StorageAccess {
    var non_writable = var_dec.non_writable or struct_dec.non_writable;
    var non_readable = var_dec.non_readable or struct_dec.non_readable;
    if (struct_type) |st| {
        if (st == .struct_type and st.struct_type.members.len > 0) {
            var all_nw = true;
            var all_nr = true;
            for (0..st.struct_type.members.len) |mi| {
                const md = member_decs.get(.{ .struct_id = struct_id, .member = @intCast(mi) }) orelse MemberDecorationState{};
                if (!md.non_writable) all_nw = false;
                if (!md.non_readable) all_nr = false;
            }
            if (all_nw) non_writable = true;
            if (all_nr) non_readable = true;
        }
    }
    if (non_writable and !non_readable) return .read_only;
    if (non_readable and !non_writable) return .write_only;
    return .read_write;
}

fn computeTypeMinSize(
    types_map: *const std.AutoHashMapUnmanaged(u32, TypeInfo),
    decs: *const std.AutoHashMapUnmanaged(u32, DecorationState),
    member_decs: *const std.AutoHashMapUnmanaged(MemberKey, MemberDecorationState),
    consts: *const std.AutoHashMapUnmanaged(u32, ConstVal),
    type_id: u32,
    depth: u32,
) u64 {
    if (depth >= 64) return 0;
    const ti = types_map.get(type_id) orelse return 0;
    return switch (ti) {
        .void => 0,
        .bool => 4,
        .int => |it| @max(it.width / 8, 1),
        .float => |fl| @max(fl.width / 8, 1),
        .vector => |vec| computeTypeMinSize(types_map, decs, member_decs, consts, vec.elem, depth + 1) * vec.count,
        .matrix => |mat| blk: {
            const col_sz = computeTypeMinSize(types_map, decs, member_decs, consts, mat.col_type, depth + 1);
            const stride: u64 = if (decs.get(type_id)) |d| (d.matrix_stride orelse @as(u32, @intCast(@max(col_sz, 16)))) else @max(col_sz, 16);
            break :blk stride * mat.cols;
        },
        .array => |arr| blk: {
            const elem_sz = computeTypeMinSize(types_map, decs, member_decs, consts, arr.elem, depth + 1);
            const stride: u64 = if (decs.get(type_id)) |d| (d.array_stride orelse elem_sz) else elem_sz;
            const len: u64 = resolveConstU32(consts, arr.len_id) orelse 0;
            break :blk stride * len;
        },
        .runtime_array => |rarr| blk: {
            const elem_sz = computeTypeMinSize(types_map, decs, member_decs, consts, rarr.elem, depth + 1);
            break :blk if (decs.get(type_id)) |d| (d.array_stride orelse elem_sz) else elem_sz;
        },
        .struct_type => |st| blk: {
            var max_end: u64 = 0;
            for (st.members, 0..) |member_tid, mi| {
                const md = member_decs.get(.{ .struct_id = type_id, .member = @intCast(mi) }) orelse MemberDecorationState{};
                const off: u64 = md.offset orelse max_end;
                var msz = computeTypeMinSize(types_map, decs, member_decs, consts, member_tid, depth + 1);
                if (md.matrix_stride) |ms| {
                    if (types_map.get(member_tid)) |mti| {
                        if (mti == .matrix) {
                            const count: u64 = if (md.row_major) blk2: {
                                if (types_map.get(mti.matrix.col_type)) |cti| {
                                    if (cti == .vector) break :blk2 cti.vector.count;
                                }
                                break :blk2 mti.matrix.cols;
                            } else mti.matrix.cols;
                            msz = @as(u64, ms) * count;
                        }
                    }
                }
                max_end = @max(max_end, off + msz);
            }
            break :blk max_end;
        },
        else => 0,
    };
}

fn collectReachableVars(
    allocator: std.mem.Allocator,
    entry_func: u32,
    interface_vars: []const u32,
    func_usage: *const std.AutoHashMapUnmanaged(u32, FuncUsage),
) ![]u32 {
    var visited_funcs: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited_funcs.deinit(allocator);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(allocator);
    var seen_vars: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen_vars.deinit(allocator);
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(allocator);

    for (interface_vars) |vid| {
        if (!(try seen_vars.getOrPut(allocator, vid)).found_existing) {
            try out.append(allocator, vid);
        }
    }

    try stack.append(allocator, entry_func);
    while (stack.pop()) |fid| {
        if ((try visited_funcs.getOrPut(allocator, fid)).found_existing) continue;
        if (func_usage.get(fid)) |fu| {
            for (fu.vars.items) |vid| {
                if (!(try seen_vars.getOrPut(allocator, vid)).found_existing) {
                    try out.append(allocator, vid);
                }
            }
            for (fu.callees.items) |callee| {
                if (!visited_funcs.contains(callee)) {
                    try stack.append(allocator, callee);
                }
            }
        }
    }

    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.toOwnedSlice(allocator);
}

test "reflect extracts entry point and bindings from real card.frag.spv" {
    const frag_bytes align(4) = @embedFile("fixtures/card.frag.spv").*;
    const frag_words = std.mem.bytesAsSlice(u32, &frag_bytes);
    var info = try reflect(std.testing.allocator, frag_words);
    defer info.deinit();

    try std.testing.expectEqual(@as(usize, 1), info.entries.items.len);
    try std.testing.expectEqualStrings("main", info.entries.items[0].name);
    try std.testing.expectEqual(spec.ExecutionModel.fragment, info.entries.items[0].model);
    try std.testing.expect(info.uses_glsl_std450);
    const ub = info.findBinding(0, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(types.ResourceKind.uniform_buffer, ub.resource_kind);
    try std.testing.expectEqual(types.StorageAccess.read_only, ub.access);
    try std.testing.expect(ub.min_binding_size > 0);
}

test "reflect extracts workgroup size, descriptor set, binding, access, and min size from math.spv" {
    const bytes = @embedFile("compare_math_spv");
    var diag: types.Diagnostic = .{};
    var info = try reflectBytes(std.testing.allocator, bytes, &diag);
    defer info.deinit();

    try std.testing.expect(!diag.isError());
    try std.testing.expectEqual(@as(usize, 1), info.entries.items.len);
    const entry = info.entries.items[0];
    try std.testing.expectEqualStrings("main", entry.name);
    try std.testing.expectEqual(spec.ExecutionModel.gl_compute, entry.model);
    try std.testing.expectEqual(@as(?[3]u32, .{ 64, 1, 1 }), entry.local_size);

    const storage = info.findBinding(1, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(types.ResourceKind.storage_buffer, storage.resource_kind);
    try std.testing.expectEqual(types.StorageAccess.read_write, storage.access);
    try std.testing.expectEqual(@as(u64, 4), storage.min_binding_size);
    try std.testing.expect(storage.has_set and storage.has_binding);
    try std.testing.expectEqualStrings("result", storage.name.?);
}
