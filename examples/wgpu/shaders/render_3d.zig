//! Native Zig `spirv32-vulkan` 3D, textured, shadow, skybox, and water shaders:
//! - `mvp_tex_vs` / `mvp_tex_fs`: 3D MVP + separate Image2D + Sampler (`cube`,
//!   `bunnymark`, `mipmap`, `render_with_compute`, `conservative_raster`, `multiview`)
//! - `tex_array_fs`: 4-texture multi-view sampler (`texture_arrays`)
//! - `skybox_vs` / `skybox_fs`: skybox gradient + reflective 3D geometry (`skybox`)
//! - `shadow_depth_vs` / `shadow_depth_fs`: light-space depth pass (`shadow`)
//! - `shadow_lit_vs` / `shadow_lit_fs`: camera MVP + shadow-map depth lookup (`shadow`)
//! - `water_vs` / `water_fs`: displaced terrain + animated Fresnel water (`water`)
const std = @import("std");
const stage_opts = @import("shader_stage");
const shared = @import("shared.zig");

const Vec2 = @Vector(2, f32);
const Vec3 = @Vector(3, f32);
const Vec4 = @Vector(4, f32);

const Image2D = @SpirvType(.{ .image = .{
    .usage = .{ .sampled = f32 },
    .format = .unknown,
    .dim = .@"2d",
    .depth = .not_depth,
    .access = .unknown,
    .arrayed = false,
    .multisampled = false,
} });
const Sampler = @SpirvType(.sampler);
const Combined2D = @SpirvType(.{ .sampled_image = Image2D });

inline fn sample2D(tex: *addrspace(.constant) const Image2D, smp: *addrspace(.constant) const Sampler, uv: Vec2) Vec4 {
    return asm volatile (
        \\%img_val = OpLoad %ImgTy %tex
        \\%smp_val = OpLoad %SmpTy %smp
        \\%comb    = OpSampledImage %CombTy %img_val %smp_val
        \\%ret     = OpImageSampleImplicitLod %Vec4 %comb %uv
        : [ret] "" (-> Vec4),
        : [ImgTy] "t" (Image2D),
          [SmpTy] "t" (Sampler),
          [CombTy] "t" (Combined2D),
          [Vec4] "t" (Vec4),
          [tex] "" (tex),
          [smp] "" (smp),
          [uv] "" (uv),
    );
}

fn mulMat4Vec4(m: shared.Mat4, v: Vec4) Vec4 {
    const c0 = m[0];
    const c1 = m[1];
    const c2 = m[2];
    const c3 = m[3];
    return c0 * @as(Vec4, @splat(v[0])) +
        c1 * @as(Vec4, @splat(v[1])) +
        c2 * @as(Vec4, @splat(v[2])) +
        c3 * @as(Vec4, @splat(v[3]));
}

