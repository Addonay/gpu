//! Multi-section pure-Zig SPIR-V 1.3 `ModuleBuilder`.
//! Emits instructions into separate logical section buffers and concatenates
//! them in the exact Khronos SPIR-V logical layout order on `finalize()`:
//!   Header -> Capabilities -> Extensions -> ExtInstImports -> MemoryModel ->
//!   EntryPoints -> ExecutionModes -> Debug -> Annotations ->
//!   Types/Constants/Globals -> Functions
//! Deduplicates common types, constants, and `GLSL.std.450` imports so emitted
//! bytecode is compact and valid with zero external shader compilers.
const std = @import("std");
const spec = @import("spec.zig");
const types = @import("types.zig");

pub const Section = struct {
    words: std.ArrayList(u32) = .empty,

    fn deinit(self: *Section, allocator: std.mem.Allocator) void {
        self.words.deinit(allocator);
    }

    fn emit(self: *Section, allocator: std.mem.Allocator, op: spec.Op, operands: []const u32) !void {
        const wc: u16 = @intCast(1 + operands.len);
        try self.words.append(allocator, spec.encodeOp(wc, op));
        try self.words.appendSlice(allocator, operands);
    }

    fn emitWithString(
        self: *Section,
        allocator: std.mem.Allocator,
        op: spec.Op,
        prefix: []const u32,
        text: []const u8,
        suffix: []const u32,
    ) !void {
        const str_words = spec.stringWordCount(text);
        const wc: u16 = @intCast(1 + prefix.len + str_words + suffix.len);
        try self.words.append(allocator, spec.encodeOp(wc, op));
        try self.words.appendSlice(allocator, prefix);
        try emitStringWords(&self.words, allocator, text);
        try self.words.appendSlice(allocator, suffix);
    }
};

fn emitStringWords(dst: *std.ArrayList(u32), allocator: std.mem.Allocator, text: []const u8) !void {
    const num_words = spec.stringWordCount(text);
    for (0..num_words) |wi| {
        var word: u32 = 0;
        for (0..4) |bi| {
            const idx = wi * 4 + bi;
            const byte: u8 = if (idx < text.len) text[idx] else 0;
            word |= @as(u32, byte) << @intCast(bi * 8);
        }
        try dst.append(allocator, word);
    }
}

