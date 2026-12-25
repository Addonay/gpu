//! Native Zig `spirv32-vulkan` compute shaders for the recreated `wgpu` examples:
//! - `collatz` (`01_hello_compute`, `repeated_compute`)
//! - `workgroups` (`hello_workgroups`)
//! - `sync` (`hello_synchronization`: `addrspace(.shared)` + `workgroupBarrier`)
//! - `big_buffers` (`big_compute_buffers`: multi-buffer large dataset compute)
//! - `matmul16` (`cooperative_matrix`: 16x16 C = A*B + D matrix multiply)
//! - `boids_step` (`boids`: 256-particle flocking simulation step)
//! - `meshlet_gen` (`mesh_shader`: meshlet triangle vertex & primitive generation)
const std = @import("std");
const stage_opts = @import("shader_stage");
const shared = @import("shared.zig");

const RuntimeU32 = @SpirvType(.{ .runtime_array = u32 });
const RuntimeF32 = @SpirvType(.{ .runtime_array = f32 });
const RuntimeBoid = @SpirvType(.{ .runtime_array = shared.Boid });
const RuntimeMeshVert = @SpirvType(.{ .runtime_array = shared.MeshletVertex });

const U32Buf = extern struct { data: RuntimeU32 };
const F32Buf = extern struct { data: RuntimeF32 };
const BoidBuf = extern struct { data: RuntimeBoid };
const MeshVertBuf = extern struct { data: RuntimeMeshVert };

const collatz_stage = struct {
    const buf = @extern(*addrspace(.storage_buffer) U32Buf, .{
        .name = "v_indices",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });

    fn collatzIterations(n_base: u32) u32 {
        var n: u32 = n_base;
        var i: u32 = 0;
        while (n > 1) {
            if ((n & 1) == 0) {
                n = n >> 1;
            } else {
                if (n >= 1431655765) {
                    return 0xffff_ffff;
                }
                n = 3 *% n +% 1;
            }
            i +%= 1;
        }
        return i;
    }

    fn main() callconv(.{ .spirv_kernel = .{ .x = 64, .y = 1, .z = 1 } }) void {
        const idx = std.spirv.global_invocation_id[0];
        buf.data[idx] = collatzIterations(buf.data[idx]);
    }
};

const workgroups_stage = struct {
    const out = @extern(*addrspace(.storage_buffer) U32Buf, .{
        .name = "out_buf",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 4, .y = 2, .z = 1 } }) void {
        const gid = std.spirv.global_invocation_id;
        const wid = std.spirv.workgroup_id;
        const lid = std.spirv.local_invocation_id;
        const nwg = std.spirv.num_workgroups;
        const stride_x = nwg[0] * 4;
        const idx = gid[1] * stride_x + gid[0];
        // Pack workgroup_id.x, workgroup_id.y, local_id.x, local_id.y into u32
        out.data[idx] = (wid[0] << 24) | (wid[1] << 16) | (lid[0] << 8) | lid[1];
    }
};

const sync_stage = struct {
    const tile = @extern(*addrspace(.shared) [64]u32, .{ .name = "shared_tile" });
    const in_buf = @extern(*addrspace(.storage_buffer) const U32Buf, .{
        .name = "in_buf",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });
    const out_buf = @extern(*addrspace(.storage_buffer) U32Buf, .{
        .name = "out_buf",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 1 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 64, .y = 1, .z = 1 } }) void {
        const lid = std.spirv.local_invocation_id[0];
        const gid = std.spirv.global_invocation_id[0];
        const wg_base = std.spirv.workgroup_id[0] * 64;
        // Load into workgroup shared memory, barrier, then reverse within each 64-lane group
        // and add neighbor to prove inter-invocation visibility across the barrier.
        tile[lid] = in_buf.data[gid];
        std.spirv.workgroupBarrier();
        const rev = tile[63 - lid];
        const next = tile[(lid + 1) & 63];
        out_buf.data[wg_base + lid] = rev +% next;
    }
};

const big_buffers_stage = struct {
    const params = @extern(*addrspace(.uniform) const shared.BigBufParams, .{
        .name = "params",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const src_a = @extern(*addrspace(.storage_buffer) const U32Buf, .{
        .name = "src_a",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });
    const src_b = @extern(*addrspace(.storage_buffer) const U32Buf, .{
        .name = "src_b",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 1 } },
    });
    const dst = @extern(*addrspace(.storage_buffer) U32Buf, .{
        .name = "dst",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 2 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 64, .y = 1, .z = 1 } }) void {
        const idx = std.spirv.global_invocation_id[0];
        if (idx < params.count) {
            dst.data[idx] = src_a.data[idx] *% params.scale +% src_b.data[idx] +% params.bias;
        }
    }
};

const matmul16_stage = struct {
    const mat_a = @extern(*addrspace(.storage_buffer) const F32Buf, .{
        .name = "mat_a",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });
    const mat_b = @extern(*addrspace(.storage_buffer) const F32Buf, .{
        .name = "mat_b",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 1 } },
    });
    const mat_d = @extern(*addrspace(.storage_buffer) const F32Buf, .{
        .name = "mat_d",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 2 } },
    });
    const mat_c = @extern(*addrspace(.storage_buffer) F32Buf, .{
        .name = "mat_c",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 3 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 16, .y = 16, .z = 1 } }) void {
        const col = std.spirv.global_invocation_id[0];
        const row = std.spirv.global_invocation_id[1];
        if (row < 16 and col < 16) {
            var acc: f32 = mat_d.data[row * 16 + col];
            var k: u32 = 0;
            while (k < 16) : (k += 1) {
                acc += mat_a.data[row * 16 + k] * mat_b.data[k * 16 + col];
            }
            mat_c.data[row * 16 + col] = acc;
        }
    }
};

