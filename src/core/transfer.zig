//! Full transfer validation (all copy directions, compressed block alignment,
//! subresource bounds), lazy/explicit resource initialization tracking,
//! CPU-mapped buffer range semantics (`mapAsync` / `getMappedRange` / `unmap`),
//! budget-aware persistent/transient device-memory suballocator, and StagingBelt.
const std = @import("std");
const gpu = @import("../root.zig");
const formats = @import("formats.zig");
const e = @import("enums.zig");

pub const TransferError = error{
    ZeroExtent,
    OutOfBounds,
    UnalignedOffset,
    UnalignedBlockExtent,
    InvalidRowPitch,
    InvalidMipOrLayer,
    FormatMismatch,
    AlreadyMapped,
    NotMapped,
    InvalidMapMode,
    BudgetExceeded,
    OutOfMemory,
};

pub fn pixelBlockInfo(fmt: gpu.PixelFormat) struct { block_dim: u32, block_bytes: u32 } {
    const internal_fmt: e.PixelFormat = @fromBackingInt(@intCast(@backingInt(fmt)));
    const bd: u32 = @intCast(@max(formats.blockDimension(internal_fmt), 1));
    const bs: u32 = @intCast(@max(formats.blockSize(internal_fmt), 1));
    return .{ .block_dim = bd, .block_bytes = bs };
}

pub fn mipExtent(dim: u32, mip_level: u32) u32 {
    if (mip_level >= 32) return 1;
    return @max(dim >> @intCast(mip_level), 1);
}

/// Validates a buffer-to-buffer copy (alignment, non-zero size, bounds).
pub fn validateBufferToBufferCopy(
    src_size: u64,
    dst_size: u64,
    src_offset: u64,
    dst_offset: u64,
    size: u64,
) TransferError!void {
    if (size == 0) return error.ZeroExtent;
    if (src_offset % 4 != 0 or dst_offset % 4 != 0 or size % 4 != 0) return error.UnalignedOffset;
    if (src_offset > src_size or size > src_size - src_offset) return error.OutOfBounds;
    if (dst_offset > dst_size or size > dst_size - dst_offset) return error.OutOfBounds;
}

/// Validates a buffer-to-texture or texture-to-buffer copy, including compressed
/// block alignment (`BC`/`ETC2`/`ASTC`), mip bounds, and row pitch.
pub fn validateBufferTextureCopy(
    buffer_size: u64,
    buffer_offset: u64,
    bytes_per_row: u32,
    rows_per_image: u32,
    tex_width: u32,
    tex_height: u32,
    tex_layers: u32,
    tex_mips: u32,
    format: gpu.PixelFormat,
    mip_level: u32,
    origin: [3]u32,
    extent: [3]u32,
    require_256_row_pitch: bool,
) TransferError!void {
    if (extent[0] == 0 or extent[1] == 0 or extent[2] == 0) return error.ZeroExtent;
    if (mip_level >= tex_mips) return error.InvalidMipOrLayer;

    const mw = mipExtent(tex_width, mip_level);
    const mh = mipExtent(tex_height, mip_level);
    if (origin[0] + extent[0] > mw or origin[1] + extent[1] > mh or origin[2] + extent[2] > tex_layers) {
        return error.OutOfBounds;
    }

    const bi = pixelBlockInfo(format);
    if (origin[0] % bi.block_dim != 0 or origin[1] % bi.block_dim != 0) return error.UnalignedBlockExtent;
    if ((extent[0] % bi.block_dim != 0 and origin[0] + extent[0] != mw) or
        (extent[1] % bi.block_dim != 0 and origin[1] + extent[1] != mh))
    {
        return error.UnalignedBlockExtent;
    }

    const blocks_x = (extent[0] + bi.block_dim - 1) / bi.block_dim;
    const blocks_y = (extent[1] + bi.block_dim - 1) / bi.block_dim;
    const min_row_bytes = blocks_x * bi.block_bytes;
    if (bytes_per_row < min_row_bytes) return error.InvalidRowPitch;
    if (require_256_row_pitch and extent[1] > bi.block_dim and bytes_per_row % 256 != 0) {
        return error.InvalidRowPitch;
    }
    const effective_rows = if (rows_per_image == 0) blocks_y else rows_per_image;
    if (effective_rows < blocks_y) return error.InvalidRowPitch;

    const last_row_bytes: u64 = min_row_bytes;
    const slice_bytes: u64 = @as(u64, bytes_per_row) * effective_rows;
    const total_bytes: u64 = if (extent[2] == 1)
        @as(u64, bytes_per_row) * (blocks_y - 1) + last_row_bytes
    else
        slice_bytes * (extent[2] - 1) + @as(u64, bytes_per_row) * (blocks_y - 1) + last_row_bytes;

    if (buffer_offset > buffer_size or total_bytes > buffer_size - buffer_offset) return error.OutOfBounds;
}

