//! Query sets (occlusion, timestamp, pipeline statistics), timestamp period &
//! wrap conversion, deterministic command trace capture/replay/serialization
//! (covering wgpu-core-remote / player parity), and diagnostic summaries.
const std = @import("std");
const gpu = @import("../root.zig");
const caps = @import("capabilities.zig");
const enc = @import("encoder.zig");

pub const QueryError = error{
    UnsupportedFeature,
    InvalidQueryCount,
    QueryOutOfRange,
    InvalidDestinationAlignment,
    OutOfMemory,
};

pub const QueryType = enum(u8) {
    occlusion = 0,
    timestamp = 1,
    pipeline_statistics = 2,
};

pub const PipelineStatisticsTypes = packed struct(u32) {
    vertex_shader_invocations: bool = false,
    clipper_invocations: bool = false,
    clipper_primitives_out: bool = false,
    fragment_shader_invocations: bool = false,
    compute_shader_invocations: bool = false,
    _pad: u27 = 0,

    pub fn count(self: PipelineStatisticsTypes) u32 {
        const raw: u32 = @bitCast(self);
        return @popCount(raw);
    }
};

pub const QuerySetDescriptor = struct {
    label: ?[]const u8 = null,
    ty: QueryType,
    count: u32,
    pipeline_statistics: PipelineStatisticsTypes = .{},
};

pub const QuerySet = struct {
    id: u64,
    device_identity: u32,
    ty: QueryType,
    count: u32,
    pipeline_statistics: PipelineStatisticsTypes,
    native_vk_pool: u64 = 0,

    var next_id: std.atomic.Value(u32) = .init(1);

    pub fn init(
        device_identity: u32,
        features: caps.FeatureSet,
        desc: QuerySetDescriptor,
    ) QueryError!QuerySet {
        if (desc.count == 0 or desc.count > 4096) return error.InvalidQueryCount;
        switch (desc.ty) {
            .occlusion => {},
            .timestamp => if (!features.timestamp_query) return error.UnsupportedFeature,
            .pipeline_statistics => {
                if (!features.pipeline_statistics_query) return error.UnsupportedFeature;
                if (desc.pipeline_statistics.count() == 0) return error.InvalidQueryCount;
            },
        }
        return .{
            .id = next_id.fetchAdd(1, .monotonic),
            .device_identity = device_identity,
            .ty = desc.ty,
            .count = desc.count,
            .pipeline_statistics = desc.pipeline_statistics,
        };
    }

    pub fn validateIndex(self: *const QuerySet, query_index: u32) QueryError!void {
        if (query_index >= self.count) return error.QueryOutOfRange;
    }

    pub fn validateResolve(self: *const QuerySet, first_query: u32, query_count: u32, destination_offset: u64, destination_size: u64) QueryError!void {
        if (query_count == 0 or first_query + query_count > self.count) return error.QueryOutOfRange;
        if (destination_offset % 256 != 0) return error.InvalidDestinationAlignment;
        const elem_bytes: u64 = if (self.ty == .pipeline_statistics)
            @as(u64, self.pipeline_statistics.count()) * 8
        else
            8;
        const needed = @as(u64, query_count) * elem_bytes;
        if (destination_offset > destination_size or needed > destination_size - destination_offset) {
            return error.QueryOutOfRange;
        }
    }
};

/// Computes elapsed nanoseconds between two GPU timestamp ticks while properly
/// masking wrap-around according to `timestamp_valid_bits` (e.g. 36 or 64) and
/// multiplying by `timestamp_period_ns`.
pub fn timestampDeltaNs(start_ticks: u64, end_ticks: u64, timestamp_valid_bits: u32, timestamp_period_ns: f32) f64 {
    const bits: u7 = @intCast(@min(@max(timestamp_valid_bits, 1), 64));
    const delta_ticks: u64 = if (bits == 64)
        end_ticks -% start_ticks
    else blk: {
        const mask: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
        break :blk (end_ticks -% start_ticks) & mask;
    };
    return @as(f64, @floatFromInt(delta_ticks)) * @as(f64, timestamp_period_ns);
}

// ---------------------------------------------------------------- Deterministic Command Trace & Remote Wire Serialization

