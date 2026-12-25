//! Human-readable pure-Zig SPIR-V disassembler formatting headers and core
//! instruction streams into caller-owned buffers for shader inspection & tests.
const std = @import("std");
const spec = @import("spec.zig");

pub fn disassemble(words: []const u32, buf: []u8) []const u8 {
    var stream = std.Io.Writer.fixed(buf);
    if (words.len < 5 or words[0] != spec.magic_number) {
        stream.writeAll("; invalid SPIR-V header\n") catch {};
        return stream.buffered();
    }
    stream.print("; SPIR-V v{d}.{d}  gen=0x{x}  bound={d}\n", .{
        (words[1] >> 16) & 0xff,
        (words[1] >> 8) & 0xff,
        words[2],
        words[3],
    }) catch return stream.buffered();

    var i: usize = 5;
    while (i < words.len) {
        const hw = words[i];
        const wc = spec.decodeWordCount(hw);
        if (wc == 0 or i + wc > words.len) break;
        const raw_op = spec.decodeOpcode(hw);
        const op: spec.Op = @enumFromInt(raw_op);
        stream.print("  {s}", .{opName(op)}) catch break;
        for (words[i + 1 .. i + wc]) |operand| {
            stream.print(" {d}", .{operand}) catch break;
        }
        stream.writeAll("\n") catch break;
        i += wc;
    }
    return stream.buffered();
}

fn opName(op: spec.Op) []const u8 {
    return switch (op) {
        .capability => "OpCapability",
        .ext_inst_import => "OpExtInstImport",
        .ext_inst => "OpExtInst",
        .memory_model => "OpMemoryModel",
        .entry_point => "OpEntryPoint",
        .execution_mode => "OpExecutionMode",
        .name => "OpName",
        .decorate => "OpDecorate",
        .member_decorate => "OpMemberDecorate",
        .type_void => "OpTypeVoid",
        .type_bool => "OpTypeBool",
        .type_int => "OpTypeInt",
        .type_float => "OpTypeFloat",
        .type_vector => "OpTypeVector",
        .type_matrix => "OpTypeMatrix",
        .type_image => "OpTypeImage",
        .type_sampler => "OpTypeSampler",
        .type_sampled_image => "OpTypeSampledImage",
        .type_struct => "OpTypeStruct",
        .type_pointer => "OpTypePointer",
        .type_function => "OpTypeFunction",
        .constant => "OpConstant",
        .constant_composite => "OpConstantComposite",
        .variable => "OpVariable",
        .function => "OpFunction",
        .function_end => "OpFunctionEnd",
        .label => "OpLabel",
        .load => "OpLoad",
        .store => "OpStore",
        .access_chain => "OpAccessChain",
        .composite_construct => "OpCompositeConstruct",
        .composite_extract => "OpCompositeExtract",
        .vector_shuffle => "OpVectorShuffle",
        .image_sample_implicit_lod => "OpImageSampleImplicitLod",
        .f_add => "OpFAdd",
        .f_sub => "OpFSub",
        .f_mul => "OpFMul",
        .f_div => "OpFDiv",
        .dot => "OpDot",
        .fwidth => "OpFwidth",
        .@"return" => "OpReturn",
        else => "OpOther",
    };
}

test "disassembler prints header and opcodes cleanly" {
    const vs_bytes align(4) = @embedFile("fixtures/fullscreen.vert.spv").*;
    const vs_words = std.mem.bytesAsSlice(u32, &vs_bytes);
    var buf: [2048]u8 = undefined;
    const text = disassemble(vs_words, &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "SPIR-V") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "OpEntryPoint") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "OpFunctionEnd") != null);
}