/// Validates a texture-to-texture copy across mip levels, layers, and formats.
pub fn validateTextureToTextureCopy(
    src_format: gpu.PixelFormat,
    dst_format: gpu.PixelFormat,
    src_dims: [3]u32,
    src_mips: u32,
    src_mip: u32,
    src_origin: [3]u32,
    dst_dims: [3]u32,
    dst_mips: u32,
    dst_mip: u32,
    dst_origin: [3]u32,
    extent: [3]u32,
) TransferError!void {
    if (src_format != dst_format) return error.FormatMismatch;
    if (extent[0] == 0 or extent[1] == 0 or extent[2] == 0) return error.ZeroExtent;
    if (src_mip >= src_mips or dst_mip >= dst_mips) return error.InvalidMipOrLayer;

    const smw = mipExtent(src_dims[0], src_mip);
    const smh = mipExtent(src_dims[1], src_mip);
    const dmw = mipExtent(dst_dims[0], dst_mip);
    const dmh = mipExtent(dst_dims[1], dst_mip);
    if (src_origin[0] + extent[0] > smw or src_origin[1] + extent[1] > smh or src_origin[2] + extent[2] > src_dims[2]) {
        return error.OutOfBounds;
    }
    if (dst_origin[0] + extent[0] > dmw or dst_origin[1] + extent[1] > dmh or dst_origin[2] + extent[2] > dst_dims[2]) {
        return error.OutOfBounds;
    }
    const bi = pixelBlockInfo(src_format);
    if (src_origin[0] % bi.block_dim != 0 or src_origin[1] % bi.block_dim != 0 or
        dst_origin[0] % bi.block_dim != 0 or dst_origin[1] % bi.block_dim != 0)
    {
        return error.UnalignedBlockExtent;
    }
}

/// Validates `clearBuffer` (4-byte aligned offset and size).
pub fn validateClearBuffer(buffer_size: u64, offset: u64, size: ?u64) TransferError!u64 {
    if (offset % 4 != 0 or offset > buffer_size) return error.UnalignedOffset;
    const resolved = size orelse (buffer_size - offset);
    if (resolved % 4 != 0) return error.UnalignedOffset;
    if (resolved > buffer_size - offset) return error.OutOfBounds;
    return resolved;
}

// ---------------------------------------------------------------- Initialization Tracker

