//! Shared runtime harness, 3D math, shader bundle, and verification helpers for
//! the recreated `wgpu` examples suite (`examples/wgpu/`).
const std = @import("std");
const gpu = @import("gpu");
const shared = @import("shaders/shared.zig");

pub const Shaders = struct {
    pub const collatz align(4) = @embedFile("spv_collatz").*;
    pub const workgroups align(4) = @embedFile("spv_workgroups").*;
    pub const sync align(4) = @embedFile("spv_sync").*;
    pub const big_buffers align(4) = @embedFile("spv_big_buffers").*;
    pub const matmul16 align(4) = @embedFile("spv_matmul16").*;
    pub const boids_step align(4) = @embedFile("spv_boids_step").*;
    pub const meshlet_gen align(4) = @embedFile("spv_meshlet_gen").*;

    pub const mandelbrot_storage align(4) = @embedFile("spv_mandelbrot_storage").*;
    pub const procedural_compute align(4) = @embedFile("spv_procedural_compute").*;
    pub const ray_compute align(4) = @embedFile("spv_ray_compute").*;

    pub const color_vs align(4) = @embedFile("spv_color_vs").*;
    pub const color_fs align(4) = @embedFile("spv_color_fs").*;
    pub const mrt_fs align(4) = @embedFile("spv_mrt_fs").*;
    pub const fullscreen_vs align(4) = @embedFile("spv_fullscreen_vs").*;
    pub const mandelbrot_fs align(4) = @embedFile("spv_mandelbrot_fs").*;
    pub const ray_frag_fs align(4) = @embedFile("spv_ray_frag_fs").*;
    pub const boids_vs align(4) = @embedFile("spv_boids_vs").*;
    pub const boids_fs align(4) = @embedFile("spv_boids_fs").*;

    pub const mvp_tex_vs align(4) = @embedFile("spv_mvp_tex_vs").*;
    pub const mvp_tex_fs align(4) = @embedFile("spv_mvp_tex_fs").*;
    pub const tex_array_fs align(4) = @embedFile("spv_tex_array_fs").*;
    pub const skybox_vs align(4) = @embedFile("spv_skybox_vs").*;
    pub const skybox_fs align(4) = @embedFile("spv_skybox_fs").*;
    pub const shadow_depth_vs align(4) = @embedFile("spv_shadow_depth_vs").*;
    pub const shadow_depth_fs align(4) = @embedFile("spv_shadow_depth_fs").*;
    pub const shadow_lit_vs align(4) = @embedFile("spv_shadow_lit_vs").*;
    pub const shadow_lit_fs align(4) = @embedFile("spv_shadow_lit_fs").*;
    pub const water_vs align(4) = @embedFile("spv_water_vs").*;
    pub const water_fs align(4) = @embedFile("spv_water_fs").*;
};

pub const ExampleContext = struct {
    alloc: std.mem.Allocator,
    inst: *gpu.Instance,
    adapter: *const gpu.Adapter,
    owned: *gpu.OwnedDevice,
    dev: *gpu.Device,
    save_dir: ?[]const u8 = null,

    pub fn submitAndWait(self: *ExampleContext, enc: *gpu.CommandEncoder) !void {
        var cb = try enc.finish();
        defer cb.deinit();
        var batch = [_]*gpu.CommandBuffer{&cb};
        _ = try self.owned.queue.submit(&batch);
        self.owned.waitIdle();
    }

    pub fn checkUniformAbi(self: *ExampleContext, comptime HostType: type, spv: []const u8, set: u32, binding: u32) !void {
        var refl = try gpu.spirv.reflect.reflectBytes(self.alloc, spv, null);
        defer refl.deinit();
        try gpu.spirv.checkModuleUniformAbi(HostType, &refl, set, binding);
    }

    pub fn maybeSavePpm(self: *ExampleContext, name: []const u8, w: u32, h: u32, rgba: []const u8) !void {
        const dir_path = self.save_dir orelse return;
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch {};
        const full = try std.fmt.allocPrint(self.alloc, "{s}/{s}.ppm", .{ dir_path, name });
        defer self.alloc.free(full);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        const header = try std.fmt.allocPrint(self.alloc, "P6\n{d} {d}\n255\n", .{ w, h });
        defer self.alloc.free(header);
        try buf.appendSlice(self.alloc, header);
        try buf.ensureUnusedCapacity(self.alloc, @as(usize, w) * @as(usize, h) * 3);
        for (0..@as(usize, w) * @as(usize, h)) |i| {
            buf.appendAssumeCapacity(rgba[i * 4 + 0]);
            buf.appendAssumeCapacity(rgba[i * 4 + 1]);
            buf.appendAssumeCapacity(rgba[i * 4 + 2]);
        }
        var f = try std.Io.Dir.cwd().createFile(io, full, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, buf.items);
    }
};

