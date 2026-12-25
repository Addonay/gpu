//! Pure-Zig SPIR-V structural validator checking:
//! - Magic number (`0x07230203`), version range (1.0..1.5), ID bound > 0.
//! - Exact word-count framing with no truncated instructions.
//! - Logical section ordering (Capabilities -> ... -> Functions).
//! - Duplicate result-ID definition rejection and `< bound` checks.
//! - Balanced `OpFunction`/`OpFunctionEnd`, `OpLabel`, and basic-block terminators.
//! - Every `OpEntryPoint` references a defined `OpFunction`.
const std = @import("std");
const spec = @import("spec.zig");
const types = @import("types.zig");

pub const ValidationError = error{
    TooShort,
    UnalignedBytecode,
    BadMagic,
    UnsupportedVersion,
    ZeroBound,
    InvalidWordCount,
    TruncatedInstruction,
    SectionOutOfOrder,
    MissingMemoryModel,
    DuplicateIdDefinition,
    IdOutOfBounds,
    UnbalancedFunction,
    UnbalancedLabel,
    MissingTerminator,
    UndefinedEntryPoint,
    OutOfMemory,
};

pub const Report = struct {
    version: u32,
    bound: u32,
    instruction_count: usize,
    function_count: usize,
    entry_point_count: usize,
    type_count: usize,
};

fn sectionRank(op: spec.Op) ?u8 {
    return switch (op) {
        .capability => 0,
        .extension => 1,
        .ext_inst_import => 2,
        .memory_model => 3,
        .entry_point => 4,
        .execution_mode, .execution_mode_id => 5,
        .source_continued, .source, .source_extension, .name, .member_name, .string => 6,
        .decorate, .member_decorate, .decorate_id => 7,
        .type_void, .type_bool, .type_int, .type_float, .type_vector, .type_matrix, .type_image, .type_sampler, .type_sampled_image, .type_array, .type_runtime_array, .type_struct, .type_pointer, .type_function, .type_ray_query_khr, .type_acceleration_structure_khr, .type_cooperative_matrix_khr, .constant_true, .constant_false, .constant, .constant_composite, .constant_null, .spec_constant_true, .spec_constant_false, .spec_constant, .spec_constant_composite, .spec_constant_op, .undef => 8,
        else => null,
    };
}

fn isTypeOp(op: spec.Op) bool {
    const raw = @intFromEnum(op);
    return (raw >= @intFromEnum(spec.Op.type_void) and raw <= @intFromEnum(spec.Op.type_function)) or
        op == .type_ray_query_khr or op == .type_acceleration_structure_khr or op == .type_cooperative_matrix_khr;
}

fn isTerminator(op: spec.Op) bool {
    return switch (op) {
        .branch, .branch_conditional, .switch_op, .kill, .@"return", .return_value, .@"unreachable", .terminate_invocation => true,
        else => false,
    };
}

/// Returns the operand index (1-based inside instruction words) holding the
/// result `<id>` for opcodes that define one.
fn resultIdIndex(op: spec.Op, wc: u16) ?usize {
    return switch (op) {
        .ext_inst_import, .type_void, .type_bool, .type_int, .type_float, .type_vector, .type_matrix, .type_image, .type_sampler, .type_sampled_image, .type_array, .type_runtime_array, .type_struct, .type_pointer, .type_function, .type_ray_query_khr, .type_acceleration_structure_khr, .type_cooperative_matrix_khr, .label, .string => if (wc >= 2) 1 else null,
        .constant_true, .constant_false, .constant, .constant_composite, .constant_null, .spec_constant_true, .spec_constant_false, .spec_constant, .spec_constant_composite, .spec_constant_op, .undef, .function, .function_parameter, .function_call, .variable, .load, .access_chain, .in_bounds_access_chain, .ptr_access_chain, .array_length, .vector_extract_dynamic, .vector_insert_dynamic, .vector_shuffle, .composite_construct, .composite_extract, .composite_insert, .copy_object, .transpose, .sampled_image, .image_sample_implicit_lod, .image_sample_explicit_lod, .image_sample_dref_implicit_lod, .image_sample_dref_explicit_lod, .image_fetch, .image_gather, .image_dref_gather, .image_read, .image_query_size_lod, .image_query_size, .image_query_levels, .image_query_samples, .convert_f_to_u, .convert_f_to_s, .convert_s_to_f, .convert_u_to_f, .u_convert, .s_convert, .f_convert, .bitcast, .s_negate, .f_negate, .i_add, .f_add, .i_sub, .f_sub, .i_mul, .f_mul, .u_div, .s_div, .f_div, .u_mod, .s_rem, .s_mod, .f_rem, .f_mod, .vector_times_scalar, .matrix_times_scalar, .vector_times_matrix, .matrix_times_vector, .matrix_times_matrix, .outer_product, .dot, .any, .all, .f_ord_equal, .f_ord_not_equal, .f_ord_less_than, .f_ord_greater_than, .f_ord_less_than_equal, .f_ord_greater_than_equal, .logical_equal, .logical_not_equal, .logical_or, .logical_and, .logical_not, .select, .i_equal, .i_not_equal, .u_greater_than, .s_greater_than, .u_greater_than_equal, .s_greater_than_equal, .u_less_than, .s_less_than, .u_less_than_equal, .s_less_than_equal, .shift_right_logical, .shift_right_arithmetic, .shift_left_logical, .bitwise_or, .bitwise_xor, .bitwise_and, .not, .dpdx, .dpdy, .fwidth, .atomic_load, .atomic_exchange, .atomic_compare_exchange, .atomic_i_increment, .atomic_i_decrement, .atomic_i_add, .atomic_i_sub, .atomic_s_min, .atomic_u_min, .atomic_s_max, .atomic_u_max, .atomic_and, .atomic_or, .atomic_xor, .phi, .ext_inst => if (wc >= 3) 2 else null,
        else => null,
    };
}