pub const ModuleBuilder = struct {
    allocator: std.mem.Allocator,
    version: u32 = spec.version_1_3,
    next_id: u32 = 1,

    capabilities: Section = .{},
    extensions: Section = .{},
    ext_inst_imports: Section = .{},
    memory_model: Section = .{},
    entry_points: Section = .{},
    execution_modes: Section = .{},
    debug: Section = .{},
    annotations: Section = .{},
    types_globals: Section = .{},
    functions: Section = .{},

    cap_seen: std.AutoHashMapUnmanaged(u32, void) = .empty,
    type_void_id: ?types.TypeId = null,
    type_bool_id: ?types.TypeId = null,
    glsl_ext_id: ?types.ExtInstId = null,
    int_cache: std.AutoHashMapUnmanaged(u64, types.TypeId) = .empty,
    float_cache: std.AutoHashMapUnmanaged(u32, types.TypeId) = .empty,
    vec_cache: std.AutoHashMapUnmanaged(u64, types.TypeId) = .empty,
    ptr_cache: std.AutoHashMapUnmanaged(u64, types.TypeId) = .empty,
    const_f32_cache: std.AutoHashMapUnmanaged(u32, types.Id) = .empty,
    const_u32_cache: std.AutoHashMapUnmanaged(u32, types.Id) = .empty,
    const_i32_cache: std.AutoHashMapUnmanaged(i32, types.Id) = .empty,

    pub fn init(allocator: std.mem.Allocator) ModuleBuilder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ModuleBuilder) void {
        self.const_i32_cache.deinit(self.allocator);
        self.const_u32_cache.deinit(self.allocator);
        self.const_f32_cache.deinit(self.allocator);
        self.ptr_cache.deinit(self.allocator);
        self.vec_cache.deinit(self.allocator);
        self.float_cache.deinit(self.allocator);
        self.int_cache.deinit(self.allocator);
        self.cap_seen.deinit(self.allocator);

        self.functions.deinit(self.allocator);
        self.types_globals.deinit(self.allocator);
        self.annotations.deinit(self.allocator);
        self.debug.deinit(self.allocator);
        self.execution_modes.deinit(self.allocator);
        self.entry_points.deinit(self.allocator);
        self.memory_model.deinit(self.allocator);
        self.ext_inst_imports.deinit(self.allocator);
        self.extensions.deinit(self.allocator);
        self.capabilities.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn allocId(self: *ModuleBuilder) u32 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    pub fn addCapability(self: *ModuleBuilder, cap: spec.Capability) !void {
        const raw = @intFromEnum(cap);
        if (self.cap_seen.contains(raw)) return;
        try self.cap_seen.put(self.allocator, raw, {});
        try self.capabilities.emit(self.allocator, .capability, &.{raw});
    }

    pub fn setMemoryModel(self: *ModuleBuilder, addr: spec.AddressingModel, mem: spec.MemoryModel) !void {
        self.memory_model.words.clearRetainingCapacity();
        try self.memory_model.emit(self.allocator, .memory_model, &.{ @intFromEnum(addr), @intFromEnum(mem) });
    }

    pub fn importGlslStd450(self: *ModuleBuilder) !types.ExtInstId {
        if (self.glsl_ext_id) |existing| return existing;
        const id = types.ExtInstId.fromRaw(self.allocId());
        try self.ext_inst_imports.emitWithString(self.allocator, .ext_inst_import, &.{id.raw()}, "GLSL.std.450", &.{});
        self.glsl_ext_id = id;
        return id;
    }

    pub fn addEntryPoint(
        self: *ModuleBuilder,
        model: spec.ExecutionModel,
        func: types.FuncId,
        name: []const u8,
        interface_vars: []const types.VarId,
    ) !void {
        var suffix = try self.allocator.alloc(u32, interface_vars.len);
        defer self.allocator.free(suffix);
        for (interface_vars, 0..) |v, i| suffix[i] = v.raw();
        try self.entry_points.emitWithString(
            self.allocator,
            .entry_point,
            &.{ @intFromEnum(model), func.raw() },
            name,
            suffix,
        );
    }

    pub fn addExecutionMode(self: *ModuleBuilder, func: types.FuncId, mode: spec.ExecutionMode, literals: []const u32) !void {
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, func.raw());
        try ops.append(self.allocator, @intFromEnum(mode));
        try ops.appendSlice(self.allocator, literals);
        try self.execution_modes.emit(self.allocator, .execution_mode, ops.items);
    }

    pub fn nameId(self: *ModuleBuilder, id: u32, text: []const u8) !void {
        try self.debug.emitWithString(self.allocator, .name, &.{id}, text, &.{});
    }

    pub fn decorate(self: *ModuleBuilder, target: u32, dec: spec.Decoration, literals: []const u32) !void {
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, target);
        try ops.append(self.allocator, @intFromEnum(dec));
        try ops.appendSlice(self.allocator, literals);
        try self.annotations.emit(self.allocator, .decorate, ops.items);
    }

    pub fn memberDecorate(self: *ModuleBuilder, struct_type: types.TypeId, member: u32, dec: spec.Decoration, literals: []const u32) !void {
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, struct_type.raw());
        try ops.append(self.allocator, member);
        try ops.append(self.allocator, @intFromEnum(dec));
        try ops.appendSlice(self.allocator, literals);
        try self.annotations.emit(self.allocator, .member_decorate, ops.items);
    }

    // ---- Types ----

    pub fn typeVoid(self: *ModuleBuilder) !types.TypeId {
        if (self.type_void_id) |t| return t;
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_void, &.{id.raw()});
        self.type_void_id = id;
        return id;
    }

    pub fn typeBool(self: *ModuleBuilder) !types.TypeId {
        if (self.type_bool_id) |t| return t;
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_bool, &.{id.raw()});
        self.type_bool_id = id;
        return id;
    }

    pub fn typeInt(self: *ModuleBuilder, width: u32, signed: bool) !types.TypeId {
        const key = (@as(u64, width) << 1) | @intFromBool(signed);
        if (self.int_cache.get(key)) |t| return t;
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_int, &.{ id.raw(), width, @intFromBool(signed) });
        try self.int_cache.put(self.allocator, key, id);
        return id;
    }

    pub fn typeFloat(self: *ModuleBuilder, width: u32) !types.TypeId {
        if (self.float_cache.get(width)) |t| return t;
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_float, &.{ id.raw(), width });
        try self.float_cache.put(self.allocator, width, id);
        return id;
    }

    pub fn typeVector(self: *ModuleBuilder, elem: types.TypeId, count: u32) !types.TypeId {
        const key = (@as(u64, elem.raw()) << 8) | count;
        if (self.vec_cache.get(key)) |t| return t;
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_vector, &.{ id.raw(), elem.raw(), count });
        try self.vec_cache.put(self.allocator, key, id);
        return id;
    }

    pub fn typeMatrix(self: *ModuleBuilder, col_vec: types.TypeId, col_count: u32) !types.TypeId {
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_matrix, &.{ id.raw(), col_vec.raw(), col_count });
        return id;
    }

    pub fn typeImage2D(self: *ModuleBuilder, sampled_type: types.TypeId, format: spec.ImageFormat) !types.TypeId {
        const id = types.TypeId.fromRaw(self.allocId());
        // Dim=2D, Depth=0, Arrayed=0, MS=0, Sampled=1 (sampling), Format
        try self.types_globals.emit(self.allocator, .type_image, &.{
            id.raw(),
            sampled_type.raw(),
            @intFromEnum(spec.Dim.@"2d"),
            0,
            0,
            0,
            1,
            @intFromEnum(format),
        });
        return id;
    }

    pub fn typeSampler(self: *ModuleBuilder) !types.TypeId {
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_sampler, &.{id.raw()});
        return id;
    }

    pub fn typeSampledImage(self: *ModuleBuilder, image_type: types.TypeId) !types.TypeId {
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_sampled_image, &.{ id.raw(), image_type.raw() });
        return id;
    }

    pub fn typeStruct(self: *ModuleBuilder, members: []const types.TypeId) !types.TypeId {
        const id = types.TypeId.fromRaw(self.allocId());
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, id.raw());
        for (members) |m| try ops.append(self.allocator, m.raw());
        try self.types_globals.emit(self.allocator, .type_struct, ops.items);
        return id;
    }

    pub fn typeRuntimeArray(self: *ModuleBuilder, elem: types.TypeId) !types.TypeId {
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_runtime_array, &.{ id.raw(), elem.raw() });
        return id;
    }

    pub fn typeArray(self: *ModuleBuilder, elem: types.TypeId, len_const: types.Id) !types.TypeId {
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_array, &.{ id.raw(), elem.raw(), len_const.raw() });
        return id;
    }

    pub fn typePointer(self: *ModuleBuilder, storage: spec.StorageClass, inner: types.TypeId) !types.TypeId {
        const key = (@as(u64, @intFromEnum(storage)) << 32) | inner.raw();
        if (self.ptr_cache.get(key)) |t| return t;
        const id = types.TypeId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .type_pointer, &.{ id.raw(), @intFromEnum(storage), inner.raw() });
        try self.ptr_cache.put(self.allocator, key, id);
        return id;
    }

    pub fn typeFunction(self: *ModuleBuilder, ret_type: types.TypeId, params: []const types.TypeId) !types.TypeId {
        const id = types.TypeId.fromRaw(self.allocId());
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, id.raw());
        try ops.append(self.allocator, ret_type.raw());
        for (params) |p| try ops.append(self.allocator, p.raw());
        try self.types_globals.emit(self.allocator, .type_function, ops.items);
        return id;
    }

    // ---- Constants & Globals ----

    pub fn constF32(self: *ModuleBuilder, val: f32) !types.Id {
        const bits: u32 = @bitCast(val);
        if (self.const_f32_cache.get(bits)) |c| return c;
        const f32_t = try self.typeFloat(32);
        const id = types.Id.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .constant, &.{ f32_t.raw(), id.raw(), bits });
        try self.const_f32_cache.put(self.allocator, bits, id);
        return id;
    }

    pub fn constU32(self: *ModuleBuilder, val: u32) !types.Id {
        if (self.const_u32_cache.get(val)) |c| return c;
        const u32_t = try self.typeInt(32, false);
        const id = types.Id.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .constant, &.{ u32_t.raw(), id.raw(), val });
        try self.const_u32_cache.put(self.allocator, val, id);
        return id;
    }

    pub fn constI32(self: *ModuleBuilder, val: i32) !types.Id {
        if (self.const_i32_cache.get(val)) |c| return c;
        const i32_t = try self.typeInt(32, true);
        const id = types.Id.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .constant, &.{ i32_t.raw(), id.raw(), @bitCast(val) });
        try self.const_i32_cache.put(self.allocator, val, id);
        return id;
    }

    pub fn constComposite(self: *ModuleBuilder, comp_type: types.TypeId, elems: []const types.Id) !types.Id {
        const id = types.Id.fromRaw(self.allocId());
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, comp_type.raw());
        try ops.append(self.allocator, id.raw());
        for (elems) |e| try ops.append(self.allocator, e.raw());
        try self.types_globals.emit(self.allocator, .constant_composite, ops.items);
        return id;
    }

    pub fn globalVar(self: *ModuleBuilder, ptr_type: types.TypeId, storage: spec.StorageClass) !types.VarId {
        const id = types.VarId.fromRaw(self.allocId());
        try self.types_globals.emit(self.allocator, .variable, &.{ ptr_type.raw(), id.raw(), @intFromEnum(storage) });
        return id;
    }

    // ---- Function Emission ----

    pub fn beginFunction(self: *ModuleBuilder, ret_type: types.TypeId, fn_type: types.TypeId) !types.FuncId {
        const id = types.FuncId.fromRaw(self.allocId());
        try self.functions.emit(self.allocator, .function, &.{ ret_type.raw(), id.raw(), spec.FunctionControl.none, fn_type.raw() });
        return id;
    }

    pub fn label(self: *ModuleBuilder) !types.LabelId {
        const id = types.LabelId.fromRaw(self.allocId());
        try self.functions.emit(self.allocator, .label, &.{id.raw()});
        return id;
    }

    pub fn emitFn(self: *ModuleBuilder, op: spec.Op, operands: []const u32) !void {
        try self.functions.emit(self.allocator, op, operands);
    }

    pub fn emitResult(self: *ModuleBuilder, op: spec.Op, result_type: types.TypeId, args: []const u32) !types.Id {
        const id = types.Id.fromRaw(self.allocId());
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, result_type.raw());
        try ops.append(self.allocator, id.raw());
        try ops.appendSlice(self.allocator, args);
        try self.functions.emit(self.allocator, op, ops.items);
        return id;
    }

    pub fn load(self: *ModuleBuilder, result_type: types.TypeId, ptr: u32) !types.Id {
        return self.emitResult(.load, result_type, &.{ptr});
    }

    pub fn store(self: *ModuleBuilder, ptr: u32, val: u32) !void {
        try self.functions.emit(self.allocator, .store, &.{ ptr, val });
    }

    pub fn accessChain(self: *ModuleBuilder, ptr_type: types.TypeId, base: u32, indices: []const u32) !types.Id {
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, base);
        try ops.appendSlice(self.allocator, indices);
        return self.emitResult(.access_chain, ptr_type, ops.items);
    }

    pub fn compositeConstruct(self: *ModuleBuilder, result_type: types.TypeId, elems: []const u32) !types.Id {
        return self.emitResult(.composite_construct, result_type, elems);
    }

    pub fn compositeExtract(self: *ModuleBuilder, result_type: types.TypeId, composite: u32, index: u32) !types.Id {
        return self.emitResult(.composite_extract, result_type, &.{ composite, index });
    }

    pub fn vectorShuffle(self: *ModuleBuilder, result_type: types.TypeId, v1: u32, v2: u32, comps: []const u32) !types.Id {
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, v1);
        try ops.append(self.allocator, v2);
        try ops.appendSlice(self.allocator, comps);
        return self.emitResult(.vector_shuffle, result_type, ops.items);
    }

    pub fn extGlsl(self: *ModuleBuilder, result_type: types.TypeId, inst: spec.GlslStd450, args: []const u32) !types.Id {
        const ext = try self.importGlslStd450();
        var ops: std.ArrayList(u32) = .empty;
        defer ops.deinit(self.allocator);
        try ops.append(self.allocator, ext.raw());
        try ops.append(self.allocator, @intFromEnum(inst));
        try ops.appendSlice(self.allocator, args);
        return self.emitResult(.ext_inst, result_type, ops.items);
    }

    pub fn ret(self: *ModuleBuilder) !void {
        try self.functions.emit(self.allocator, .@"return", &.{});
    }

    pub fn endFunction(self: *ModuleBuilder) !void {
        try self.functions.emit(self.allocator, .function_end, &.{});
    }

    /// Concatenate header and all logical sections into a valid aligned SPIR-V
    /// word buffer owned by the caller.
    pub fn finalizeWords(self: *const ModuleBuilder, allocator: std.mem.Allocator) ![]u32 {
        const total = 5 +
            self.capabilities.words.items.len +
            self.extensions.words.items.len +
            self.ext_inst_imports.words.items.len +
            self.memory_model.words.items.len +
            self.entry_points.words.items.len +
            self.execution_modes.words.items.len +
            self.debug.words.items.len +
            self.annotations.words.items.len +
            self.types_globals.words.items.len +
            self.functions.words.items.len;

        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, total);

        out.appendAssumeCapacity(spec.magic_number);
        out.appendAssumeCapacity(self.version);
        out.appendAssumeCapacity(spec.generator_id_zer0);
        out.appendAssumeCapacity(self.next_id);
        out.appendAssumeCapacity(0);

        inline for (.{
            self.capabilities,
            self.extensions,
            self.ext_inst_imports,
            self.memory_model,
            self.entry_points,
            self.execution_modes,
            self.debug,
            self.annotations,
            self.types_globals,
            self.functions,
        }) |sec| {
            out.appendSliceAssumeCapacity(sec.words.items);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Finalize directly into little-endian bytes aligned for `gpu.ShaderFunction`.
    pub fn finalizeBytes(self: *const ModuleBuilder, allocator: std.mem.Allocator) ![]align(4) u8 {
        const words = try self.finalizeWords(allocator);
        errdefer allocator.free(words);
        const bytes = try allocator.alignedAlloc(u8, .@"4", words.len * 4);
        @memcpy(bytes, std.mem.sliceAsBytes(words));
        allocator.free(words);
        return bytes;
    }
};

test "module builder emits valid ordered SPIR-V header and deduplicates types" {
    var mb = ModuleBuilder.init(std.testing.allocator);
    defer mb.deinit();
    try mb.addCapability(.shader);
    try mb.addCapability(.shader); // deduped
    try mb.setMemoryModel(.logical, .glsl450);

    const f1 = try mb.typeFloat(32);
    const f2 = try mb.typeFloat(32);
    try std.testing.expectEqual(f1, f2);
    const v4 = try mb.typeVector(f1, 4);
    try std.testing.expect(v4.isValid());

    const words = try mb.finalizeWords(std.testing.allocator);
    defer std.testing.allocator.free(words);
    try std.testing.expectEqual(spec.magic_number, words[0]);
    try std.testing.expectEqual(spec.version_1_3, words[1]);
    try std.testing.expectEqual(mb.next_id, words[3]);
}
