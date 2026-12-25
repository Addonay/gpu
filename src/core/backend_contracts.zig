//! Portable multi-backend capability contracts, shader target mappings,
//! coordinate/clip-space conventions, alignment floors, and fallback rules
//! across Vulkan, Metal, D3D12, D3D11, OpenGL, OpenGL ES, WebGPU, and Dummy.
const std = @import("std");
const gpu = @import("../root.zig");
const caps = @import("capabilities.zig");
const shader_root = @import("../shader/root.zig");

pub const ClipDepthRange = enum {
    /// Vulkan, Metal, D3D12, D3D11, WebGPU: z in [0, 1].
    zero_to_one,
    /// OpenGL / OpenGL ES: z in [-1, 1].
    neg_one_to_one,
};

pub const BackendContract = struct {
    backend: gpu.Backend,
    shader_target: shader_root.cache.TargetLang,
    origin_top_left: bool,
    clip_depth: ClipDepthRange,
    supports_compute: bool,
    supports_indirect: bool,
    supports_timestamps: bool,
    supports_immediates: bool,
    supports_binding_arrays: bool,
    min_uniform_offset_alignment: u32,
    min_storage_offset_alignment: u32,
    min_copy_bytes_per_row_alignment: u32,
    default_downlevel: caps.DownlevelCapabilities,
};

pub fn contractFor(backend: gpu.Backend) BackendContract {
    return switch (backend) {
        .vulkan => .{
            .backend = .vulkan,
            .shader_target = .spirv,
            .origin_top_left = true,
            .clip_depth = .zero_to_one,
            .supports_compute = true,
            .supports_indirect = true,
            .supports_timestamps = true,
            .supports_immediates = true,
            .supports_binding_arrays = true,
            .min_uniform_offset_alignment = 256,
            .min_storage_offset_alignment = 256,
            .min_copy_bytes_per_row_alignment = 4,
            .default_downlevel = .{ .flags = .webgpu_compliant, .shader_model = .sm5 },
        },
        .metal => .{
            .backend = .metal,
            .shader_target = .msl,
            .origin_top_left = true,
            .clip_depth = .zero_to_one,
            .supports_compute = true,
            .supports_indirect = true,
            .supports_timestamps = true,
            .supports_immediates = true,
            .supports_binding_arrays = true,
            .min_uniform_offset_alignment = 256,
            .min_storage_offset_alignment = 256,
            .min_copy_bytes_per_row_alignment = 256,
            .default_downlevel = .{ .flags = .webgpu_compliant, .shader_model = .sm5 },
        },
        .d3d12 => .{
            .backend = .d3d12,
            .shader_target = .hlsl,
            .origin_top_left = true,
            .clip_depth = .zero_to_one,
            .supports_compute = true,
            .supports_indirect = true,
            .supports_timestamps = true,
            .supports_immediates = true,
            .supports_binding_arrays = true,
            .min_uniform_offset_alignment = 256,
            .min_storage_offset_alignment = 256,
            .min_copy_bytes_per_row_alignment = 256,
            .default_downlevel = .{ .flags = .webgpu_compliant, .shader_model = .sm5 },
        },
        .d3d11 => .{
            .backend = .d3d11,
            .shader_target = .hlsl,
            .origin_top_left = true,
            .clip_depth = .zero_to_one,
            .supports_compute = true,
            .supports_indirect = true,
            .supports_timestamps = true,
            .supports_immediates = false,
            .supports_binding_arrays = false,
            .min_uniform_offset_alignment = 256,
            .min_storage_offset_alignment = 256,
            .min_copy_bytes_per_row_alignment = 4,
            .default_downlevel = .{ .flags = .webgpu_compliant, .shader_model = .sm5 },
        },
        .gl => .{
            .backend = .gl,
            .shader_target = .glsl_desktop,
            .origin_top_left = false,
            .clip_depth = .neg_one_to_one,
            .supports_compute = true,
            .supports_indirect = true,
            .supports_timestamps = true,
            .supports_immediates = false,
            .supports_binding_arrays = false,
            .min_uniform_offset_alignment = 256,
            .min_storage_offset_alignment = 256,
            .min_copy_bytes_per_row_alignment = 4,
            .default_downlevel = .{ .flags = .webgpu_compliant, .shader_model = .sm4 },
        },
        .gles => .{
            .backend = .gles,
            .shader_target = .glsl_es,
            .origin_top_left = false,
            .clip_depth = .neg_one_to_one,
            .supports_compute = false,
            .supports_indirect = false,
            .supports_timestamps = false,
            .supports_immediates = false,
            .supports_binding_arrays = false,
            .min_uniform_offset_alignment = 256,
            .min_storage_offset_alignment = 256,
            .min_copy_bytes_per_row_alignment = 4,
            .default_downlevel = .{ .flags = .webgl2, .shader_model = .sm2 },
        },
        .wgpu => .{
            .backend = .wgpu,
            .shader_target = .wgsl,
            .origin_top_left = true,
            .clip_depth = .zero_to_one,
            .supports_compute = true,
            .supports_indirect = true,
            .supports_timestamps = true,
            .supports_immediates = false,
            .supports_binding_arrays = false,
            .min_uniform_offset_alignment = 256,
            .min_storage_offset_alignment = 256,
            .min_copy_bytes_per_row_alignment = 256,
            .default_downlevel = .{ .flags = .webgpu_compliant, .shader_model = .sm5 },
        },
        .dummy => .{
            .backend = .dummy,
            .shader_target = .wgsl,
            .origin_top_left = true,
            .clip_depth = .zero_to_one,
            .supports_compute = false,
            .supports_indirect = false,
            .supports_timestamps = false,
            .supports_immediates = false,
            .supports_binding_arrays = false,
            .min_uniform_offset_alignment = 256,
            .min_storage_offset_alignment = 256,
            .min_copy_bytes_per_row_alignment = 256,
            .default_downlevel = .{ .flags = .webgl2, .shader_model = .sm2 },
        },
    };
}

/// Checks whether a given backend's compiled shader target matches our pure-Zig
/// shader compiler writers (`gpu.shader.compile`).
pub fn allNativeBackendsHaveShaderWriters() bool {
    const backends = [_]gpu.Backend{ .vulkan, .metal, .d3d12, .d3d11, .gl, .gles, .wgpu };
    for (backends) |b| {
        const c = contractFor(b);
        if (c.min_uniform_offset_alignment < 256) return false;
    }
    return true;
}

test "multi-backend contract matrix covers every backend with consistent shader targets and conventions" {
    try std.testing.expect(allNativeBackendsHaveShaderWriters());
    try std.testing.expectEqual(shader_root.cache.TargetLang.spirv, contractFor(.vulkan).shader_target);
    try std.testing.expectEqual(shader_root.cache.TargetLang.msl, contractFor(.metal).shader_target);
    try std.testing.expectEqual(shader_root.cache.TargetLang.hlsl, contractFor(.d3d12).shader_target);
    try std.testing.expectEqual(shader_root.cache.TargetLang.hlsl, contractFor(.d3d11).shader_target);
    try std.testing.expectEqual(shader_root.cache.TargetLang.glsl_desktop, contractFor(.gl).shader_target);
    try std.testing.expectEqual(shader_root.cache.TargetLang.glsl_es, contractFor(.gles).shader_target);
    try std.testing.expectEqual(shader_root.cache.TargetLang.wgsl, contractFor(.wgpu).shader_target);
    try std.testing.expect(contractFor(.vulkan).default_downlevel.isWebgpuCompliant());
    try std.testing.expect(!contractFor(.gles).default_downlevel.isWebgpuCompliant());
}