pub const RenderTarget = struct {
    image: gpu.Image,
    view: gpu.View,
    depth_image: gpu.Image = .invalid,
    depth_view: gpu.View = .invalid,
    width: u32,
    height: u32,

    pub fn init(dev: *gpu.Device, width: u32, height: u32, format: gpu.PixelFormat, depth_format: ?gpu.PixelFormat) !RenderTarget {
        const img = try dev.createImage(.{
            .usage = .{ .color_attachment = true, .copy_src = true },
            .width = width,
            .height = height,
            .format = format,
        });
        errdefer dev.destroy(img);
        const view = try dev.createView(.{ .color_attachment = .{ .image = img } });
        errdefer dev.destroy(view);

        var rt: RenderTarget = .{ .image = img, .view = view, .width = width, .height = height };
        if (depth_format) |df| {
            rt.depth_image = try dev.createImage(.{
                .usage = .{ .depth_stencil_attachment = true },
                .width = width,
                .height = height,
                .format = df,
            });
            errdefer dev.destroy(rt.depth_image);
            rt.depth_view = try dev.createView(.{ .depth_stencil_attachment = .{ .image = rt.depth_image } });
        }
        return rt;
    }

    pub fn deinit(self: *RenderTarget, dev: *gpu.Device) void {
        if (self.depth_view != .invalid) dev.destroy(self.depth_view);
        if (self.depth_image != .invalid) dev.destroy(self.depth_image);
        dev.destroy(self.view);
        dev.destroy(self.image);
    }
};

pub const ColorVert = extern struct {
    pos: [4]f32,
    col: [4]f32,
};

pub const TexVert = extern struct {
    pos: [4]f32,
    uv: [2]f32,
};

pub const NrmVert = extern struct {
    pos: [4]f32,
    nrm: [4]f32,
};

pub const fullscreen_tri = [6]f32{ -1.0, -1.0, 3.0, -1.0, -1.0, 3.0 };

pub fn createColorShader(dev: *gpu.Device, label: [:0]const u8) !gpu.Shader {
    return dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &Shaders.color_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &Shaders.color_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{.{
            .slot = 0,
            .stage = .fragment,
            .size = @sizeOf(shared.ColorUniforms),
            .bindings = .{ .spirv = 0 },
        }},
        .label = label,
    });
}

pub fn createMvpTexShader(dev: *gpu.Device, label: [:0]const u8) !gpu.Shader {
    return dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &Shaders.mvp_tex_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &Shaders.mvp_tex_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{
            .{ .slot = 0, .stage = .vertex, .size = @sizeOf(shared.MvpUniforms), .bindings = .{ .spirv = 0 } },
            .{ .slot = 1, .stage = .fragment, .size = @sizeOf(shared.MvpUniforms), .bindings = .{ .spirv = 1 } },
        },
        .views = &.{.{
            .slot = 0,
            .stage = .fragment,
            .kind = .{ .texture = .{ .image_type = .@"2d", .sample_type = .float } },
            .bindings = .{ .spirv = 0 },
        }},
        .samplers = &.{.{
            .slot = 0,
            .stage = .fragment,
            .type = .filtering,
            .bindings = .{ .spirv = 1 },
        }},
        .texture_sampler_pairs = &.{.{ .stage = .fragment, .view = 0, .sampler = 0 }},
        .label = label,
    });
}

