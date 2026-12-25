//! Shared CPU + GPU ABI types imported directly by both host Zig code and
//! native Zig SPIR-V shaders (`spirv32-vulkan`).
//!
//! Sharing these `extern struct` definitions eliminates manual layout duplication
//! and lets host tests verify exact byte sizes and member offsets against
//! reflected SPIR-V bytecode via `gpu.spirv.checkModuleUniformAbi` and
//! `ComputeInterface.checkHostUniformAbi`.

const builtin = @import("builtin");
const abi = if (builtin.cpu.arch == .spirv32 or builtin.cpu.arch == .spirv64)
    @import("gpu_abi")
else
    @import("gpu").shader_abi;

pub const Vec4 = abi.Vec4;

pub const AffineParams = extern struct {
    mul: u32,
    add: u32,
    _pad0: u32 = 0,
    _pad1: u32 = 0,
};

pub const QuadUniforms = extern struct {
    /// Pixel-space rectangle `[x0, y0, x1, y1]` (half-open `[x0, x1) x [y0, y1)`).
    rect: Vec4 align(16),
    /// RGBA color rendered inside `rect`.
    inside_color: Vec4 align(16),
    /// RGBA color rendered outside `rect`.
    outside_color: Vec4 align(16),
};

comptime {
    if (@sizeOf(AffineParams) != 16) @compileError("AffineParams must be 16 bytes");
    if (@sizeOf(QuadUniforms) != 48) @compileError("QuadUniforms must be 48 bytes");
}