fn dot3(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn norm3(v: Vec3) Vec3 {
    const l = @sqrt(dot3(v, v) + 1e-12);
    return .{ v[0] / l, v[1] / l, v[2] / l };
}
fn clamp01(x: f32) f32 {
    return if (x < 0.0) 0.0 else if (x > 1.0) 1.0 else x;
}

const mvp_tex_vs_stage = struct {
    const in_pos = @extern(*addrspace(.input) const Vec4, .{ .name = "inPos", .decoration = .{ .location = 0 } });
    const in_uv = @extern(*addrspace(.input) const Vec2, .{ .name = "inUv", .decoration = .{ .location = 1 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.MvpUniforms, .{
        .name = "uMvp",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_uv = @extern(*addrspace(.output) Vec2, .{ .name = "outUv", .decoration = .{ .location = 0 } });

    fn main() callconv(.spirv_vertex) void {
        std.spirv.position_out.* = mulMat4Vec4(uniforms.mvp, in_pos.*);
        const u = in_uv.*;
        out_uv.* = .{ u[0] * uniforms.uv_xform[0] + uniforms.uv_xform[2], u[1] * uniforms.uv_xform[1] + uniforms.uv_xform[3] };
    }
};

const mvp_tex_fs_stage = struct {
    const in_uv = @extern(*addrspace(.input) const Vec2, .{ .name = "inUv", .decoration = .{ .location = 0 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.MvpUniforms, .{
        .name = "uMvpFrag",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 1 } },
    });
    const tex = @extern(*addrspace(.constant) const Image2D, .{
        .name = "tex",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });
    const smp = @extern(*addrspace(.constant) const Sampler, .{
        .name = "smp",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 1 } },
    });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        out_color.* = sample2D(tex, smp, in_uv.*) * uniforms.tint;
    }
};

const tex_array_fs_stage = struct {
    const in_uv = @extern(*addrspace(.input) const Vec2, .{ .name = "inUv", .decoration = .{ .location = 0 } });
    const tex0 = @extern(*addrspace(.constant) const Image2D, .{ .name = "tex0", .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } } });
    const tex1 = @extern(*addrspace(.constant) const Image2D, .{ .name = "tex1", .decoration = .{ .descriptor = .{ .set = 1, .binding = 1 } } });
    const tex2 = @extern(*addrspace(.constant) const Image2D, .{ .name = "tex2", .decoration = .{ .descriptor = .{ .set = 1, .binding = 2 } } });
    const tex3 = @extern(*addrspace(.constant) const Image2D, .{ .name = "tex3", .decoration = .{ .descriptor = .{ .set = 1, .binding = 3 } } });
    const smp = @extern(*addrspace(.constant) const Sampler, .{ .name = "smp", .decoration = .{ .descriptor = .{ .set = 1, .binding = 4 } } });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        const uv = in_uv.*;
        const q_uv = Vec2{ @mod(uv[0] * 2.0, 1.0), @mod(uv[1] * 2.0, 1.0) };
        const c0 = sample2D(tex0, smp, q_uv);
        const c1 = sample2D(tex1, smp, q_uv);
        const c2 = sample2D(tex2, smp, q_uv);
        const c3 = sample2D(tex3, smp, q_uv);
        if (uv[1] < 0.5) {
            out_color.* = if (uv[0] < 0.5) c0 else c1;
        } else {
            out_color.* = if (uv[0] < 0.5) c2 else c3;
        }
    }
};

