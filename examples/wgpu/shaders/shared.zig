//! Shared CPU/GPU `extern struct` ABI definitions for the recreated `wgpu`
//! examples suite (`examples/wgpu/`).
//!
//! Imported by both host Zig example code (via `@import("gpu").shader_abi`)
//! and native `spirv32-vulkan` shaders (via `@import("gpu_abi")`).
const builtin = @import("builtin");
const abi = if (builtin.cpu.arch == .spirv32 or builtin.cpu.arch == .spirv64)
    @import("gpu_abi")
else
    @import("gpu").shader_abi;

pub const Vec2 = abi.Vec2;
pub const Vec4 = abi.Vec4;
pub const UVec4 = abi.UVec4;
pub const Mat4 = abi.Mat4;

pub const ColorUniforms = extern struct {
    tint: Vec4 align(16),
    params: Vec4 align(16) = .{ 0, 0, 0, 0 },
};

pub const MandelbrotUniforms = extern struct {
    /// `[width, height, center_x, center_y]`
    view: Vec4 align(16),
    /// `[zoom, max_iter, mode, time]`
    ctrl: Vec4 align(16),
};

pub const RayUniforms = extern struct {
    /// `[width, height, mode, time]`
    screen: Vec4 align(16),
    /// `[cam_x, cam_y, cam_z, fov]`
    camera: Vec4 align(16),
    /// `[light_x, light_y, light_z, extra]`
    light: Vec4 align(16),
};

pub const Boid = extern struct {
    /// `[x, y, vx, vy]`
    state: Vec4 align(16),
};

pub const BoidsParams = extern struct {
    /// `[dt, sep_dist, align_dist, coh_dist]`
    rules: Vec4 align(16),
    /// `[sep_scale, align_scale, coh_scale, count]`
    weights: Vec4 align(16),
};

pub const MvpUniforms = extern struct {
    mvp: Mat4 align(16),
    tint: Vec4 align(16),
    /// `[uv_scale_x, uv_scale_y, uv_off_x, uv_off_y]`
    uv_xform: Vec4 align(16),
};

pub const ShadowUniforms = extern struct {
    camera_mvp: Mat4 align(16),
    light_mvp: Mat4 align(16),
    light_dir: Vec4 align(16),
    base_color: Vec4 align(16),
};

pub const SkyboxUniforms = extern struct {
    mvp: Mat4 align(16),
    cam_pos: Vec4 align(16),
    /// `[is_skybox, reflectivity, time, unused]`
    mode: Vec4 align(16),
};

pub const WaterUniforms = extern struct {
    mvp: Mat4 align(16),
    /// `[time, is_water, wave_amp, water_level]`
    params: Vec4 align(16),
    light_dir: Vec4 align(16),
};

pub const BigBufParams = extern struct {
    count: u32,
    scale: u32,
    bias: u32,
    _pad: u32 = 0,
};

pub const MeshletVertex = extern struct {
    pos: Vec4 align(16),
    color: Vec4 align(16),
};

comptime {
    if (@sizeOf(ColorUniforms) != 32) @compileError("ColorUniforms must be 32 B");
    if (@sizeOf(MandelbrotUniforms) != 32) @compileError("MandelbrotUniforms must be 32 B");
    if (@sizeOf(RayUniforms) != 48) @compileError("RayUniforms must be 48 B");
    if (@sizeOf(Boid) != 16) @compileError("Boid must be 16 B");
    if (@sizeOf(BoidsParams) != 32) @compileError("BoidsParams must be 32 B");
    if (@sizeOf(MvpUniforms) != 96) @compileError("MvpUniforms must be 96 B");
    if (@sizeOf(ShadowUniforms) != 160) @compileError("ShadowUniforms must be 160 B");
    if (@sizeOf(SkyboxUniforms) != 96) @compileError("SkyboxUniforms must be 96 B");
    if (@sizeOf(WaterUniforms) != 96) @compileError("WaterUniforms must be 96 B");
    if (@sizeOf(BigBufParams) != 16) @compileError("BigBufParams must be 16 B");
    if (@sizeOf(MeshletVertex) != 32) @compileError("MeshletVertex must be 32 B");
}
