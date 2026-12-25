//! Portable pure-Zig shader compiler infrastructure:
//! - Typed IR (`ir`) with stable handles, spans, and deterministic arenas
//! - Frontends (`front.wgsl`, `front.spv`, `front.glsl`)
//! - Semantic validation & uniformity/capability analysis (`valid`)
//! - Specialization, constant eval, bounds policies & reflection (`pass`)
//! - Target writers (`back.spv`, `back.wgsl`, `back.hlsl`, `back.msl`, `back.glsl`, `back.dot`)
//! - Deterministic compilation cache (`cache`)
//! - Low-level SPIR-V binary toolkit (`spirv`)
const std = @import("std");

pub const ir = @import("ir.zig");
pub const valid = @import("valid.zig");
pub const pass = @import("pass.zig");
pub const cache = @import("cache.zig");
pub const spirv = @import("spirv/root.zig");

pub const front = struct {
    pub const wgsl = @import("front/wgsl.zig");
    pub const spv = @import("front/spv.zig");
    pub const glsl = @import("front/glsl.zig");
};

pub const back = struct {
    pub const spv = @import("back/spv.zig");
    pub const wgsl = @import("back/wgsl.zig");
    pub const hlsl = @import("back/hlsl.zig");
    pub const msl = @import("back/msl.zig");
    pub const glsl = @import("back/glsl.zig");
    pub const dot = @import("back/dot.zig");
};

pub const CompileDiagnostic = struct {
    phase: enum { none, parse, validate, specialize, emit } = .none,
    line: u32 = 0,
    column: u32 = 0,
    detail: []const u8 = "",
};

/// High-level compile helper: WGSL/SPIR-V/GLSL -> validated IR -> optional
/// override specialization -> target SPIR-V aligned bytes for Vulkan.
pub fn compileToSpirv(
    allocator: std.mem.Allocator,
    source: []const u8,
    lang: cache.SourceLang,
    stage: ir.ShaderStage,
    overrides: []const pass.OverrideValue,
    caps: valid.Capabilities,
    diag: ?*CompileDiagnostic,
) ![]align(4) u8 {
    var mod: ir.Module = switch (lang) {
        .wgsl => blk: {
            var d: front.wgsl.Diagnostic = .{};
            break :blk front.wgsl.parse(allocator, source, &d) catch |err| {
                if (diag) |out| out.* = .{ .phase = .parse, .line = d.line, .column = d.column, .detail = d.detail };
                return err;
            };
        },
        .spirv => blk: {
            var d: front.spv.Diagnostic = .{};
            break :blk front.spv.parseBytes(allocator, source, &d) catch |err| {
                if (diag) |out| out.* = .{ .phase = .parse, .detail = d.detail };
                return err;
            };
        },
        .glsl => blk: {
            var d: front.glsl.Diagnostic = .{};
            break :blk front.glsl.parse(allocator, source, stage, &d) catch |err| {
                if (diag) |out| out.* = .{ .phase = .parse, .line = d.line, .column = d.column, .detail = d.detail };
                return err;
            };
        },
    };
    defer mod.deinit();

    if (overrides.len > 0 or mod.overrides.len() > 0) {
        pass.processOverrides(&mod, overrides) catch |err| {
            if (diag) |out| out.* = .{ .phase = .specialize, .detail = "pipeline override specialization failed" };
            return err;
        };
    }

    const v: valid.Validator = .{ .capabilities = caps };
    var vd: valid.Diagnostic = .{};
    var info = v.validate(allocator, &mod, &vd) catch |err| {
        if (diag) |out| out.* = .{ .phase = .validate, .detail = vd.detail };
        return err;
    };
    defer info.deinit();

    return back.spv.writeBytes(allocator, &mod, .{}) catch |err| {
        if (diag) |out| out.* = .{ .phase = .emit, .detail = "SPIR-V emission failed" };
        return err;
    };
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(front);
    std.testing.refAllDecls(back);
}