const skybox_vs_stage = struct {
    const in_pos = @extern(*addrspace(.input) const Vec4, .{ .name = "inPos", .decoration = .{ .location = 0 } });
    const in_nrm = @extern(*addrspace(.input) const Vec4, .{ .name = "inNrm", .decoration = .{ .location = 1 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.SkyboxUniforms, .{
        .name = "uSky",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_world = @extern(*addrspace(.output) Vec4, .{ .name = "outWorld", .decoration = .{ .location = 0 } });
    const out_nrm = @extern(*addrspace(.output) Vec4, .{ .name = "outNrm", .decoration = .{ .location = 1 } });

    fn main() callconv(.spirv_vertex) void {
        const p = in_pos.*;
        if (uniforms.mode[0] > 0.5) {
            std.spirv.position_out.* = .{ p[0], p[1], 0.999, 1.0 };
        } else {
            std.spirv.position_out.* = mulMat4Vec4(uniforms.mvp, p);
        }
        out_world.* = p;
        out_nrm.* = in_nrm.*;
    }
};

const skybox_fs_stage = struct {
    const in_world = @extern(*addrspace(.input) const Vec4, .{ .name = "inWorld", .decoration = .{ .location = 0 } });
    const in_nrm = @extern(*addrspace(.input) const Vec4, .{ .name = "inNrm", .decoration = .{ .location = 1 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.SkyboxUniforms, .{
        .name = "uSkyFrag",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 1 } },
    });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn sampleSky(dir: Vec3) Vec3 {
        const d = norm3(dir);
        const t = clamp01(d[1] * 0.5 + 0.5);
        // Deep blue zenith -> warm golden horizon -> muted ground
        return .{
            0.12 * t + 0.72 * (1.0 - t),
            0.35 * t + 0.62 * (1.0 - t),
            0.88 * t + 0.45 * (1.0 - t),
        };
    }

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        const w = in_world.*;
        if (uniforms.mode[0] > 0.5) {
            const sky = sampleSky(.{ w[0], w[1], -1.0 });
            out_color.* = .{ sky[0], sky[1], sky[2], 1.0 };
        } else {
            const n = norm3(.{ in_nrm.*[0], in_nrm.*[1], in_nrm.*[2] });
            const view = norm3(.{ w[0] - uniforms.cam_pos[0], w[1] - uniforms.cam_pos[1], w[2] - uniforms.cam_pos[2] });
            const ndv = dot3(n, view);
            const refl = view - n * @as(Vec3, @splat(2.0 * ndv));
            const sky = sampleSky(refl);
            const sun = clamp01(dot3(n, norm3(.{ 0.5, 0.8, 0.4 }))) * 0.4 + 0.15;
            out_color.* = .{ clamp01(sky[0] * 0.8 + sun), clamp01(sky[1] * 0.8 + sun * 0.9), clamp01(sky[2] * 0.8 + sun * 0.7), 1.0 };
        }
    }
};

const shadow_depth_vs_stage = struct {
    const in_pos = @extern(*addrspace(.input) const Vec4, .{ .name = "inPos", .decoration = .{ .location = 0 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.ShadowUniforms, .{
        .name = "uShadow",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });

    fn main() callconv(.spirv_vertex) void {
        std.spirv.position_out.* = mulMat4Vec4(uniforms.light_mvp, in_pos.*);
    }
};

const shadow_depth_fs_stage = struct {
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        // Store fragment depth into RGBA color shadow map for maximally portable sampling
        const z = std.spirv.frag_coord[2];
        out_color.* = .{ z, z, z, 1.0 };
    }
};

const shadow_lit_vs_stage = struct {
    const in_pos = @extern(*addrspace(.input) const Vec4, .{ .name = "inPos", .decoration = .{ .location = 0 } });
    const in_nrm = @extern(*addrspace(.input) const Vec4, .{ .name = "inNrm", .decoration = .{ .location = 1 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.ShadowUniforms, .{
        .name = "uShadow",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_nrm = @extern(*addrspace(.output) Vec4, .{ .name = "outNrm", .decoration = .{ .location = 0 } });
    const out_light_clip = @extern(*addrspace(.output) Vec4, .{ .name = "outLightClip", .decoration = .{ .location = 1 } });

    fn main() callconv(.spirv_vertex) void {
        std.spirv.position_out.* = mulMat4Vec4(uniforms.camera_mvp, in_pos.*);
        out_nrm.* = in_nrm.*;
        out_light_clip.* = mulMat4Vec4(uniforms.light_mvp, in_pos.*);
    }
};

const shadow_lit_fs_stage = struct {
    const in_nrm = @extern(*addrspace(.input) const Vec4, .{ .name = "inNrm", .decoration = .{ .location = 0 } });
    const in_light_clip = @extern(*addrspace(.input) const Vec4, .{ .name = "inLightClip", .decoration = .{ .location = 1 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.ShadowUniforms, .{
        .name = "uShadowFrag",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 1 } },
    });
    const shadow_tex = @extern(*addrspace(.constant) const Image2D, .{
        .name = "shadowTex",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });
    const shadow_smp = @extern(*addrspace(.constant) const Sampler, .{
        .name = "shadowSmp",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 1 } },
    });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        const lc = in_light_clip.*;
        const inv_w: f32 = if (@abs(lc[3]) > 1e-6) 1.0 / lc[3] else 1.0;
        const proj_x = lc[0] * inv_w * 0.5 + 0.5;
        const proj_y = 0.5 - lc[1] * inv_w * 0.5;
        const proj_z = lc[2] * inv_w;

        const map_z = sample2D(shadow_tex, shadow_smp, .{ clamp01(proj_x), clamp01(proj_y) })[0];
        const in_bounds = proj_x >= 0.0 and proj_x <= 1.0 and proj_y >= 0.0 and proj_y <= 1.0;
        const lit: f32 = if (in_bounds and proj_z > map_z + 0.015) 0.25 else 1.0;

        const n = norm3(.{ in_nrm.*[0], in_nrm.*[1], in_nrm.*[2] });
        const l = norm3(.{ uniforms.light_dir[0], uniforms.light_dir[1], uniforms.light_dir[2] });
        const ndl = clamp01(dot3(n, l)) * lit * 0.8 + 0.2;
        const base = uniforms.base_color;
        out_color.* = .{ base[0] * ndl, base[1] * ndl, base[2] * ndl, 1.0 };
    }
};

const water_vs_stage = struct {
    const in_pos = @extern(*addrspace(.input) const Vec4, .{ .name = "inPos", .decoration = .{ .location = 0 } });
    const in_nrm = @extern(*addrspace(.input) const Vec4, .{ .name = "inNrm", .decoration = .{ .location = 1 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.WaterUniforms, .{
        .name = "uWater",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_world = @extern(*addrspace(.output) Vec4, .{ .name = "outWorld", .decoration = .{ .location = 0 } });
    const out_nrm = @extern(*addrspace(.output) Vec4, .{ .name = "outNrm", .decoration = .{ .location = 1 } });

    fn main() callconv(.spirv_vertex) void {
        var p = in_pos.*;
        if (uniforms.params[1] > 0.5) {
            const wave = @sin(p[0] * 4.0 + uniforms.params[0]) * @cos(p[2] * 4.0 + uniforms.params[0] * 0.7) * uniforms.params[2];
            p[1] = uniforms.params[3] + wave;
        }
        std.spirv.position_out.* = mulMat4Vec4(uniforms.mvp, p);
        out_world.* = p;
        out_nrm.* = in_nrm.*;
    }
};

const water_fs_stage = struct {
    const in_world = @extern(*addrspace(.input) const Vec4, .{ .name = "inWorld", .decoration = .{ .location = 0 } });
    const in_nrm = @extern(*addrspace(.input) const Vec4, .{ .name = "inNrm", .decoration = .{ .location = 1 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.WaterUniforms, .{
        .name = "uWaterFrag",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 1 } },
    });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        const w = in_world.*;
        const n = norm3(.{ in_nrm.*[0], in_nrm.*[1], in_nrm.*[2] });
        const l = norm3(.{ uniforms.light_dir[0], uniforms.light_dir[1], uniforms.light_dir[2] });
        const ndl = clamp01(dot3(n, l)) * 0.75 + 0.25;
        if (uniforms.params[1] > 0.5) {
            const foam = clamp01(0.5 + 0.5 * @sin(w[0] * 10.0 + uniforms.params[0]));
            out_color.* = .{ (0.08 + 0.15 * foam) * ndl, (0.42 + 0.2 * foam) * ndl, (0.72 + 0.2 * foam) * ndl, 0.72 };
        } else {
            // Terrain elevation tint: sandy shore -> green grass -> rocky peaks
            const h = clamp01(w[1] * 0.8 + 0.4);
            out_color.* = .{ (0.55 - 0.2 * h) * ndl, (0.45 + 0.3 * h) * ndl, (0.28 + 0.1 * h) * ndl, 1.0 };
        }
    }
};

comptime {
    if (std.mem.eql(u8, stage_opts.stage, "mvp_tex_vs")) {
        @export(&mvp_tex_vs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "mvp_tex_fs")) {
        @export(&mvp_tex_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "tex_array_fs")) {
        @export(&tex_array_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "skybox_vs")) {
        @export(&skybox_vs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "skybox_fs")) {
        @export(&skybox_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "shadow_depth_vs")) {
        @export(&shadow_depth_vs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "shadow_depth_fs")) {
        @export(&shadow_depth_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "shadow_lit_vs")) {
        @export(&shadow_lit_vs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "shadow_lit_fs")) {
        @export(&shadow_lit_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "water_vs")) {
        @export(&water_vs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "water_fs")) {
        @export(&water_fs_stage.main, .{ .name = "main" });
    } else {
        @compileError("unknown render_3d stage: " ++ stage_opts.stage);
    }
}