/// Tracks initialized byte ranges for buffers to ensure uninitialized GPU
/// memory is cleared before first read (matching wgpu-core `BufferInitTracker`).
pub const BufferInitTracker = struct {
    pub const Range = struct { start: u64, end: u64 };

    allocator: std.mem.Allocator,
    total_size: u64,
    uninitialized: std.ArrayList(Range) = .empty,

    pub fn init(allocator: std.mem.Allocator, total_size: u64, initially_populated: bool) !BufferInitTracker {
        var self: BufferInitTracker = .{ .allocator = allocator, .total_size = total_size };
        if (!initially_populated and total_size > 0) {
            try self.uninitialized.append(allocator, .{ .start = 0, .end = total_size });
        }
        return self;
    }

    pub fn deinit(self: *BufferInitTracker) void {
        self.uninitialized.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn isFullyInitialized(self: *const BufferInitTracker) bool {
        return self.uninitialized.items.len == 0;
    }

    /// Marks `[start, end)` as initialized and returns the subranges that were
    /// previously uninitialized (caller emits zero-clears only for those when reading).
    pub fn drainUninitialized(self: *BufferInitTracker, allocator: std.mem.Allocator, start: u64, end: u64) ![]Range {
        if (start >= end or self.uninitialized.items.len == 0) return try allocator.alloc(Range, 0);
        var to_clear: std.ArrayList(Range) = .empty;
        errdefer to_clear.deinit(allocator);
        var next: std.ArrayList(Range) = .empty;
        errdefer next.deinit(self.allocator);

        for (self.uninitialized.items) |r| {
            if (r.end <= start or r.start >= end) {
                try next.append(self.allocator, r);
            } else {
                const overlap_s = @max(r.start, start);
                const overlap_e = @min(r.end, end);
                if (overlap_s < overlap_e) try to_clear.append(allocator, .{ .start = overlap_s, .end = overlap_e });
                if (r.start < start) try next.append(self.allocator, .{ .start = r.start, .end = start });
                if (r.end > end) try next.append(self.allocator, .{ .start = end, .end = r.end });
            }
        }
        self.uninitialized.deinit(self.allocator);
        self.uninitialized = next;
        return to_clear.toOwnedSlice(allocator);
    }
};

// ---------------------------------------------------------------- Mapped Ranges

pub const MapMode = enum { read, write };

pub const MapState = enum { unmapped, pending, mapped };

/// Host-visible mapped range manager matching WebGPU `mapAsync` / `getMappedRange` / `unmap`.
pub const MappedBuffer = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    state: MapState = .unmapped,
    mode: MapMode = .read,
    mapped_offset: usize = 0,
    mapped_size: usize = 0,
    destroyed: bool = false,

    pub fn init(allocator: std.mem.Allocator, size: usize, mapped_at_creation: bool) !MappedBuffer {
        const storage = try allocator.alloc(u8, size);
        @memset(storage, 0);
        return .{
            .allocator = allocator,
            .storage = storage,
            .state = if (mapped_at_creation) .mapped else .unmapped,
            .mode = .write,
            .mapped_offset = 0,
            .mapped_size = if (mapped_at_creation) size else 0,
        };
    }

    pub fn deinit(self: *MappedBuffer) void {
        self.destroyed = true;
        self.state = .unmapped;
        self.allocator.free(self.storage);
        self.* = undefined;
    }

    pub fn mapAsync(self: *MappedBuffer, mode: MapMode, offset: usize, size: usize) TransferError!void {
        if (self.state != .unmapped) return error.AlreadyMapped;
        if (offset % 8 != 0 or size % 4 != 0) return error.UnalignedOffset;
        if (offset > self.storage.len or size > self.storage.len - offset) return error.OutOfBounds;
        self.mode = mode;
        self.mapped_offset = offset;
        self.mapped_size = size;
        self.state = .mapped;
    }

    pub fn getMappedRange(self: *MappedBuffer, offset: usize, size: usize) TransferError![]u8 {
        if (self.state != .mapped) return error.NotMapped;
        if (self.mode != .write) return error.InvalidMapMode;
        if (offset < self.mapped_offset or offset + size > self.mapped_offset + self.mapped_size) return error.OutOfBounds;
        return self.storage[offset .. offset + size];
    }

    pub fn getMappedRangeConst(self: *const MappedBuffer, offset: usize, size: usize) TransferError![]const u8 {
        if (self.state != .mapped) return error.NotMapped;
        if (offset < self.mapped_offset or offset + size > self.mapped_offset + self.mapped_size) return error.OutOfBounds;
        return self.storage[offset .. offset + size];
    }

    pub fn unmap(self: *MappedBuffer) TransferError!void {
        if (self.state == .unmapped) return error.NotMapped;
        self.state = .unmapped;
        self.mapped_offset = 0;
        self.mapped_size = 0;
    }
};

// ---------------------------------------------------------------- Budget-aware Suballocator & StagingBelt

pub const PoolKind = enum { persistent, transient };

pub const AllocatorReport = struct {
    total_allocated_bytes: u64 = 0,
    live_bytes: u64 = 0,
    peak_bytes: u64 = 0,
    allocation_count: u64 = 0,
    free_count: u64 = 0,
    chunk_count: u64 = 0,
    recycled_chunks: u64 = 0,
    failed_allocations: u64 = 0,
};

pub const SubAllocation = struct {
    block_id: u32,
    offset: u64,
    size: u64,
    pool: PoolKind,
};