pub fn countDistinctPixels(rgba: []const u8, bg_r: u8, bg_g: u8, bg_b: u8, tol: i32) usize {
    var count: usize = 0;
    const n = rgba.len / 4;
    for (0..n) |i| {
        const dr = @abs(@as(i32, rgba[i * 4 + 0]) - @as(i32, bg_r));
        const dg = @abs(@as(i32, rgba[i * 4 + 1]) - @as(i32, bg_g));
        const db = @abs(@as(i32, rgba[i * 4 + 2]) - @as(i32, bg_b));
        if (dr > tol or dg > tol or db > tol) count += 1;
    }
    return count;
}

pub fn expectPixelNear(rgba: []const u8, w: u32, x: u32, y: u32, er: i32, eg: i32, eb: i32, tol: i32) !void {
    const off = (@as(usize, y) * @as(usize, w) + @as(usize, x)) * 4;
    if (@abs(@as(i32, rgba[off + 0]) - er) > tol or
        @abs(@as(i32, rgba[off + 1]) - eg) > tol or
        @abs(@as(i32, rgba[off + 2]) - eb) > tol)
    {
        std.debug.print(
            "pixel mismatch at ({d},{d}): got=({d},{d},{d}) expected=({d},{d},{d}) tol={d}\n",
            .{ x, y, rgba[off + 0], rgba[off + 1], rgba[off + 2], er, eg, eb, tol },
        );
        return error.PixelMismatch;
    }
}

pub fn createSolidTexture(alloc: std.mem.Allocator, dev: *gpu.Device, w: u32, h: u32, rgba: [4]u8) !struct { img: gpu.Image, view: gpu.View } {
    const pixels = try alloc.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    defer alloc.free(pixels);
    for (0..@as(usize, w) * @as(usize, h)) |i| {
        pixels[i * 4 + 0] = rgba[0];
        pixels[i * 4 + 1] = rgba[1];
        pixels[i * 4 + 2] = rgba[2];
        pixels[i * 4 + 3] = rgba[3];
    }
    const img = try dev.createImage(.{ .width = w, .height = h, .format = .rgba8, .data = &.{pixels} });
    errdefer dev.destroy(img);
    const view = try dev.createView(.{ .texture = .{ .image = img } });
    return .{ .img = img, .view = view };
}

pub fn createCheckerTexture(alloc: std.mem.Allocator, dev: *gpu.Device, w: u32, h: u32, cell: u32, c0: [4]u8, c1: [4]u8) !struct { img: gpu.Image, view: gpu.View } {
    const pixels = try alloc.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    defer alloc.free(pixels);
    for (0..h) |y| {
        for (0..w) |x| {
            const c = if ((((x / cell) + (y / cell)) & 1) == 0) c0 else c1;
            const off = (y * w + x) * 4;
            pixels[off + 0] = c[0];
            pixels[off + 1] = c[1];
            pixels[off + 2] = c[2];
            pixels[off + 3] = c[3];
        }
    }
    const img = try dev.createImage(.{ .width = w, .height = h, .format = .rgba8, .data = &.{pixels} });
    errdefer dev.destroy(img);
    const view = try dev.createView(.{ .texture = .{ .image = img } });
    return .{ .img = img, .view = view };
}

// ---------------------------------------------------------------- 3D column-major matrix math

pub const Mat4 = [4][4]f32;

pub fn mat4Identity() Mat4 {
    return .{
        .{ 1, 0, 0, 0 },
        .{ 0, 1, 0, 0 },
        .{ 0, 0, 1, 0 },
        .{ 0, 0, 0, 1 },
    };
}

