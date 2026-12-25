//! Native Zig vertex + fragment shader pair sharing `shared.QuadUniforms` with
//! host code. Compiled twice by `build.zig` via `addZigShader`:
//! - `stage == "vertex"` exports `vs_main` (`.spirv_vertex`)
//! - `stage == "fragment"` exports `fs_main` (`.spirv_fragment`)
const std = @import("std");
const stage_opts = @import("shader_stage");
const shared = @import("shared.zig");

const Vec2 = @Vector(2, f32);
const Vec4 = @Vector(4, f32);

const vertex_stage = struct {
    const in_pos = @extern(*addrspace(.input) const Vec2, .{
        .name = "inPos",
        .decoration = .{ .location = 0 },
    });

    const out_uv = @extern(*addrspace(.output) Vec2, .{
        .name = "outUv",
        .decoration = .{ .location = 0 },
    });

    fn main() callconv(.spirv_vertex) void {
        const p = in_pos.*;
        std.spirv.position_out.* = .{ p[0], p[1], 0.0, 1.0 };
        out_uv.* = .{ p[0] * 0.5 + 0.5, p[1] * 0.5 + 0.5 };
    }
};

const fragment_stage = struct {
    const in_uv = @extern(*addrspace(.input) const Vec2, .{
        .name = "inUv",
        .decoration = .{ .location = 0 },
    });

    const uniforms = @extern(*addrspace(.uniform) const shared.QuadUniforms, .{
        .name = "uniforms",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });

    const out_color = @extern(*addrspace(.output) Vec4, .{
        .name = "outColor",
        .decoration = .{ .location = 0 },
    });

    fn main() callconv(.{ .spirv_fragment = .{} }) void {
        // Use both frag_coord (exact pixel rect test) and in_uv (verifies vertex->fragment varying link).
        const fc = std.spirv.frag_coord;
        const uv = in_uv.*;
        const r = uniforms.rect;
        const inside = (fc[0] >= r[0]) and (fc[0] < r[2]) and (fc[1] >= r[1]) and (fc[1] < r[3]);
        const uv_valid = (uv[0] >= -10.0) and (uv[1] >= -10.0);
        if (inside and uv_valid) {
            out_color.* = uniforms.inside_color;
        } else {
            out_color.* = uniforms.outside_color;
        }
    }
};

comptime {
    if (std.mem.eql(u8, stage_opts.stage, "vertex")) {
        @export(&vertex_stage.main, .{ .name = "vs_main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "fragment")) {
        @export(&fragment_stage.main, .{ .name = "fs_main" });
    } else {
        @compileError("unknown shader stage: " ++ stage_opts.stage);
    }
}
