//! Native Zig `spirv32-vulkan` basic & fragment-raytracing shaders:
//! - `color_vs` / `color_fs`: vertex pos+color + uniform tint (hello_triangle, msaa_line,
//!   stencil_triangles, srgb_blend, render_to_texture, hdr_surface, hello_windows, etc.)
//! - `mrt_fs`: writes two color attachments (`@location(0)` + `@location(1)`)
//! - `mandelbrot_vs` / `mandelbrot_fs`: uniform-driven Mandelbrot (`uniform_values`)
//! - `ray_frag_fs`: fragment-shader raytracing (`ray_cube_fragment`, `ray_shadows`)
//! - `boids_vs` / `boids_fs`: instanced boid triangle rendering (`boids`)
const std = @import("std");
const stage_opts = @import("shader_stage");
const shared = @import("shared.zig");

const Vec2 = @Vector(2, f32);
const Vec3 = @Vector(3, f32);
const Vec4 = @Vector(4, f32);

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

const BoxHit = struct { hit: bool, t: f32, normal: Vec3 };

fn hitBox(ro: Vec3, rd: Vec3, bmin: Vec3, bmax: Vec3) BoxHit {
    const ix: f32 = if (@abs(rd[0]) > 1e-6) 1.0 / rd[0] else 1e6;
    const iy: f32 = if (@abs(rd[1]) > 1e-6) 1.0 / rd[1] else 1e6;
    const iz: f32 = if (@abs(rd[2]) > 1e-6) 1.0 / rd[2] else 1e6;

    const tx0 = (bmin[0] - ro[0]) * ix;
    const tx1 = (bmax[0] - ro[0]) * ix;
    const txmin = if (tx0 < tx1) tx0 else tx1;
    const txmax = if (tx0 > tx1) tx0 else tx1;

    const ty0 = (bmin[1] - ro[1]) * iy;
    const ty1 = (bmax[1] - ro[1]) * iy;
    const tymin = if (ty0 < ty1) ty0 else ty1;
    const tymax = if (ty0 > ty1) ty0 else ty1;

    const tz0 = (bmin[2] - ro[2]) * iz;
    const tz1 = (bmax[2] - ro[2]) * iz;
    const tzmin = if (tz0 < tz1) tz0 else tz1;
    const tzmax = if (tz0 > tz1) tz0 else tz1;

    var tmin = if (txmin > tymin) txmin else tymin;
    if (tzmin > tmin) tmin = tzmin;
    var tmax = if (txmax < tymax) txmax else tymax;
    if (tzmax < tmax) tmax = tzmax;

    if (tmax < 0.0 or tmin > tmax or tmin < 0.001) return .{ .hit = false, .t = 1e9, .normal = .{ 0, 0, 0 } };
    var n = Vec3{ 0, 0, 1 };
    if (tmin == txmin) {
        n = .{ if (rd[0] > 0.0) -1.0 else 1.0, 0, 0 };
    } else if (tmin == tymin) {
        n = .{ 0, if (rd[1] > 0.0) -1.0 else 1.0, 0 };
    } else {
        n = .{ 0, 0, if (rd[2] > 0.0) -1.0 else 1.0 };
    }
    return .{ .hit = true, .t = tmin, .normal = n };
}

const color_vs_stage = struct {
    const in_pos = @extern(*addrspace(.input) const Vec4, .{ .name = "inPos", .decoration = .{ .location = 0 } });
    const in_col = @extern(*addrspace(.input) const Vec4, .{ .name = "inCol", .decoration = .{ .location = 1 } });
    const out_col = @extern(*addrspace(.output) Vec4, .{ .name = "outCol", .decoration = .{ .location = 0 } });

    fn main() callconv(.spirv_vertex) void {
        std.spirv.position_out.* = in_pos.*;
        out_col.* = in_col.*;
    }
};