const boids_step_stage = struct {
    const params = @extern(*addrspace(.uniform) const shared.BoidsParams, .{
        .name = "params",
        .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
    });
    const src = @extern(*addrspace(.storage_buffer) const BoidBuf, .{
        .name = "src_boids",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });
    const dst = @extern(*addrspace(.storage_buffer) BoidBuf, .{
        .name = "dst_boids",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 1 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 64, .y = 1, .z = 1 } }) void {
        const idx = std.spirv.global_invocation_id[0];
        const count: u32 = @intFromFloat(params.weights[3]);
        if (idx >= count) return;

        const me = src.data[idx].state;
        var px = me[0];
        var py = me[1];
        var vx = me[2];
        var vy = me[3];

        const dt = params.rules[0];
        const sep_d = params.rules[1];
        const ali_d = params.rules[2];
        const coh_d = params.rules[3];

        var cmx: f32 = 0.0;
        var cmy: f32 = 0.0;
        var cm_n: f32 = 0.0;
        var sx: f32 = 0.0;
        var sy: f32 = 0.0;
        var ax: f32 = 0.0;
        var ay: f32 = 0.0;
        var a_n: f32 = 0.0;

        var j: u32 = 0;
        while (j < count) : (j += 1) {
            if (j == idx) continue;
            const other = src.data[j].state;
            const dx = px - other[0];
            const dy = py - other[1];
            const dist = @sqrt(dx * dx + dy * dy + 0.00001);
            if (dist < sep_d) {
                sx += dx / dist;
                sy += dy / dist;
            }
            if (dist < ali_d) {
                ax += other[2];
                ay += other[3];
                a_n += 1.0;
            }
            if (dist < coh_d) {
                cmx += other[0];
                cmy += other[1];
                cm_n += 1.0;
            }
        }

        if (cm_n > 0.0) {
            vx += ((cmx / cm_n) - px) * params.weights[2];
            vy += ((cmy / cm_n) - py) * params.weights[2];
        }
        if (a_n > 0.0) {
            vx += (ax / a_n) * params.weights[1];
            vy += (ay / a_n) * params.weights[1];
        }
        vx += sx * params.weights[0];
        vy += sy * params.weights[0];

        // Clamp speed to [0.02, 0.15]
        const speed = @sqrt(vx * vx + vy * vy + 0.000001);
        const clamped = if (speed > 0.15) @as(f32, 0.15) else if (speed < 0.02) @as(f32, 0.02) else speed;
        vx = (vx / speed) * clamped;
        vy = (vy / speed) * clamped;

        px += vx * dt;
        py += vy * dt;
        if (px < -1.0) px += 2.0;
        if (px > 1.0) px -= 2.0;
        if (py < -1.0) py += 2.0;
        if (py > 1.0) py -= 2.0;

        dst.data[idx].state = .{ px, py, vx, vy };
    }
};

const meshlet_gen_stage = struct {
    const out = @extern(*addrspace(.storage_buffer) MeshVertBuf, .{
        .name = "mesh_verts",
        .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
    });

    fn main() callconv(.{ .spirv_kernel = .{ .x = 3, .y = 1, .z = 1 } }) void {
        const lid = std.spirv.local_invocation_id[0];
        const wg = std.spirv.workgroup_id[0];
        const base = wg * 3 + lid;
        const fx: f32 = @floatFromInt(wg);
        const offset_x = (fx - 0.5) * 0.6;
        if (lid == 0) {
            out.data[base].pos = .{ offset_x, 0.6, 0.0, 1.0 };
            out.data[base].color = if (wg == 0) .{ 1.0, 0.2, 0.2, 1.0 } else .{ 0.2, 0.8, 1.0, 1.0 };
        } else if (lid == 1) {
            out.data[base].pos = .{ offset_x - 0.4, -0.5, 0.0, 1.0 };
            out.data[base].color = if (wg == 0) .{ 0.2, 1.0, 0.3, 1.0 } else .{ 1.0, 0.8, 0.2, 1.0 };
        } else {
            out.data[base].pos = .{ offset_x + 0.4, -0.5, 0.0, 1.0 };
            out.data[base].color = if (wg == 0) .{ 0.2, 0.3, 1.0, 1.0 } else .{ 0.9, 0.2, 0.9, 1.0 };
        }
    }
};

comptime {
    if (std.mem.eql(u8, stage_opts.stage, "collatz")) {
        @export(&collatz_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "workgroups")) {
        @export(&workgroups_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "sync")) {
        @export(&sync_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "big_buffers")) {
        @export(&big_buffers_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "matmul16")) {
        @export(&matmul16_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "boids_step")) {
        @export(&boids_step_stage.main, .{ .name = "main" });
    } else if (std.mem.eql(u8, stage_opts.stage, "meshlet_gen")) {
        @export(&meshlet_gen_stage.main, .{ .name = "main" });
    } else {
        @compileError("unknown compute_basics stage: " ++ stage_opts.stage);
    }
}