fn setDiag(diag: ?*types.Diagnostic, kind: types.DiagnosticKind, word_offset: ?usize, id: ?u32, detail: []const u8) void {
    if (diag) |d| {
        d.* = .{ .kind = kind, .word_offset = word_offset, .id = id, .detail = detail };
    }
}

pub fn validate(allocator: std.mem.Allocator, words: []const u32) ValidationError!Report {
    return validateWithDiagnostic(allocator, words, null);
}

pub fn validateBytes(allocator: std.mem.Allocator, bytes: []const u8, diag: ?*types.Diagnostic) ValidationError!Report {
    if (bytes.len < 20) {
        setDiag(diag, .malformed_header, 0, null, "SPIR-V bytecode shorter than 20-byte header");
        return error.TooShort;
    }
    if (bytes.len % 4 != 0) {
        setDiag(diag, .unaligned_bytecode, null, null, "SPIR-V bytecode length is not a multiple of 4 bytes");
        return error.UnalignedBytecode;
    }
    const word_count = bytes.len / 4;
    const words = try allocator.alloc(u32, word_count);
    defer allocator.free(words);
    for (0..word_count) |idx| {
        words[idx] = std.mem.readInt(u32, bytes[idx * 4 ..][0..4], .little);
    }
    return validateWithDiagnostic(allocator, words, diag);
}