const color_fs_stage = struct {
    const in_col = @extern(*addrspace(.input) const Vec4, .{ .name = "inCol", .decoration = .{ .location = 0 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.ColorUniforms, .{
        .name = "uColor",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        const c = in_col.* * uniforms.tint;
        // Optional sRGB encode when params[0] > 0.5 (for srgb_blend / hdr test pattern)
        if (uniforms.params[0] > 0.5) {
            out_color.* = .{ @sqrt(clamp01(c[0])), @sqrt(clamp01(c[1])), @sqrt(clamp01(c[2])), c[3] };
        } else {
            out_color.* = c;
        }
    }
};

const mrt_fs_stage = struct {
    const in_col = @extern(*addrspace(.input) const Vec4, .{ .name = "inCol", .decoration = .{ .location = 0 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.ColorUniforms, .{
        .name = "uColor",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_albedo = @extern(*addrspace(.output) Vec4, .{ .name = "outAlbedo", .decoration = .{ .location = 0 } });
    const out_secondary = @extern(*addrspace(.output) Vec4, .{ .name = "outSecondary", .decoration = .{ .location = 1 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        const c = in_col.* * uniforms.tint;
        out_albedo.* = c;
        out_secondary.* = .{ 1.0 - c[0], 1.0 - c[1], 1.0 - c[2], 1.0 };
    }
};

const fullscreen_vs_stage = struct {
    const in_pos = @extern(*addrspace(.input) const Vec2, .{ .name = "inPos", .decoration = .{ .location = 0 } });
    const out_uv = @extern(*addrspace(.output) Vec2, .{ .name = "outUv", .decoration = .{ .location = 0 } });

    fn main() callconv(.spirv_vertex) void {
        const p = in_pos.*;
        std.spirv.position_out.* = .{ p[0], p[1], 0.0, 1.0 };
        out_uv.* = .{ p[0] * 0.5 + 0.5, p[1] * 0.5 + 0.5 };
    }
};

const mandelbrot_fs_stage = struct {
    const in_uv = @extern(*addrspace(.input) const Vec2, .{ .name = "inUv", .decoration = .{ .location = 0 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.MandelbrotUniforms, .{
        .name = "uMandel",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        const uv = in_uv.*;
        const cx = uniforms.view[2] + (uv[0] * 2.0 - 1.0) / uniforms.ctrl[0];
        const cy = uniforms.view[3] + (uv[1] * 2.0 - 1.0) / uniforms.ctrl[0];
        var zx: f32 = 0.0;
        var zy: f32 = 0.0;
        const max_it: u32 = @intFromFloat(uniforms.ctrl[1]);
        var it: u32 = 0;
        while (it < max_it) : (it += 1) {
            const x2 = zx * zx;
            const y2 = zy * zy;
            if (x2 + y2 > 4.0) break;
            zy = 2.0 * zx * zy + cy;
            zx = x2 - y2 + cx;
        }
        const g: f32 = if (it == max_it) 0.0 else @as(f32, @floatFromInt(it)) / uniforms.ctrl[1];
        out_color.* = .{ g, g, g, 1.0 };
    }
};

const ray_frag_fs_stage = struct {
    const in_uv = @extern(*addrspace(.input) const Vec2, .{ .name = "inUv", .decoration = .{ .location = 0 } });
    const uniforms = @extern(*addrspace(.uniform) const shared.RayUniforms, .{
        .name = "uRay",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        const uv = in_uv.*;
        const u = uv[0] * 2.0 - 1.0;
        const v = 1.0 - uv[1] * 2.0;
        const mode: u32 = @intFromFloat(uniforms.screen[2]);
        const ro = Vec3{ uniforms.camera[0], uniforms.camera[1], uniforms.camera[2] };
        const rd = norm3(Vec3{ u * uniforms.camera[3], v * uniforms.camera[3], -1.0 });
        const ldir = norm3(Vec3{ uniforms.light[0], uniforms.light[1], uniforms.light[2] });

        if (mode == 0) {
            // ray_cube_fragment: rotated ray vs cube
            const ang = uniforms.screen[3];
            const ca = @cos(ang);
            const sa = @sin(ang);
            const rro = Vec3{ ro[0] * ca + ro[2] * sa, ro[1], -ro[0] * sa + ro[2] * ca };
            const rrd = Vec3{ rd[0] * ca + rd[2] * sa, rd[1], -rd[0] * sa + rd[2] * ca };
            const h = hitBox(rro, rrd, .{ -0.75, -0.75, -0.75 }, .{ 0.75, 0.75, 0.75 });
            if (h.hit) {
                const ndl = clamp01(dot3(h.normal, ldir) * 0.75 + 0.25);
                out_color.* = .{ 0.9 * ndl, 0.6 * ndl, 0.25 * ndl, 1.0 };
            } else {
                out_color.* = .{ 0.08, 0.1, 0.2, 1.0 };
            }
        } else {
            // ray_shadows: ground receiver + occluder cube with shadow ray test
            const box = hitBox(ro, rd, .{ -0.45, -0.2, -0.45 }, .{ 0.45, 0.7, 0.45 });
            var best_t: f32 = 1e9;
            var best_n = Vec3{ 0, 1, 0 };
            var col = Vec3{ 0.12, 0.16, 0.26 };
            var did_hit = false;

            if (box.hit) {
                best_t = box.t;
                best_n = box.normal;
                col = .{ 0.85, 0.3, 0.25 };
                did_hit = true;
            }
            if (rd[1] < -1e-4) {
                const tp = (-0.2 - ro[1]) / rd[1];
                if (tp > 0.001 and tp < best_t) {
                    best_t = tp;
                    best_n = .{ 0, 1, 0 };
                    col = .{ 0.75, 0.78, 0.72 };
                    did_hit = true;
                }
            }
            if (did_hit) {
                const hp = ro + rd * @as(Vec3, @splat(best_t)) + best_n * @as(Vec3, @splat(0.01));
                const sh = hitBox(hp, ldir, .{ -0.45, -0.2, -0.45 }, .{ 0.45, 0.7, 0.45 });
                const shade: f32 = if (sh.hit) 0.15 else clamp01(dot3(best_n, ldir)) * 0.85 + 0.15;
                out_color.* = .{ col[0] * shade, col[1] * shade, col[2] * shade, 1.0 };
            } else {
                out_color.* = .{ col[0], col[1], col[2], 1.0 };
            }
        }
    }
};

const boids_vs_stage = struct {
    // Per-vertex triangle local position (buffer 0)
    const in_tri = @extern(*addrspace(.input) const Vec2, .{ .name = "inTri", .decoration = .{ .location = 0 } });
    // Per-instance boid state `[x, y, vx, vy]` (buffer 1)
    const in_boid = @extern(*addrspace(.input) const Vec4, .{ .name = "inBoid", .decoration = .{ .location = 1 } });
    const out_col = @extern(*addrspace(.output) Vec4, .{ .name = "outCol", .decoration = .{ .location = 0 } });

    fn main() callconv(.spirv_vertex) void {
        const tri = in_tri.*;
        const b = in_boid.*;
        const speed = @sqrt(b[2] * b[2] + b[3] * b[3] + 1e-6);
        const dir_x = b[2] / speed;
        const dir_y = b[3] / speed;
        // Rotate local boid triangle along velocity direction
        const rx = tri[0] * (-dir_y) + tri[1] * dir_x;
        const ry = tri[0] * dir_x + tri[1] * dir_y;
        std.spirv.position_out.* = .{ b[0] + rx, b[1] + ry, 0.0, 1.0 };
        out_col.* = .{ 0.4 + 0.5 * clamp01(dir_x + 0.5), 0.75, 0.4 + 0.5 * clamp01(dir_y + 0.5), 1.0 };
    }
};

const boids_fs_stage = struct {
    const in_col = @extern(*addrspace(.input) const Vec4, .{ .name = "inCol", .decoration = .{ .location = 0 } });
    const out_color = @extern(*addrspace(.output) Vec4, .{ .name = "outColor", .decoration = .{ .location = 0 } });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        out_color.* = in_col.*;
    }
};

comptime {
    if (std.mem.eql(u8, stage_opts.stage, "color_vs")) {
        @export(&color_vs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "color_fs")) {
        @export(&color_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "mrt_fs")) {
        @export(&mrt_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "fullscreen_vs")) {
        @export(&fullscreen_vs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "mandelbrot_fs")) {
        @export(&mandelbrot_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "ray_frag_fs")) {
        @export(&ray_frag_fs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "boids_vs")) {
        @export(&boids_vs_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "boids_fs")) {
        @export(&boids_fs_stage.main, .{ .name = "main" });
    } else {
        @compileError("unknown render_basic stage: " ++ stage_opts.stage);
    }
}