pub fn mat4Mul(a: Mat4, b: Mat4) Mat4 {
    var out: Mat4 = .{ .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } };
    for (0..4) |col| {
        for (0..4) |row| {
            var s: f32 = 0;
            for (0..4) |k| s += a[k][row] * b[col][k];
            out[col][row] = s;
        }
    }
    return out;
}

pub fn mat4Translate(x: f32, y: f32, z: f32) Mat4 {
    var m = mat4Identity();
    m[3] = .{ x, y, z, 1 };
    return m;
}

pub fn mat4Scale(x: f32, y: f32, z: f32) Mat4 {
    return .{
        .{ x, 0, 0, 0 },
        .{ 0, y, 0, 0 },
        .{ 0, 0, z, 0 },
        .{ 0, 0, 0, 1 },
    };
}

pub fn mat4RotateY(rad: f32) Mat4 {
    const c = @cos(rad);
    const s = @sin(rad);
    return .{
        .{ c, 0, -s, 0 },
        .{ 0, 1, 0, 0 },
        .{ s, 0, c, 0 },
        .{ 0, 0, 0, 1 },
    };
}

pub fn mat4RotateX(rad: f32) Mat4 {
    const c = @cos(rad);
    const s = @sin(rad);
    return .{
        .{ 1, 0, 0, 0 },
        .{ 0, c, s, 0 },
        .{ 0, -s, c, 0 },
        .{ 0, 0, 0, 1 },
    };
}

pub fn mat4Perspective(fov_y_rad: f32, aspect: f32, near: f32, far: f32) Mat4 {
    const f = 1.0 / @tan(fov_y_rad * 0.5);
    const nf = 1.0 / (near - far);
    return .{
        .{ f / aspect, 0, 0, 0 },
        .{ 0, f, 0, 0 },
        .{ 0, 0, far * nf, -1 },
        .{ 0, 0, near * far * nf, 0 },
    };
}

pub fn mat4Ortho(l: f32, r: f32, b: f32, t: f32, n: f32, f: f32) Mat4 {
    return .{
        .{ 2.0 / (r - l), 0, 0, 0 },
        .{ 0, 2.0 / (t - b), 0, 0 },
        .{ 0, 0, 1.0 / (n - f), 0 },
        .{ -(r + l) / (r - l), -(t + b) / (t - b), n / (n - f), 1 },
    };
}

pub fn mat4LookAt(eye: [3]f32, target: [3]f32, up: [3]f32) Mat4 {
    const f_raw = [3]f32{ target[0] - eye[0], target[1] - eye[1], target[2] - eye[2] };
    const fl = @sqrt(f_raw[0] * f_raw[0] + f_raw[1] * f_raw[1] + f_raw[2] * f_raw[2]);
    const f = [3]f32{ f_raw[0] / fl, f_raw[1] / fl, f_raw[2] / fl };
    const s_raw = [3]f32{
        f[1] * up[2] - f[2] * up[1],
        f[2] * up[0] - f[0] * up[2],
        f[0] * up[1] - f[1] * up[0],
    };
    const sl = @sqrt(s_raw[0] * s_raw[0] + s_raw[1] * s_raw[1] + s_raw[2] * s_raw[2]);
    const s = [3]f32{ s_raw[0] / sl, s_raw[1] / sl, s_raw[2] / sl };
    const u = [3]f32{
        s[1] * f[2] - s[2] * f[1],
        s[2] * f[0] - s[0] * f[2],
        s[0] * f[1] - s[1] * f[0],
    };
    return .{
        .{ s[0], u[0], -f[0], 0 },
        .{ s[1], u[1], -f[1], 0 },
        .{ s[2], u[2], -f[2], 0 },
        .{
            -(s[0] * eye[0] + s[1] * eye[1] + s[2] * eye[2]),
            -(u[0] * eye[0] + u[1] * eye[1] + u[2] * eye[2]),
            f[0] * eye[0] + f[1] * eye[1] + f[2] * eye[2],
            1,
        },
    };
}
