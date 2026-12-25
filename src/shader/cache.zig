//! Deterministic shader compilation cache keyed by source, target,
//! compiler version, entry point, pipeline overrides, capabilities, and layout.
const std = @import("std");
const ir = @import("ir.zig");
const valid = @import("valid.zig");
const pass = @import("pass.zig");

pub const SourceLang = enum(u8) { wgsl, spirv, glsl };
pub const TargetLang = enum(u8) { spirv, wgsl, hlsl, msl, glsl_desktop, glsl_es, dot };

pub const CacheKey = struct {
    digest: [32]u8,

    pub fn compute(params: struct {
        source: []const u8,
        source_lang: SourceLang,
        target_lang: TargetLang,
        target_version: u32 = 0,
        compiler_version: u32 = ir.compiler_version,
        entry_point: ?[]const u8 = null,
        overrides: []const pass.OverrideValue = &.{},
        capabilities: valid.Capabilities = .default_core,
        layout_tag: u64 = 0,
    }) CacheKey {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(&.{ @intFromEnum(params.source_lang), @intFromEnum(params.target_lang) });
        h.update(std.mem.asBytes(&params.target_version));
        h.update(std.mem.asBytes(&params.compiler_version));
        const cap_bits: u64 = @bitCast(params.capabilities);
        h.update(std.mem.asBytes(&cap_bits));
        h.update(std.mem.asBytes(&params.layout_tag));
        if (params.entry_point) |ep| {
            const len: u32 = @intCast(ep.len);
            h.update(std.mem.asBytes(&len));
            h.update(ep);
        } else {
            const zero: u32 = 0;
            h.update(std.mem.asBytes(&zero));
        }
        for (params.overrides) |ov| {
            const klen: u32 = @intCast(ov.key.len);
            h.update(std.mem.asBytes(&klen));
            h.update(ov.key);
            const vbits: u64 = @bitCast(ov.value);
            h.update(std.mem.asBytes(&vbits));
        }
        const slen: u64 = params.source.len;
        h.update(std.mem.asBytes(&slen));
        h.update(params.source);
        var out: [32]u8 = undefined;
        h.final(&out);
        return .{ .digest = out };
    }
};

pub const ShaderCache = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    hits: u64 = 0,
    misses: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) ShaderCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ShaderCache) void {
        var it = self.entries.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn get(self: *ShaderCache, key: CacheKey) ?[]const u8 {
        if (self.entries.get(key.digest)) |val| {
            self.hits += 1;
            return val;
        }
        self.misses += 1;
        return null;
    }

    pub fn put(self: *ShaderCache, key: CacheKey, artifact: []const u8) !void {
        const copy = try self.allocator.dupe(u8, artifact);
        errdefer self.allocator.free(copy);
        if (try self.entries.fetchPut(self.allocator, key.digest, copy)) |old| {
            self.allocator.free(old.value);
        }
    }

    pub fn clear(self: *ShaderCache) void {
        var it = self.entries.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.entries.clearRetainingCapacity();
    }
};

test "ShaderCache invalidates on source, target, version, entry, overrides, capabilities, and layout changes" {
    const alloc = std.testing.allocator;
    var cache = ShaderCache.init(alloc);
    defer cache.deinit();

    const base = CacheKey.compute(.{
        .source = "@compute fn main() {}",
        .source_lang = .wgsl,
        .target_lang = .spirv,
        .entry_point = "main",
        .overrides = &.{.{ .key = "X", .value = 1.0 }},
        .capabilities = .default_core,
        .layout_tag = 42,
    });
    try cache.put(base, "spv-bytes");
    try std.testing.expectEqualStrings("spv-bytes", cache.get(base).?);

    // Every dimension must invalidate cleanly:
    const diff_target = CacheKey.compute(.{ .source = "@compute fn main() {}", .source_lang = .wgsl, .target_lang = .msl, .entry_point = "main", .overrides = &.{.{ .key = "X", .value = 1.0 }}, .capabilities = .default_core, .layout_tag = 42 });
    const diff_ver = CacheKey.compute(.{ .source = "@compute fn main() {}", .source_lang = .wgsl, .target_lang = .spirv, .compiler_version = ir.compiler_version + 1, .entry_point = "main", .overrides = &.{.{ .key = "X", .value = 1.0 }}, .capabilities = .default_core, .layout_tag = 42 });
    const diff_entry = CacheKey.compute(.{ .source = "@compute fn main() {}", .source_lang = .wgsl, .target_lang = .spirv, .entry_point = "other", .overrides = &.{.{ .key = "X", .value = 1.0 }}, .capabilities = .default_core, .layout_tag = 42 });
    const diff_ov = CacheKey.compute(.{ .source = "@compute fn main() {}", .source_lang = .wgsl, .target_lang = .spirv, .entry_point = "main", .overrides = &.{.{ .key = "X", .value = 2.0 }}, .capabilities = .default_core, .layout_tag = 42 });
    const diff_cap = CacheKey.compute(.{ .source = "@compute fn main() {}", .source_lang = .wgsl, .target_lang = .spirv, .entry_point = "main", .overrides = &.{.{ .key = "X", .value = 1.0 }}, .capabilities = .{ .shader_int64 = true }, .layout_tag = 42 });
    const diff_layout = CacheKey.compute(.{ .source = "@compute fn main() {}", .source_lang = .wgsl, .target_lang = .spirv, .entry_point = "main", .overrides = &.{.{ .key = "X", .value = 1.0 }}, .capabilities = .default_core, .layout_tag = 99 });

    for ([_]CacheKey{ diff_target, diff_ver, diff_entry, diff_ov, diff_cap, diff_layout }) |k| {
        try std.testing.expect(cache.get(k) == null);
    }
    try std.testing.expectEqual(@as(u64, 1), cache.hits);
    try std.testing.expectEqual(@as(u64, 6), cache.misses);
}