/// Budget-aware free-list GPU memory suballocator separating persistent and
/// transient allocations, coalescing adjacent free blocks, and reporting live/peak stats.
pub const DeviceMemorySuballocator = struct {
    const FreeSpan = struct { offset: u64, size: u64 };
    const Block = struct {
        id: u32,
        pool: PoolKind,
        capacity: u64,
        free_spans: std.ArrayList(FreeSpan) = .empty,
    };

    allocator: std.mem.Allocator,
    block_size: u64,
    budget_bytes: u64,
    blocks: std.ArrayList(Block) = .empty,
    report: AllocatorReport = .{},

    pub fn init(allocator: std.mem.Allocator, block_size: u64, budget_bytes: u64) DeviceMemorySuballocator {
        return .{
            .allocator = allocator,
            .block_size = block_size,
            .budget_bytes = budget_bytes,
        };
    }

    pub fn deinit(self: *DeviceMemorySuballocator) void {
        for (self.blocks.items) |*b| b.free_spans.deinit(self.allocator);
        self.blocks.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn allocate(self: *DeviceMemorySuballocator, size: u64, alignment: u64, pool: PoolKind) TransferError!SubAllocation {
        if (size == 0) return error.ZeroExtent;
        const align_val = @max(alignment, 1);

        // Search existing blocks of matching pool kind.
        for (self.blocks.items) |*b| {
            if (b.pool != pool) continue;
            for (b.free_spans.items, 0..) |span, si| {
                const aligned = std.mem.alignForward(u64, span.offset, align_val);
                const pad = aligned - span.offset;
                if (pad + size <= span.size) {
                    const tail_off = aligned + size;
                    const tail_sz = span.offset + span.size - tail_off;
                    if (pad > 0) {
                        b.free_spans.items[si] = .{ .offset = span.offset, .size = pad };
                        if (tail_sz > 0) {
                            try b.free_spans.insert(self.allocator, si + 1, .{ .offset = tail_off, .size = tail_sz });
                        }
                    } else if (tail_sz > 0) {
                        b.free_spans.items[si] = .{ .offset = tail_off, .size = tail_sz };
                    } else {
                        _ = b.free_spans.orderedRemove(si);
                    }
                    self.report.live_bytes += size;
                    if (self.report.live_bytes > self.report.peak_bytes) self.report.peak_bytes = self.report.live_bytes;
                    self.report.allocation_count += 1;
                    return .{ .block_id = b.id, .offset = aligned, .size = size, .pool = pool };
                }
            }
        }

        // Allocate a new block within budget.
        const new_cap = @max(self.block_size, size + align_val);
        if (self.report.total_allocated_bytes + new_cap > self.budget_bytes) {
            self.report.failed_allocations += 1;
            return error.BudgetExceeded;
        }
        const bid: u32 = @intCast(self.blocks.items.len);
        var blk: Block = .{ .id = bid, .pool = pool, .capacity = new_cap };
        errdefer blk.free_spans.deinit(self.allocator);
        const aligned = std.mem.alignForward(u64, 0, align_val);
        if (aligned + size < new_cap) {
            try blk.free_spans.append(self.allocator, .{ .offset = aligned + size, .size = new_cap - (aligned + size) });
        }
        try self.blocks.append(self.allocator, blk);
        self.report.total_allocated_bytes += new_cap;
        self.report.chunk_count += 1;
        self.report.live_bytes += size;
        if (self.report.live_bytes > self.report.peak_bytes) self.report.peak_bytes = self.report.live_bytes;
        self.report.allocation_count += 1;
        return .{ .block_id = bid, .offset = aligned, .size = size, .pool = pool };
    }

    pub fn free(self: *DeviceMemorySuballocator, sub: SubAllocation) !void {
        if (sub.block_id >= self.blocks.items.len) return;
        const b = &self.blocks.items[sub.block_id];
        var insert_idx: usize = 0;
        while (insert_idx < b.free_spans.items.len and b.free_spans.items[insert_idx].offset < sub.offset) {
            insert_idx += 1;
        }
        try b.free_spans.insert(self.allocator, insert_idx, .{ .offset = sub.offset, .size = sub.size });
        // Coalesce with next span.
        if (insert_idx + 1 < b.free_spans.items.len) {
            const cur = b.free_spans.items[insert_idx];
            const nxt = b.free_spans.items[insert_idx + 1];
            if (cur.offset + cur.size == nxt.offset) {
                b.free_spans.items[insert_idx].size += nxt.size;
                _ = b.free_spans.orderedRemove(insert_idx + 1);
            }
        }
        // Coalesce with previous span.
        if (insert_idx > 0) {
            const prev = b.free_spans.items[insert_idx - 1];
            const cur = b.free_spans.items[insert_idx];
            if (prev.offset + prev.size == cur.offset) {
                b.free_spans.items[insert_idx - 1].size += cur.size;
                _ = b.free_spans.orderedRemove(insert_idx);
            }
        }
        self.report.live_bytes -|= sub.size;
        self.report.free_count += 1;
    }

    pub fn stats(self: *const DeviceMemorySuballocator) AllocatorReport {
        return self.report;
    }
};

/// Chunked CPU-to-GPU upload StagingBelt with explicit `finish()` / `recall()`
/// recycling across frames, matching `wgpu::util::StagingBelt`.
pub const StagingBelt = struct {
    const Chunk = struct {
        data: []u8,
        offset: usize = 0,
    };

    allocator: std.mem.Allocator,
    chunk_size: usize,
    active: std.ArrayList(Chunk) = .empty,
    in_flight: std.ArrayList(Chunk) = .empty,
    free_chunks: std.ArrayList(Chunk) = .empty,
    report: AllocatorReport = .{},

    pub fn init(allocator: std.mem.Allocator, chunk_size: usize) StagingBelt {
        return .{ .allocator = allocator, .chunk_size = @max(chunk_size, 256) };
    }

    pub fn deinit(self: *StagingBelt) void {
        for (self.active.items) |ch| self.allocator.free(ch.data);
        for (self.in_flight.items) |ch| self.allocator.free(ch.data);
        for (self.free_chunks.items) |ch| self.allocator.free(ch.data);
        self.active.deinit(self.allocator);
        self.in_flight.deinit(self.allocator);
        self.free_chunks.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn writeSlice(self: *StagingBelt, size: usize, alignment: usize) ![]u8 {
        const align_val = @max(alignment, 4);
        for (self.active.items) |*ch| {
            const off = std.mem.alignForward(usize, ch.offset, align_val);
            if (off + size <= ch.data.len) {
                ch.offset = off + size;
                self.report.live_bytes += size;
                if (self.report.live_bytes > self.report.peak_bytes) self.report.peak_bytes = self.report.live_bytes;
                self.report.allocation_count += 1;
                return ch.data[off .. off + size];
            }
        }
        // Try recycling a free chunk large enough.
        for (self.free_chunks.items, 0..) |ch, i| {
            if (ch.data.len >= size) {
                var recycled = self.free_chunks.swapRemove(i);
                recycled.offset = size;
                try self.active.append(self.allocator, recycled);
                self.report.recycled_chunks += 1;
                self.report.live_bytes += size;
                if (self.report.live_bytes > self.report.peak_bytes) self.report.peak_bytes = self.report.live_bytes;
                self.report.allocation_count += 1;
                return recycled.data[0..size];
            }
        }
        // Allocate new chunk.
        const cap = @max(self.chunk_size, size);
        const buf = try self.allocator.alloc(u8, cap);
        errdefer self.allocator.free(buf);
        try self.active.append(self.allocator, .{ .data = buf, .offset = size });
        self.report.total_allocated_bytes += cap;
        self.report.chunk_count += 1;
        self.report.live_bytes += size;
        if (self.report.live_bytes > self.report.peak_bytes) self.report.peak_bytes = self.report.live_bytes;
        self.report.allocation_count += 1;
        return buf[0..size];
    }

    /// Seals all active chunks for submission.
    pub fn finish(self: *StagingBelt) !void {
        try self.in_flight.appendSlice(self.allocator, self.active.items);
        self.active.clearRetainingCapacity();
    }

    /// Recalls finished chunks back into the reusable free pool once GPU fence completes.
    pub fn recall(self: *StagingBelt) !void {
        for (self.in_flight.items) |*ch| ch.offset = 0;
        try self.free_chunks.appendSlice(self.allocator, self.in_flight.items);
        self.in_flight.clearRetainingCapacity();
        self.report.live_bytes = 0;
    }

    pub fn stats(self: *const StagingBelt) AllocatorReport {
        return self.report;
    }
};

// ---------------------------------------------------------------- tests

test "transfer validation covers compressed blocks, bounds, initialization tracking, mapping, suballocator, and StagingBelt" {
    const alloc = std.testing.allocator;

    // 1. Buffer-to-buffer validation.
    try validateBufferToBufferCopy(1024, 1024, 0, 256, 512);
    try std.testing.expectError(error.UnalignedOffset, validateBufferToBufferCopy(1024, 1024, 2, 0, 64));
    try std.testing.expectError(error.OutOfBounds, validateBufferToBufferCopy(1024, 1024, 768, 0, 512));

    // 2. Compressed BC7 4x4 block alignment & row pitch validation.
    try validateBufferTextureCopy(4096, 0, 256, 4, 16, 16, 1, 5, .bc7_rgba, 0, .{ 0, 0, 0 }, .{ 16, 16, 1 }, true);
    try std.testing.expectError(error.UnalignedBlockExtent, validateBufferTextureCopy(4096, 0, 256, 4, 16, 16, 1, 5, .bc7_rgba, 0, .{ 2, 0, 0 }, .{ 8, 8, 1 }, true));
    try std.testing.expectError(error.InvalidRowPitch, validateBufferTextureCopy(4096, 0, 64, 4, 16, 16, 1, 5, .bc7_rgba, 0, .{ 0, 0, 0 }, .{ 16, 16, 1 }, true));
    try validateTextureToTextureCopy(.rgba8, .rgba8, .{ 64, 64, 2 }, 7, 1, .{ 0, 0, 0 }, .{ 32, 32, 2 }, 6, 0, .{ 0, 0, 0 }, .{ 32, 32, 2 });
    try std.testing.expectError(error.FormatMismatch, validateTextureToTextureCopy(.rgba8, .bgra8, .{ 16, 16, 1 }, 1, 0, .{ 0, 0, 0 }, .{ 16, 16, 1 }, 1, 0, .{ 0, 0, 0 }, .{ 16, 16, 1 }));

    // 3. Lazy initialization range tracker splits and drains cleanly.
    var tracker = try BufferInitTracker.init(alloc, 1024, false);
    defer tracker.deinit();
    const r1 = try tracker.drainUninitialized(alloc, 256, 512);
    defer alloc.free(r1);
    try std.testing.expectEqual(@as(usize, 1), r1.len);
    try std.testing.expectEqual(@as(u64, 256), r1[0].start);
    try std.testing.expectEqual(@as(u64, 512), r1[0].end);
    const r2 = try tracker.drainUninitialized(alloc, 0, 1024);
    defer alloc.free(r2);
    try std.testing.expectEqual(@as(usize, 2), r2.len); // [0,256) and [512,1024)
    try std.testing.expect(tracker.isFullyInitialized());

    // 4. MappedBuffer enforces map state, alignment, mode, and unmap.
    var mb = try MappedBuffer.init(alloc, 256, true);
    defer mb.deinit();
    const slice = try mb.getMappedRange(0, 16);
    @memset(slice, 0xAB);
    try std.testing.expectError(error.AlreadyMapped, mb.mapAsync(.read, 0, 256));
    try mb.unmap();
    try std.testing.expectError(error.NotMapped, mb.getMappedRange(0, 16));
    try mb.mapAsync(.read, 0, 256);
    try std.testing.expectError(error.InvalidMapMode, mb.getMappedRange(0, 16));
    const ro = try mb.getMappedRangeConst(0, 16);
    try std.testing.expectEqual(@as(u8, 0xAB), ro[0]);
    try mb.unmap();

    // 5. DeviceMemorySuballocator coalesces and enforces budget.
    var suballoc = DeviceMemorySuballocator.init(alloc, 4096, 8192);
    defer suballoc.deinit();
    const a1 = try suballoc.allocate(1024, 256, .persistent);
    const a2 = try suballoc.allocate(1024, 256, .persistent);
    try suballoc.free(a1);
    try suballoc.free(a2);
    const a3 = try suballoc.allocate(2048, 256, .persistent); // fits into coalesced block 0
    try std.testing.expectEqual(@as(u32, 0), a3.block_id);
    _ = try suballoc.allocate(2048, 256, .transient); // gets block 1 (4096+4096 = 8192)
    try std.testing.expectError(error.BudgetExceeded, suballoc.allocate(8192, 256, .persistent));
    try std.testing.expectEqual(@as(u64, 1), suballoc.stats().failed_allocations);

    // 6. StagingBelt recycles chunks without growing memory after recall.
    var belt = StagingBelt.init(alloc, 1024);
    defer belt.deinit();
    const w1 = try belt.writeSlice(512, 16);
    @memset(w1, 1);
    try belt.finish();
    try belt.recall();
    const w2 = try belt.writeSlice(512, 16);
    @memset(w2, 2);
    try std.testing.expectEqual(@as(u64, 1), belt.stats().chunk_count);
    try std.testing.expectEqual(@as(u64, 1), belt.stats().recycled_chunks);
}
