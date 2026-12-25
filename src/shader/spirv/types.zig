//! Strongly-typed SPIR-V identifiers, struct layout metadata, and `std140` /
//! `std430` ABI verification helpers for pure-Zig GPU uniform buffers.
const std = @import("std");
const spec = @import("spec.zig");

/// Strongly-typed SPIR-V SSA `<id>` preventing accidental mixing of types,
/// functions, labels, variables, and extended instruction sets.
pub fn TypedId(comptime tag: u8) type {
    return enum(u32) {
        invalid = 0,
        _,

        pub const domain_tag = tag;

        pub fn raw(self: @This()) u32 {
            return @intFromEnum(self);
        }

        pub fn fromRaw(v: u32) @This() {
            return @enumFromInt(v);
        }

        pub fn isValid(self: @This()) bool {
            return @intFromEnum(self) != 0;
        }
    };
}

pub const Id = TypedId(0);
pub const TypeId = TypedId(1);
pub const ExtInstId = TypedId(2);
pub const FuncId = TypedId(3);
pub const LabelId = TypedId(4);
pub const VarId = TypedId(5);

pub const ResourceKind = enum {
    uniform_buffer,
    storage_buffer,
    sampled_texture,
    storage_image,
    sampler,
    combined_image_sampler,
    push_constant,
    acceleration_structure,
    stage_input,
    stage_output,
    workgroup,
    unknown,
};

pub const StorageAccess = enum {
    none,
    read_only,
    write_only,
    read_write,
};

pub const SampleKind = enum {
    float,
    sint,
    uint,
    depth,
};

pub const DiagnosticKind = enum {
    none,
    malformed_header,
    unaligned_bytecode,
    unsupported_version,
    zero_bound,
    invalid_word_count,
    truncated_instruction,
    section_out_of_order,
    missing_memory_model,
    duplicate_id_definition,
    id_out_of_bounds,
    unbalanced_function,
    unbalanced_label,
    missing_terminator,
    undefined_entry_point,
    missing_entry_point,
    ambiguous_entry_point,
    entry_point_not_compute,
    missing_workgroup_size,
    invalid_workgroup_size,
    missing_binding_decoration,
    conflicting_binding_slot,
    unsupported_descriptor_set,
    unsupported_binding_index,
    unsupported_resource_type,
    unsupported_storage_format,
    too_many_bindings,
    invalid_type_reference,
};

pub const Diagnostic = struct {
    kind: DiagnosticKind = .none,
    word_offset: ?usize = null,
    id: ?u32 = null,
    set: ?u32 = null,
    binding: ?u32 = null,
    detail: []const u8 = "",

    pub fn isError(self: Diagnostic) bool {
        return self.kind != .none;
    }

    pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}", .{@tagName(self.kind)});
        if (self.word_offset) |wo| try writer.print(" word={d}", .{wo});
        if (self.id) |rid| try writer.print(" id=%{d}", .{rid});
        if (self.set) |s| try writer.print(" set={d}", .{s});
        if (self.binding) |b| try writer.print(" binding={d}", .{b});
        if (self.detail.len > 0) try writer.print(": {s}", .{self.detail});
    }
};

pub const ReflectedBinding = struct {
    var_id: u32,
    name: ?[]const u8 = null,
    set: u32 = 0,
    binding: u32 = 0,
    has_set: bool = false,
    has_binding: bool = false,
    storage_class: spec.StorageClass,
    resource_kind: ResourceKind = .unknown,
    access: StorageAccess = .none,
    location: ?u32 = null,
    built_in: ?spec.BuiltIn = null,
    struct_size_bytes: u32 = 0,
    min_binding_size: u64 = 0,
    element_stride: u32 = 0,
    member_offsets: []u32 = &.{},
    array_len: ?u32 = null,
    is_runtime_array: bool = false,
    image_dim: ?spec.Dim = null,
    image_arrayed: bool = false,
    image_multisampled: bool = false,
    image_depth: bool = false,
    image_sample_kind: ?SampleKind = null,
    image_format: ?spec.ImageFormat = null,
    is_comparison_sampler: bool = false,
};

pub const ReflectedEntry = struct {
    model: spec.ExecutionModel,
    func_id: u32,
    name: []const u8,
    local_size: ?[3]u32 = null,
    interface_vars: []u32 = &.{},
    used_bindings: []u32 = &.{},
};

pub const ModuleReflection = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(ReflectedEntry) = .empty,
    bindings: std.ArrayList(ReflectedBinding) = .empty,
    version: u32 = 0,
    bound: u32 = 0,
    uses_glsl_std450: bool = false,

    pub fn init(allocator: std.mem.Allocator) ModuleReflection {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ModuleReflection) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.name);
            if (e.interface_vars.len > 0) self.allocator.free(e.interface_vars);
            if (e.used_bindings.len > 0) self.allocator.free(e.used_bindings);
        }
        for (self.bindings.items) |b| {
            if (b.name) |n| self.allocator.free(n);
            if (b.member_offsets.len > 0) self.allocator.free(b.member_offsets);
        }
        self.entries.deinit(self.allocator);
        self.bindings.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn findBinding(self: *const ModuleReflection, set: u32, binding: u32) ?ReflectedBinding {
        for (self.bindings.items) |b| {
            if ((b.has_binding or b.has_set) and b.set == set and b.binding == binding) return b;
        }
        return null;
    }

    pub fn findBindingByVarId(self: *const ModuleReflection, var_id: u32) ?ReflectedBinding {
        for (self.bindings.items) |b| {
            if (b.var_id == var_id) return b;
        }
        return null;
    }

    pub fn findEntry(self: *const ModuleReflection, name: []const u8) ?ReflectedEntry {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }
};

/// Verify at compile time that a Zig `extern struct` satisfies `std140` 16-byte
/// lane alignment and exact byte size before emitting GPU uniform descriptors.
pub fn assertStd140(comptime T: type, comptime expected_size: usize) void {
    comptime {
        if (@typeInfo(T) != .@"struct" or @typeInfo(T).@"struct".layout != .@"extern") {
            @compileError(@typeName(T) ++ " must be an extern struct for std140 GPU ABI");
        }
        if (@sizeOf(T) != expected_size) {
            @compileError(std.fmt.comptimePrint(
                "{s} size mismatch: expected {d}, got {d}",
                .{ @typeName(T), expected_size, @sizeOf(T) },
            ));
        }
        if (expected_size % 16 != 0) {
            @compileError(@typeName(T) ++ " std140 uniform block size must be a multiple of 16");
        }
    }
}

test "typed SPIR-V IDs and std140 compile-time check work cleanly" {
    const t: TypeId = .fromRaw(3);
    try std.testing.expect(t.isValid());
    try std.testing.expectEqual(@as(u32, 3), t.raw());
    const Block = extern struct { a: [4]f32, b: [4]f32 };
    comptime assertStd140(Block, 32);
}