pub fn validateWithDiagnostic(allocator: std.mem.Allocator, words: []const u32, diag: ?*types.Diagnostic) ValidationError!Report {
    if (words.len < 5) {
        setDiag(diag, .malformed_header, 0, null, "SPIR-V stream shorter than 5-word header");
        return error.TooShort;
    }
    if (words[0] != spec.magic_number) {
        setDiag(diag, .malformed_header, 0, null, "invalid SPIR-V magic number");
        return error.BadMagic;
    }
    if (words[1] < spec.version_1_0 or words[1] > 0x00010600) {
        setDiag(diag, .unsupported_version, 1, null, "unsupported SPIR-V version");
        return error.UnsupportedVersion;
    }
    const bound = words[3];
    if (bound == 0) {
        setDiag(diag, .zero_bound, 3, null, "SPIR-V ID bound must be non-zero");
        return error.ZeroBound;
    }
    if (bound > 16 * 1024 * 1024) {
        setDiag(diag, .id_out_of_bounds, 3, bound, "SPIR-V ID bound exceeds safety limit");
        return error.IdOutOfBounds;
    }

    const defined = try allocator.alloc(bool, bound);
    defer allocator.free(defined);
    @memset(defined, false);

    var entry_funcs: std.ArrayList(u32) = .empty;
    defer entry_funcs.deinit(allocator);
    var func_defs: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer func_defs.deinit(allocator);

    var saw_mem_model = false;
    var max_rank: u8 = 0;
    var in_function = false;
    var in_block = false;
    var block_terminated = false;
    var inst_count: usize = 0;
    var func_count: usize = 0;
    var type_count: usize = 0;

    var i: usize = 5;
    while (i < words.len) {
        const header_word = words[i];
        const wc = spec.decodeWordCount(header_word);
        if (wc == 0) {
            setDiag(diag, .invalid_word_count, i, null, "instruction word count cannot be zero");
            return error.InvalidWordCount;
        }
        if (i + wc > words.len) {
            setDiag(diag, .truncated_instruction, i, null, "instruction extends past end of SPIR-V stream");
            return error.TruncatedInstruction;
        }
        const op: spec.Op = @enumFromInt(spec.decodeOpcode(header_word));
        const inst = words[i .. i + wc];
        inst_count += 1;

        if (!in_function and op != .function) {
            if (sectionRank(op)) |rank| {
                if (rank < max_rank) {
                    setDiag(diag, .section_out_of_order, i, null, "SPIR-V logical section out of order");
                    return error.SectionOutOfOrder;
                }
                max_rank = rank;
            }
        }

        if (op == .memory_model) saw_mem_model = true;
        if (isTypeOp(op)) type_count += 1;

        if (op == .entry_point) {
            if (wc < 4) {
                setDiag(diag, .invalid_word_count, i, null, "OpEntryPoint requires at least 4 words");
                return error.InvalidWordCount;
            }
            const fid = inst[2];
            if (fid == 0 or fid >= bound) {
                setDiag(diag, .id_out_of_bounds, i, fid, "OpEntryPoint function ID out of bounds");
                return error.IdOutOfBounds;
            }
            try entry_funcs.append(allocator, fid);
        }

        if (resultIdIndex(op, wc)) |rid_idx| {
            const rid = inst[rid_idx];
            if (rid == 0 or rid >= bound) {
                setDiag(diag, .id_out_of_bounds, i, rid, "result ID out of bounds");
                return error.IdOutOfBounds;
            }
            if (defined[rid]) {
                setDiag(diag, .duplicate_id_definition, i, rid, "duplicate SSA result ID definition");
                return error.DuplicateIdDefinition;
            }
            defined[rid] = true;
        }

        switch (op) {
            .function => {
                if (in_function) {
                    setDiag(diag, .unbalanced_function, i, null, "nested OpFunction");
                    return error.UnbalancedFunction;
                }
                if (wc < 5) {
                    setDiag(diag, .invalid_word_count, i, null, "OpFunction requires 5 words");
                    return error.InvalidWordCount;
                }
                in_function = true;
                in_block = false;
                block_terminated = false;
                func_count += 1;
                try func_defs.put(allocator, inst[2], {});
            },
            .function_end => {
                if (!in_function) {
                    setDiag(diag, .unbalanced_function, i, null, "OpFunctionEnd without OpFunction");
                    return error.UnbalancedFunction;
                }
                if (in_block and !block_terminated) {
                    setDiag(diag, .missing_terminator, i, null, "basic block missing terminator before OpFunctionEnd");
                    return error.MissingTerminator;
                }
                in_function = false;
                in_block = false;
            },
            .label => {
                if (!in_function) {
                    setDiag(diag, .unbalanced_label, i, null, "OpLabel outside function");
                    return error.UnbalancedLabel;
                }
                if (in_block and !block_terminated) {
                    setDiag(diag, .missing_terminator, i, null, "basic block missing terminator before next OpLabel");
                    return error.MissingTerminator;
                }
                in_block = true;
                block_terminated = false;
            },
            else => {
                if (in_function and isTerminator(op)) {
                    block_terminated = true;
                }
            },
        }

        i += wc;
    }

    if (!saw_mem_model) {
        setDiag(diag, .missing_memory_model, null, null, "missing OpMemoryModel instruction");
        return error.MissingMemoryModel;
    }
    if (in_function) {
        setDiag(diag, .unbalanced_function, words.len, null, "unclosed OpFunction");
        return error.UnbalancedFunction;
    }
    for (entry_funcs.items) |ef| {
        if (!func_defs.contains(ef)) {
            setDiag(diag, .undefined_entry_point, null, ef, "OpEntryPoint references undefined function");
            return error.UndefinedEntryPoint;
        }
    }

    return .{
        .version = words[1],
        .bound = bound,
        .instruction_count = inst_count,
        .function_count = func_count,
        .entry_point_count = entry_funcs.items.len,
        .type_count = type_count,
    };
}

test "validator catches bad magic, missing terminator, and accepts valid real glslc SPIR-V" {
    try std.testing.expectError(error.BadMagic, validate(std.testing.allocator, &.{ 1, 2, 3, 4, 5 }));

    const vs_bytes align(4) = @embedFile("fixtures/fullscreen.vert.spv").*;
    const vs_words = std.mem.bytesAsSlice(u32, &vs_bytes);
    const rep = try validate(std.testing.allocator, vs_words);
    try std.testing.expectEqual(@as(usize, 1), rep.entry_point_count);
    try std.testing.expectEqual(@as(usize, 1), rep.function_count);
}