pub const TraceOpTag = enum(u8) {
    begin_compute_pass = 1,
    end_compute_pass = 2,
    begin_render_pass = 3,
    end_render_pass = 4,
    set_pipeline = 5,
    draw = 6,
    dispatch = 7,
    copy_buffer = 8,
    clear_buffer = 9,
    write_timestamp = 10,
    resolve_query_set = 11,
    push_debug_group = 12,
    pop_debug_group = 13,
    set_blend_constant = 14,
    set_stencil_reference = 15,
};

pub const TraceEntry = struct {
    op: TraceOpTag,
    a: u64 = 0,
    b: u64 = 0,
    c: u64 = 0,
    d: u64 = 0,
};

/// Serializable deterministic command trace for capture/replay debugging and
/// wire-protocol transport (parity with `wgpu-core-remote` & `player`).
pub const CommandTrace = struct {
    pub const magic: [4]u8 = .{ 'G', 'P', 'U', 'T' };
    pub const version: u32 = 1;

    allocator: std.mem.Allocator,
    entries: std.ArrayList(TraceEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) CommandTrace {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CommandTrace) void {
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn captureCommandBuffer(self: *CommandTrace, cb: *const enc.CommandBuffer) !void {
        for (cb.commands) |cmd| {
            switch (cmd) {
                .begin_compute_pass => try self.entries.append(self.allocator, .{ .op = .begin_compute_pass }),
                .end_compute_pass => try self.entries.append(self.allocator, .{ .op = .end_compute_pass }),
                .begin_render_pass => try self.entries.append(self.allocator, .{ .op = .begin_render_pass }),
                .end_render_pass => try self.entries.append(self.allocator, .{ .op = .end_render_pass }),
                .set_pipeline => |p| try self.entries.append(self.allocator, .{ .op = .set_pipeline, .a = @intFromEnum(p) }),
                .draw => |dr| try self.entries.append(self.allocator, .{ .op = .draw, .a = dr.first, .b = dr.count, .c = dr.instances, .d = @bitCast(@as(i64, dr.base_vertex)) }),
                .dispatch => |g| try self.entries.append(self.allocator, .{ .op = .dispatch, .a = g[0], .b = g[1], .c = g[2] }),
                .copy_buffer_to_buffer => |cp| try self.entries.append(self.allocator, .{ .op = .copy_buffer, .a = cp.src_offset, .b = cp.dst_offset, .c = cp.size }),
                .clear_buffer => |cl| try self.entries.append(self.allocator, .{ .op = .clear_buffer, .a = cl.offset, .b = cl.size orelse 0 }),
                .write_timestamp => |ts| try self.entries.append(self.allocator, .{ .op = .write_timestamp, .a = ts.query_set, .b = ts.query_index }),
                .resolve_query_set => |rq| try self.entries.append(self.allocator, .{ .op = .resolve_query_set, .a = rq.query_set, .b = rq.first_query, .c = rq.query_count, .d = rq.destination_offset }),
                .push_debug_group => try self.entries.append(self.allocator, .{ .op = .push_debug_group }),
                .pop_debug_group => try self.entries.append(self.allocator, .{ .op = .pop_debug_group }),
                .set_blend_constant => |bc| try self.entries.append(self.allocator, .{ .op = .set_blend_constant, .a = @as(u32, @bitCast(bc[0])), .b = @as(u32, @bitCast(bc[1])), .c = @as(u32, @bitCast(bc[2])), .d = @as(u32, @bitCast(bc[3])) }),
                .set_stencil_reference => |sr| try self.entries.append(self.allocator, .{ .op = .set_stencil_reference, .a = sr }),
                else => {},
            }
        }
    }

    pub fn serialize(self: *const CommandTrace, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, &magic);
        var buf4: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf4, version, .little);
        try out.appendSlice(allocator, &buf4);
        std.mem.writeInt(u32, &buf4, @intCast(self.entries.items.len), .little);
        try out.appendSlice(allocator, &buf4);
        var buf8: [8]u8 = undefined;
        for (self.entries.items) |entry| {
            try out.append(allocator, @intFromEnum(entry.op));
            for ([4]u64{ entry.a, entry.b, entry.c, entry.d }) |v| {
                std.mem.writeInt(u64, &buf8, v, .little);
                try out.appendSlice(allocator, &buf8);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn deserialize(allocator: std.mem.Allocator, bytes: []const u8) error{ InvalidTrace, OutOfMemory }!CommandTrace {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], &magic)) return error.InvalidTrace;
        if (std.mem.readInt(u32, bytes[4..8], .little) != version) return error.InvalidTrace;
        const count = std.mem.readInt(u32, bytes[8..12], .little);
        const expected = 12 + @as(usize, count) * 33;
        if (bytes.len != expected) return error.InvalidTrace;

        var trace = CommandTrace.init(allocator);
        errdefer trace.deinit();
        var off: usize = 12;
        for (0..count) |_| {
            const tag_raw = bytes[off];
            off += 1;
            const op = std.enums.fromInt(TraceOpTag, tag_raw) orelse return error.InvalidTrace;
            const a = std.mem.readInt(u64, bytes[off..][0..8], .little);
            const b = std.mem.readInt(u64, bytes[off + 8 ..][0..8], .little);
            const c = std.mem.readInt(u64, bytes[off + 16 ..][0..8], .little);
            const d = std.mem.readInt(u64, bytes[off + 24 ..][0..8], .little);
            off += 32;
            try trace.entries.append(allocator, .{ .op = op, .a = a, .b = b, .c = c, .d = d });
        }
        return trace;
    }

    pub fn hash(self: *const CommandTrace) u64 {
        var h = std.hash.Wyhash.init(0x78AC_E001);
        for (self.entries.items) |entry| {
            std.hash.autoHash(&h, entry.op);
            std.hash.autoHash(&h, entry.a);
            std.hash.autoHash(&h, entry.b);
            std.hash.autoHash(&h, entry.c);
            std.hash.autoHash(&h, entry.d);
        }
        return h.final();
    }
};

