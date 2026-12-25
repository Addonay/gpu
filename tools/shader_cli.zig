//! Offline pure-Zig shader CLI for conversion, validation, reflection, and disassembly.
//!
//! Usage:
//!   gpu-shader validate <input.{wgsl,spv,comp,vert,frag}>
//!   gpu-shader reflect  <input.{wgsl,spv,comp,vert,frag}>
//!   gpu-shader disasm   <input.spv>
//!   gpu-shader convert  <input.{wgsl,spv,comp,vert,frag}> <output.{spv,wgsl,hlsl,metal,glsl,gles,dot}>
const std = @import("std");
const gpu = @import("gpu");
const sh = gpu.shader;

fn detectSourceLang(path: []const u8) !sh.cache.SourceLang {
    if (std.mem.endsWith(u8, path, ".wgsl")) return .wgsl;
    if (std.mem.endsWith(u8, path, ".spv")) return .spirv;
    if (std.mem.endsWith(u8, path, ".comp") or std.mem.endsWith(u8, path, ".vert") or std.mem.endsWith(u8, path, ".frag") or std.mem.endsWith(u8, path, ".glsl")) return .glsl;
    return error.UnsupportedInputExtension;
}

fn detectStage(path: []const u8) sh.ir.ShaderStage {
    if (std.mem.endsWith(u8, path, ".vert")) return .vertex;
    if (std.mem.endsWith(u8, path, ".frag")) return .fragment;
    return .compute;
}

fn parseInput(alloc: std.mem.Allocator, path: []const u8, data: []const u8) !sh.ir.Module {
    const lang = try detectSourceLang(path);
    return switch (lang) {
        .wgsl => blk: {
            var d: sh.front.wgsl.Diagnostic = .{};
            break :blk sh.front.wgsl.parse(alloc, data, &d) catch |err| {
                std.debug.print("WGSL parse error ({d}:{d}): {s}\n", .{ d.line, d.column, d.detail });
                return err;
            };
        },
        .spirv => blk: {
            var d: sh.front.spv.Diagnostic = .{};
            break :blk sh.front.spv.parseBytes(alloc, data, &d) catch |err| {
                std.debug.print("SPIR-V parse error: {s}\n", .{d.detail});
                return err;
            };
        },
        .glsl => blk: {
            var d: sh.front.glsl.Diagnostic = .{};
            break :blk sh.front.glsl.parse(alloc, data, detectStage(path), &d) catch |err| {
                std.debug.print("GLSL parse error ({d}:{d}): {s}\n", .{ d.line, d.column, d.detail });
                return err;
            };
        },
    };
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    var args_it = try init.minimal.args.iterateAllocator(alloc);
    defer args_it.deinit();
    _ = args_it.next(); // program name

    const cmd = args_it.next() orelse {
        std.debug.print("usage: gpu-shader <validate|reflect|disasm|convert> <input> [output]\n", .{});
        return;
    };
    const in_path = args_it.next() orelse return error.MissingInputPath;
    const input = try std.Io.Dir.cwd().readFileAlloc(io, in_path, alloc, .limited(4 * 1024 * 1024));
    defer alloc.free(input);

    if (std.mem.eql(u8, cmd, "disasm")) {
        if (input.len % 4 != 0) return error.UnalignedSpirv;
        const words = try alloc.alloc(u32, input.len / 4);
        defer alloc.free(words);
        for (0..words.len) |i| words[i] = std.mem.readInt(u32, input[i * 4 ..][0..4], .little);
        const buf = try alloc.alloc(u8, 256 * 1024);
        defer alloc.free(buf);
        const text = gpu.spirv.disasm.disassemble(words, buf);
        std.debug.print("{s}", .{text});
        return;
    }

    var mod = try parseInput(alloc, in_path, input);
    defer mod.deinit();

    const v: sh.valid.Validator = .{ .capabilities = .all };
    var vdiag: sh.valid.Diagnostic = .{};
    var info = v.validate(alloc, &mod, &vdiag) catch |err| {
        std.debug.print("validation failed ({s}): {s}\n", .{ @tagName(vdiag.kind), vdiag.detail });
        return err;
    };
    defer info.deinit();

    if (std.mem.eql(u8, cmd, "validate")) {
        std.debug.print("VALID: {s} ({d} entry points, {d} globals, {d} types)\n", .{
            in_path,
            mod.entry_points.items.len,
            mod.global_variables.len(),
            mod.types.len(),
        });
        return;
    }

    if (std.mem.eql(u8, cmd, "reflect")) {
        var refl = try sh.pass.reflectModule(alloc, &mod, &info);
        defer refl.deinit();
        for (refl.entry_points) |ep| {
            std.debug.print("entry {s} stage={s} workgroup=({d},{d},{d}) inputs={d} outputs={d} resources={d}\n", .{
                ep.name,
                @tagName(ep.stage),
                ep.workgroup_size[0],
                ep.workgroup_size[1],
                ep.workgroup_size[2],
                ep.inputs.len,
                ep.outputs.len,
                ep.used_resources.len,
            });
        }
        for (refl.resources) |r| {
            std.debug.print("  @group({d}) @binding({d}) name={s} space={s} min_size={d}\n", .{
                r.group,
                r.binding,
                r.name orelse "_",
                @tagName(r.space),
                r.min_binding_size,
            });
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "convert")) {
        const out_path = args_it.next() orelse return error.MissingOutputPath;
        const out_bytes: []u8 = if (std.mem.endsWith(u8, out_path, ".spv")) blk: {
            const aligned = try sh.back.spv.writeBytes(alloc, &mod, .{});
            defer alloc.free(aligned);
            break :blk try alloc.dupe(u8, aligned);
        } else if (std.mem.endsWith(u8, out_path, ".wgsl"))
            try sh.back.wgsl.write(alloc, &mod, .{})
        else if (std.mem.endsWith(u8, out_path, ".hlsl"))
            try sh.back.hlsl.write(alloc, &mod, .{})
        else if (std.mem.endsWith(u8, out_path, ".metal") or std.mem.endsWith(u8, out_path, ".msl"))
            try sh.back.msl.write(alloc, &mod, .{})
        else if (std.mem.endsWith(u8, out_path, ".gles"))
            try sh.back.glsl.write(alloc, &mod, .{ .version = .{ .embedded = 310 } })
        else if (std.mem.endsWith(u8, out_path, ".glsl") or std.mem.endsWith(u8, out_path, ".comp"))
            try sh.back.glsl.write(alloc, &mod, .{ .version = .{ .desktop = 450 }, .vulkan_semantics = true })
        else if (std.mem.endsWith(u8, out_path, ".dot"))
            try sh.back.dot.write(alloc, &mod)
        else
            return error.UnsupportedOutputExtension;
        defer alloc.free(out_bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = out_bytes });
        std.debug.print("CONVERTED {s} -> {s} ({d} bytes)\n", .{ in_path, out_path, out_bytes.len });
        return;
    }

    return error.UnknownSubcommand;
}
