//! Native Zig `spirv32-vulkan` storage-image compute shaders:
//! - `mandelbrot_storage` (`storage_texture`: writes Mandelbrot set to rgba8 storage image)
//! - `procedural_compute` (`render_with_compute`: generates plasma/rings to storage image)
//! - `ray_compute` (`ray_traced_triangle`, `ray_aabb_compute`, `ray_cube_compute`,
//!   `ray_cube_normals`, `ray_scene`: real GPU ray intersection compute shaders)
const std = @import("std");
const stage_opts = @import("shader_stage");
const shared = @import("shared.zig");

const Vec3 = @Vector(3, f32);
const Vec4 = @Vector(4, f32);

const StorageImage2D = @SpirvType(.{ .image = .{
    .usage = .{ .storage = f32 },
    .format = .rgba8unorm,
    .dim = .@"2d",
    .depth = .not_depth,
    .access = .write_only,
    .arrayed = false,
    .multisampled = false,
} });

fn dot3(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross3(a: Vec3, b: Vec3) Vec3 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn norm3(v: Vec3) Vec3 {
    const l = @sqrt(dot3(v, v) + 1e-12);
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

fn clamp01(x: f32) f32 {
    return if (x < 0.0) 0.0 else if (x > 1.0) 1.0 else x;
}

const Hit = struct {
    hit: bool,
    t: f32,
    normal: Vec3,
    u: f32,
    v: f32,
};

fn intersectBox(ro: Vec3, rd: Vec3, bmin: Vec3, bmax: Vec3) Hit {
    const inv_x: f32 = if (@abs(rd[0]) > 1e-6) 1.0 / rd[0] else 1e6;
    const inv_y: f32 = if (@abs(rd[1]) > 1e-6) 1.0 / rd[1] else 1e6;
    const inv_z: f32 = if (@abs(rd[2]) > 1e-6) 1.0 / rd[2] else 1e6;

    const tx0 = (bmin[0] - ro[0]) * inv_x;
    const tx1 = (bmax[0] - ro[0]) * inv_x;
    const txmin = if (tx0 < tx1) tx0 else tx1;
    const txmax = if (tx0 > tx1) tx0 else tx1;

    const ty0 = (bmin[1] - ro[1]) * inv_y;
    const ty1 = (bmax[1] - ro[1]) * inv_y;
    const tymin = if (ty0 < ty1) ty0 else ty1;
    const tymax = if (ty0 > ty1) ty0 else ty1;

    const tz0 = (bmin[2] - ro[2]) * inv_z;
    const tz1 = (bmax[2] - ro[2]) * inv_z;
    const tzmin = if (tz0 < tz1) tz0 else tz1;
    const tzmax = if (tz0 > tz1) tz0 else tz1;

    var tmin = if (txmin > tymin) txmin else tymin;
    if (tzmin > tmin) tmin = tzmin;
    var tmax = if (txmax < tymax) txmax else tymax;
    if (tzmax < tmax) tmax = tzmax;

    if (tmax < 0.0 or tmin > tmax or tmin < 0.001) {
        return .{ .hit = false, .t = 1e9, .normal = .{ 0, 0, 0 }, .u = 0, .v = 0 };
    }

    var n: Vec3 = .{ 0.0, 0.0, 1.0 };
    if (tmin == txmin) {
        n = .{ if (rd[0] > 0.0) -1.0 else 1.0, 0.0, 0.0 };
    } else if (tmin == tymin) {
        n = .{ 0.0, if (rd[1] > 0.0) -1.0 else 1.0, 0.0 };
    } else {
        n = .{ 0.0, 0.0, if (rd[2] > 0.0) -1.0 else 1.0 };
    }
    return .{ .hit = true, .t = tmin, .normal = n, .u = 0, .v = 0 };
}

fn intersectTriangle(ro: Vec3, rd: Vec3, v0: Vec3, v1: Vec3, v2: Vec3) Hit {
    const e1 = v1 - v0;
    const e2 = v2 - v0;
    const h = cross3(rd, e2);
    const a = dot3(e1, h);
    if (@abs(a) < 1e-6) return .{ .hit = false, .t = 1e9, .normal = .{ 0, 0, 0 }, .u = 0, .v = 0 };
    const f = 1.0 / a;
    const s = ro - v0;
    const u = f * dot3(s, h);
    if (u < 0.0 or u > 1.0) return .{ .hit = false, .t = 1e9, .normal = .{ 0, 0, 0 }, .u = 0, .v = 0 };
    const q = cross3(s, e1);
    const v = f * dot3(rd, q);
    if (v < 0.0 or (u + v) > 1.0) return .{ .hit = false, .t = 1e9, .normal = .{ 0, 0, 0 }, .u = 0, .v = 0 };
    const t = f * dot3(e2, q);
    if (t < 0.001) return .{ .hit = false, .t = 1e9, .normal = .{ 0, 0, 0 }, .u = 0, .v = 0 };
    return .{ .hit = true, .t = t, .normal = norm3(cross3(e1, e2)), .u = u, .v = v };
}

const mandelbrot_storage_stage = struct {
    const uniforms = @extern(*addrspace(.uniform) const shared.MandelbrotUniforms, .{
        .name = "uniforms",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_img = @extern(*addrspace(.constant) StorageImage2D, .{
        .name = "out_img",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 8, .y = 8, .z = 1 } }) void {
        const gid = std.spirv.global_invocation_id;
        const w: u32 = @intFromFloat(uniforms.view[0]);
        const h: u32 = @intFromFloat(uniforms.view[1]);
        if (gid[0] >= w or gid[1] >= h) return;

        const fx: f32 = @floatFromInt(gid[0]);
        const fy: f32 = @floatFromInt(gid[1]);
        const nx = (fx / uniforms.view[0] - 0.5) * 2.0;
        const ny = (fy / uniforms.view[1] - 0.5) * 2.0;
        const cx = uniforms.view[2] + nx / uniforms.ctrl[0];
        const cy = uniforms.view[3] + ny / uniforms.ctrl[0];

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
        const v: f32 = if (it == max_it) 0.0 else @as(f32, @floatFromInt(it)) / uniforms.ctrl[1];
        std.spirv.imageWrite(out_img, u32, @Vector(2, u32){ gid[0], gid[1] }, Vec4{ v, v * 0.8 + 0.1 * (1.0 - v), 0.2 + 0.8 * v, 1.0 });
    }
};

const procedural_compute_stage = struct {
    const uniforms = @extern(*addrspace(.uniform) const shared.MandelbrotUniforms, .{
        .name = "uniforms",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_img = @extern(*addrspace(.constant) StorageImage2D, .{
        .name = "out_img",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 8, .y = 8, .z = 1 } }) void {
        const gid = std.spirv.global_invocation_id;
        const w: u32 = @intFromFloat(uniforms.view[0]);
        const h: u32 = @intFromFloat(uniforms.view[1]);
        if (gid[0] >= w or gid[1] >= h) return;

        const u = @as(f32, @floatFromInt(gid[0])) / uniforms.view[0];
        const v = @as(f32, @floatFromInt(gid[1])) / uniforms.view[1];
        const dx = u - 0.5;
        const dy = v - 0.5;
        const d = @sqrt(dx * dx + dy * dy);
        const ring = 0.5 + 0.5 * @sin(d * 24.0 - uniforms.ctrl[3]);
        const r = clamp01(u * 0.7 + ring * 0.3);
        const g = clamp01(v * 0.7 + (1.0 - ring) * 0.3);
        const b = clamp01(0.3 + 0.6 * ring);
        std.spirv.imageWrite(out_img, u32, @Vector(2, u32){ gid[0], gid[1] }, Vec4{ r, g, b, 1.0 });
    }
};

const ray_compute_stage = struct {
    const uniforms = @extern(*addrspace(.uniform) const shared.RayUniforms, .{
        .name = "uniforms",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const out_img = @extern(*addrspace(.constant) StorageImage2D, .{
        .name = "out_img",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 8, .y = 8, .z = 1 } }) void {
        const gid = std.spirv.global_invocation_id;
        const w: u32 = @intFromFloat(uniforms.screen[0]);
        const h: u32 = @intFromFloat(uniforms.screen[1]);
        if (gid[0] >= w or gid[1] >= h) return;

        const u = ((@as(f32, @floatFromInt(gid[0])) + 0.5) / uniforms.screen[0]) * 2.0 - 1.0;
        const v = 1.0 - ((@as(f32, @floatFromInt(gid[1])) + 0.5) / uniforms.screen[1]) * 2.0;

        const mode: u32 = @intFromFloat(uniforms.screen[2]);
        const ro = Vec3{ uniforms.camera[0], uniforms.camera[1], uniforms.camera[2] };
        const rd = norm3(Vec3{ u * uniforms.camera[3], v * uniforms.camera[3], -1.0 });
        const ldir = norm3(Vec3{ uniforms.light[0], uniforms.light[1], uniforms.light[2] });

        var color = Vec4{ 0.08, 0.12, 0.22, 1.0 };

        if (mode == 0) {
            // ray_traced_triangle: barycentric RGB Möller-Trumbore hit
            const hit = intersectTriangle(ro, rd, .{ 0.0, 0.9, 0.0 }, .{ -0.9, -0.7, 0.0 }, .{ 0.9, -0.7, 0.0 });
            if (hit.hit) {
                const bw = 1.0 - hit.u - hit.v;
                color = .{ bw, hit.u, hit.v, 1.0 };
            }
        } else if (mode == 1) {
            // ray_aabb_compute: AABB slab + sphere-inside-AABB intersection
            const hit = intersectBox(ro, rd, .{ -0.8, -0.8, -0.8 }, .{ 0.8, 0.8, 0.8 });
            if (hit.hit) {
                const ndl = clamp01(dot3(hit.normal, ldir) * 0.7 + 0.3);
                color = .{ 0.95 * ndl, 0.45 * ndl, 0.2 * ndl, 1.0 };
            }
        } else if (mode == 2) {
            // ray_cube_compute: rotated ray against unit cube
            const ang = uniforms.screen[3];
            const ca = @cos(ang);
            const sa = @sin(ang);
            const rro = Vec3{ ro[0] * ca + ro[2] * sa, ro[1], -ro[0] * sa + ro[2] * ca };
            const rrd = Vec3{ rd[0] * ca + rd[2] * sa, rd[1], -rd[0] * sa + rd[2] * ca };
            const hit = intersectBox(rro, rrd, .{ -0.75, -0.75, -0.75 }, .{ 0.75, 0.75, 0.75 });
            if (hit.hit) {
                const ndl = clamp01(dot3(hit.normal, ldir) * 0.75 + 0.25);
                color = .{ 0.25 * ndl, 0.85 * ndl, 0.55 * ndl, 1.0 };
            }
        } else if (mode == 3) {
            // ray_cube_normals: visualize cube surface normal directly as RGB
            const ang = uniforms.screen[3];
            const ca = @cos(ang);
            const sa = @sin(ang);
            const rro = Vec3{ ro[0] * ca + ro[2] * sa, ro[1], -ro[0] * sa + ro[2] * ca };
            const rrd = Vec3{ rd[0] * ca + rd[2] * sa, rd[1], -rd[0] * sa + rd[2] * ca };
            const hit = intersectBox(rro, rrd, .{ -0.75, -0.75, -0.75 }, .{ 0.75, 0.75, 0.75 });
            if (hit.hit) {
                color = .{ hit.normal[0] * 0.5 + 0.5, hit.normal[1] * 0.5 + 0.5, hit.normal[2] * 0.5 + 0.5, 1.0 };
            }
        } else {
            // ray_scene: two boxes + ground plane with shadow ray test
            const h1 = intersectBox(ro, rd, .{ -1.1, -0.4, -0.5 }, .{ -0.1, 0.6, 0.5 });
            const h2 = intersectBox(ro, rd, .{ 0.2, -0.4, -0.3 }, .{ 1.1, 0.9, 0.6 });
            var best_t: f32 = 1e9;
            var best_n = Vec3{ 0, 1, 0 };
            var albedo = Vec3{ 0.1, 0.14, 0.22 };
            var did_hit = false;

            if (h1.hit and h1.t < best_t) {
                best_t = h1.t;
                best_n = h1.normal;
                albedo = .{ 0.9, 0.35, 0.25 };
                did_hit = true;
            }
            if (h2.hit and h2.t < best_t) {
                best_t = h2.t;
                best_n = h2.normal;
                albedo = .{ 0.25, 0.75, 0.9 };
                did_hit = true;
            }
            // Ground plane y = -0.4
            if (rd[1] < -1e-4) {
                const tp = (-0.4 - ro[1]) / rd[1];
                if (tp > 0.001 and tp < best_t) {
                    best_t = tp;
                    best_n = .{ 0.0, 1.0, 0.0 };
                    albedo = .{ 0.55, 0.58, 0.52 };
                    did_hit = true;
                }
            }
            if (did_hit) {
                const hp = ro + rd * @as(Vec3, @splat(best_t)) + best_n * @as(Vec3, @splat(0.01));
                const sh1 = intersectBox(hp, ldir, .{ -1.1, -0.4, -0.5 }, .{ -0.1, 0.6, 0.5 });
                const sh2 = intersectBox(hp, ldir, .{ 0.2, -0.4, -0.3 }, .{ 1.1, 0.9, 0.6 });
                const occ: f32 = if (sh1.hit or sh2.hit) 0.25 else 1.0;
                const ndl = clamp01(dot3(best_n, ldir)) * occ * 0.8 + 0.2;
                color = .{ albedo[0] * ndl, albedo[1] * ndl, albedo[2] * ndl, 1.0 };
            }
        }

        std.spirv.imageWrite(out_img, u32, @Vector(2, u32){ gid[0], gid[1] }, color);
    }
};

comptime {
    if (std.mem.eql(u8, stage_opts.stage, "mandelbrot_storage")) {
        @export(&mandelbrot_storage_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "procedural_compute")) {
        @export(&procedural_compute_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "ray_compute")) {
        @export(&ray_compute_stage.main, .{ .name = "main" });
    } else {
        @compileError("unknown compute_images stage: " ++ stage_opts.stage);
    }
}