// ---------------------------------------------------------------- tests

test "QuerySet gates features, validates resolve bounds, handles timestamp wrap, and CommandTrace round-trips deterministically" {
    const alloc = std.testing.allocator;

    // 1. Feature gate enforcement.
    try std.testing.expectError(error.UnsupportedFeature, QuerySet.init(1, .empty, .{ .ty = .timestamp, .count = 2 }));
    try std.testing.expectError(error.UnsupportedFeature, QuerySet.init(1, .empty, .{
        .ty = .pipeline_statistics,
        .count = 2,
        .pipeline_statistics = .{ .compute_shader_invocations = true },
    }));

    const qs = try QuerySet.init(1, .{ .timestamp_query = true }, .{ .ty = .timestamp, .count = 4 });
    try qs.validateIndex(3);
    try std.testing.expectError(error.QueryOutOfRange, qs.validateIndex(4));
    try qs.validateResolve(0, 2, 0, 256);
    try std.testing.expectError(error.InvalidDestinationAlignment, qs.validateResolve(0, 2, 16, 256));
    try std.testing.expectError(error.QueryOutOfRange, qs.validateResolve(3, 2, 0, 256));

    // 2. Timestamp wrap-around math (36-bit counter wrap + 10 ns period).
    const wrap_start: u64 = (@as(u64, 1) << 36) - 10;
    const wrap_end: u64 = 15;
    const ns = timestampDeltaNs(wrap_start, wrap_end, 36, 10.0);
    try std.testing.expectApproxEqAbs(@as(f64, 250.0), ns, 1e-6);

    // 3. CommandTrace capture -> binary wire serialization -> deterministic deserialize.
    var ce = try enc.CommandEncoder.init(alloc, 1, "trace-test");
    defer ce.deinit();
    var cp = try ce.beginComputePass("c0");
    try cp.dispatchWorkgroups(16, 1, 1);
    try cp.end();
    try ce.writeTimestamp(qs.id, 0);
    try ce.writeTimestamp(qs.id, 1);
    var cb = try ce.finish();
    defer cb.deinit();

    var trace = CommandTrace.init(alloc);
    defer trace.deinit();
    try trace.captureCommandBuffer(&cb);
    const wire = try trace.serialize(alloc);
    defer alloc.free(wire);
    var decoded = try CommandTrace.deserialize(alloc, wire);
    defer decoded.deinit();
    try std.testing.expectEqual(trace.hash(), decoded.hash());
    try std.testing.expectEqual(@as(usize, 5), decoded.entries.items.len);
    try std.testing.expectError(error.InvalidTrace, CommandTrace.deserialize(alloc, "BAD!"));
}
