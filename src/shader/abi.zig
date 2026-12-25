//! Portable CPU/GPU ABI types for shared `extern struct` uniform and storage
//! blocks compiled for both host CPU targets and Zig's native `spirv32-vulkan`
//! shader target.
//!
//! Why this exists:
//! - On CPU targets, Zig 0.17.1 forbids `@Vector(N, T)` inside `extern struct`
//!   because SIMD register alignment is target-dependent.
//! - On `spirv32`/`spirv64`, `extern struct` permits `@Vector(N, T)` and lowers
//!   it to std140-compliant `OpTypeVector` (whereas `[4]f32` lowers to an
//!   `OpTypeArray` with `ArrayStride 4`, violating std140's 16-byte array
//!   stride rule and emitting scalar unpack sequences).
//!
//! Import this module in shared CPU/GPU header files (via `gpu.shader_abi` on
//! host or `@import("gpu_abi")` in shader modules) and always annotate 16-byte
//! vector fields with `align(16)` in `extern struct` blocks, then verify exact
//! size/offsets against reflected SPIR-V with `gpu.spirv.checkModuleUniformAbi`
//! or `ComputeInterface.checkHostUniformAbi`.
const std = @import("std");
const builtin = @import("builtin");

pub const is_spirv = builtin.cpu.arch == .spirv32 or builtin.cpu.arch == .spirv64;

pub const Vec2 = if (is_spirv) @Vector(2, f32) else [2]f32;
pub const Vec3 = if (is_spirv) @Vector(3, f32) else [3]f32;
pub const Vec4 = if (is_spirv) @Vector(4, f32) else [4]f32;
pub const IVec2 = if (is_spirv) @Vector(2, i32) else [2]i32;
pub const IVec4 = if (is_spirv) @Vector(4, i32) else [4]i32;
pub const UVec2 = if (is_spirv) @Vector(2, u32) else [2]u32;
pub const UVec4 = if (is_spirv) @Vector(4, u32) else [4]u32;
pub const Mat4 = [4]Vec4;

comptime {
    if (@sizeOf(Vec2) != 8) @compileError("Vec2 must be 8 bytes");
    if (@sizeOf(Vec4) != 16) @compileError("Vec4 must be 16 bytes");
    if (@sizeOf(IVec4) != 16) @compileError("IVec4 must be 16 bytes");
    if (@sizeOf(UVec4) != 16) @compileError("UVec4 must be 16 bytes");
    if (@sizeOf(Mat4) != 64) @compileError("Mat4 must be 64 bytes");
}

test "shader_abi host vector sizes match std140 expectations" {
    const Block = extern struct {
        rect: Vec4 align(16),
        color: Vec4 align(16),
        flags: UVec4 align(16),
    };
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(Block));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Block, "rect"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Block, "color"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(Block, "flags"));
}
