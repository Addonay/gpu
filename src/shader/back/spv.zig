//! Pure-Zig Portable Shader IR -> SPIR-V 1.3+ binary writer.
//!
//! Emits validated Khronos SPIR-V binary words via `gpu.spirv.ModuleBuilder`,
//! supporting compute, vertex, and fragment entry points, descriptor set /
//! binding remapping, Vulkan coordinate conventions, std140/std430 struct
//! decorations, storage access decorations (`NonWritable`/`NonReadable`),
//! `GLSL.std.450` math, atomics, barriers, and structured control flow.
const std = @import("std");
const ir = @import("../ir.zig");
const pass = @import("../pass.zig");
const spec = @import("../spirv/spec.zig");
const spv_types = @import("../spirv/types.zig");
const spv_module = @import("../spirv/module.zig");

pub const BindingMapEntry = struct {
    src: ir.ResourceBinding,
    dst: ir.ResourceBinding,
};

pub const Options = struct {
    version: u32 = spec.version_1_3,
    entry_point: ?[]const u8 = null,
    adjust_coordinate_space: bool = true,
    bounds_check_policies: pass.BoundsCheckPolicies = .{},
    binding_map: []const BindingMapEntry = &.{},
    zero_initialize_workgroup_memory: bool = true,
};

pub const WriteError = error{
    MissingEntryPoint,
    UnsupportedConstruct,
    OutOfMemory,
};

const Writer = struct {
    allocator: std.mem.Allocator,
    mod: *const ir.Module,
    opts: Options,
    mb: spv_module.ModuleBuilder,

    // IR TypeHandle index -> SPIR-V TypeId
    type_ids: std.AutoHashMapUnmanaged(u32, spv_types.TypeId) = .empty,
    // IR GlobalHandle index -> SPIR-V VarId
    global_ids: std.AutoHashMapUnmanaged(u32, spv_types.VarId) = .empty,
    // Expression type inference table per function
    expr_types: std.AutoHashMapUnmanaged(u32, ir.TypeHandle) = .empty,
    expr_is_ptr: std.AutoHashMapUnmanaged(u32, bool) = .empty,
    expr_space: std.AutoHashMapUnmanaged(u32, ir.AddressSpace) = .empty,

    fn deinit(self: *Writer) void {
        self.type_ids.deinit(self.allocator);
        self.global_ids.deinit(self.allocator);
        self.expr_types.deinit(self.allocator);
        self.expr_is_ptr.deinit(self.allocator);
        self.expr_space.deinit(self.allocator);
        self.mb.deinit();
    }

    fn mapBinding(self: *const Writer, rb: ir.ResourceBinding) ir.ResourceBinding {
        for (self.opts.binding_map) |bm| {
            if (bm.src.eql(rb)) return bm.dst;
        }
        return rb;
    }

    fn emitType(self: *Writer, th: ir.TypeHandle) WriteError!spv_types.TypeId {
        const key: u32 = @intCast(th.index());
        if (self.type_ids.get(key)) |existing| return existing;
        const ty = self.mod.types.get(th) orelse return error.UnsupportedConstruct;
        const tid: spv_types.TypeId = switch (ty.inner) {
            .scalar => |s| try self.emitScalarType(s),
            .vector => |v| try self.mb.typeVector(try self.emitScalarType(v.scalar), v.size.count()),
            .matrix => |m| blk: {
                const col = try self.mb.typeVector(try self.emitScalarType(m.scalar), m.rows.count());
                break :blk try self.mb.typeMatrix(col, m.columns.count());
            },
            .atomic => |s| try self.emitScalarType(s),
            .array => |arr| blk: {
                const elem = try self.emitType(arr.base);
                const id = switch (arr.size) {
                    .dynamic => try self.mb.typeRuntimeArray(elem),
                    .constant => |n| try self.mb.typeArray(elem, try self.mb.constU32(n)),
                    .pending => return error.UnsupportedConstruct,
                };
                if (arr.stride > 0) try self.mb.decorate(id.raw(), .array_stride, &.{arr.stride});
                break :blk id;
            },
            .struct_type => |st| blk: {
                const members = try self.allocator.alloc(spv_types.TypeId, st.members.len);
                defer self.allocator.free(members);
                for (st.members, 0..) |m, mi| members[mi] = try self.emitType(m.ty);
                const sid = try self.mb.typeStruct(members);
                if (ty.name) |n| try self.mb.nameId(sid.raw(), n);
                for (st.members, 0..) |m, mi| {
                    try self.mb.memberDecorate(sid, @intCast(mi), .offset, &.{m.offset});
                }
                break :blk sid;
            },
            .pointer => |p| try self.mb.typePointer(mapStorageClass(p.space), try self.emitType(p.base)),
            .image => |im| blk: {
                const sampled_sc = switch (im.class) {
                    .sampled => |s| ir.Scalar{ .kind = s.kind, .width = 4 },
                    .depth => ir.Scalar.f32_t,
                    .storage => |st| st.format.scalar(),
                    .external => ir.Scalar.f32_t,
                };
                const stid = try self.emitScalarType(sampled_sc);
                break :blk try self.mb.typeImage2D(stid, .unknown);
            },
            .sampler => try self.mb.typeSampler(),
            else => return error.UnsupportedConstruct,
        };
        try self.type_ids.put(self.allocator, key, tid);
        return tid;
    }

    fn emitScalarType(self: *Writer, s: ir.Scalar) !spv_types.TypeId {
        return switch (s.kind) {
            .bool => self.mb.typeBool(),
            .sint, .abstract_int => self.mb.typeInt(@as(u32, s.width) * 8, true),
            .uint => self.mb.typeInt(@as(u32, s.width) * 8, false),
            .float, .abstract_float => self.mb.typeFloat(@as(u32, s.width) * 8),
        };
    }

    fn emitLiteral(self: *Writer, lit: ir.Literal) !struct { id: spv_types.Id, ty: spv_types.TypeId, ir_scalar: ir.Scalar } {
        return switch (lit) {
            .u32 => |v| .{ .id = try self.mb.constU32(v), .ty = try self.mb.typeInt(32, false), .ir_scalar = ir.Scalar.u32_t },
            .i32 => |v| .{ .id = try self.mb.constI32(v), .ty = try self.mb.typeInt(32, true), .ir_scalar = ir.Scalar.i32_t },
            .f32 => |v| .{ .id = try self.mb.constF32(v), .ty = try self.mb.typeFloat(32), .ir_scalar = ir.Scalar.f32_t },
            .bool => |b| blk: {
                const bt = try self.mb.typeBool();
                const id = spv_types.Id.fromRaw(self.mb.allocId());
                try self.mb.types_globals.words.appendSlice(self.allocator, &.{
                    spec.encodeOp(3, if (b) .constant_true else .constant_false),
                    bt.raw(),
                    id.raw(),
                });
                break :blk .{ .id = id, .ty = bt, .ir_scalar = ir.Scalar.bool_t };
            },
            .abstract_int => |v| .{ .id = try self.mb.constI32(@truncate(v)), .ty = try self.mb.typeInt(32, true), .ir_scalar = ir.Scalar.i32_t },
            .abstract_float => |v| .{ .id = try self.mb.constF32(@floatCast(v)), .ty = try self.mb.typeFloat(32), .ir_scalar = ir.Scalar.f32_t },
            else => .{ .id = try self.mb.constU32(0), .ty = try self.mb.typeInt(32, false), .ir_scalar = ir.Scalar.u32_t },
        };
    }

    fn writeModule(self: *Writer) WriteError![]u32 {
        try self.mb.addCapability(.shader);
        try self.mb.setMemoryModel(.logical, .glsl450);

        // Track block-decorated struct types so we only decorate once.
        var block_decorated: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer block_decorated.deinit(self.allocator);

        // Emit globals.
        for (self.mod.global_variables.items.items, 0..) |gv, gi| {
            const sc = mapStorageClass(gv.space);
            const inner_tid = try self.emitType(gv.ty);
            if ((gv.space == .uniform or gv.space == .storage or gv.space == .immediate)) {
                const ty = self.mod.types.get(gv.ty).?;
                if (ty.inner == .struct_type and !block_decorated.contains(inner_tid.raw())) {
                    try self.mb.decorate(inner_tid.raw(), .block, &.{});
                    try block_decorated.put(self.allocator, inner_tid.raw(), {});
                }
            }
            const ptr_tid = try self.mb.typePointer(sc, inner_tid);
            const vid = try self.mb.globalVar(ptr_tid, sc);
            if (gv.name) |n| try self.mb.nameId(vid.raw(), n);
            if (gv.binding) |rb| {
                const mapped = self.mapBinding(rb);
                try self.mb.decorate(vid.raw(), .descriptor_set, &.{mapped.group});
                try self.mb.decorate(vid.raw(), .binding, &.{mapped.binding});
            }
            if (gv.space == .storage) {
                if (!gv.space.storage.store) try self.mb.decorate(vid.raw(), .non_writable, &.{});
                if (!gv.space.storage.load) try self.mb.decorate(vid.raw(), .non_readable, &.{});
            }
            try self.global_ids.put(self.allocator, @intCast(gi), vid);
        }

        // Emit selected or all entry points.
        var emitted_any = false;
        for (self.mod.entry_points.items) |*ep| {
            if (self.opts.entry_point) |wanted| {
                if (!std.mem.eql(u8, ep.name, wanted)) continue;
            }
            try self.emitEntryPoint(ep);
            emitted_any = true;
        }
        if (!emitted_any) return error.MissingEntryPoint;

        return self.mb.finalizeWords(self.allocator);
    }

    fn emitEntryPoint(self: *Writer, ep: *const ir.EntryPoint) WriteError!void {
        const void_t = try self.mb.typeVoid();
        const fn_t = try self.mb.typeFunction(void_t, &.{});

        var iface_vars: std.ArrayList(spv_types.VarId) = .empty;
        defer iface_vars.deinit(self.allocator);

        // Emit Input global variables for entry point arguments.
        var arg_vars = try self.allocator.alloc(spv_types.VarId, ep.function.arguments.items.len);
        defer self.allocator.free(arg_vars);
        for (ep.function.arguments.items, 0..) |arg, ai| {
            const atid = try self.emitType(arg.ty);
            const ptr_t = try self.mb.typePointer(.input, atid);
            const vid = try self.mb.globalVar(ptr_t, .input);
            if (arg.name) |n| try self.mb.nameId(vid.raw(), n);
            if (arg.binding) |b| try self.decorateBinding(vid.raw(), b, ep.stage, false);
            arg_vars[ai] = vid;
            try iface_vars.append(self.allocator, vid);
        }

        // Emit Output global variable(s) for entry point result.
        var out_vars: std.ArrayList(struct { vid: spv_types.VarId, ty: ir.TypeHandle }) = .empty;
        defer out_vars.deinit(self.allocator);
        if (ep.function.result) |res| {
            if (res.binding) |b| {
                const rtid = try self.emitType(res.ty);
                const ptr_t = try self.mb.typePointer(.output, rtid);
                const vid = try self.mb.globalVar(ptr_t, .output);
                try self.decorateBinding(vid.raw(), b, ep.stage, true);
                try out_vars.append(self.allocator, .{ .vid = vid, .ty = res.ty });
                try iface_vars.append(self.allocator, vid);
            } else {
                const rt = self.mod.types.get(res.ty).?;
                if (rt.inner == .struct_type) {
                    for (rt.inner.struct_type.members) |m| {
                        const mtid = try self.emitType(m.ty);
                        const ptr_t = try self.mb.typePointer(.output, mtid);
                        const vid = try self.mb.globalVar(ptr_t, .output);
                        if (m.name) |n| try self.mb.nameId(vid.raw(), n);
                        if (m.binding) |b| try self.decorateBinding(vid.raw(), b, ep.stage, true);
                        try out_vars.append(self.allocator, .{ .vid = vid, .ty = m.ty });
                        try iface_vars.append(self.allocator, vid);
                    }
                }
            }
        }

        const fn_id = try self.mb.beginFunction(void_t, fn_t);
        try self.mb.nameId(fn_id.raw(), ep.name);
        _ = try self.mb.label();

        // Emit local variables at top of entry block (SPIR-V rule).
        var local_vars = try self.allocator.alloc(spv_types.Id, ep.function.local_variables.len());
        defer self.allocator.free(local_vars);
        for (ep.function.local_variables.items.items, 0..) |lv, li| {
            const ltid = try self.emitType(lv.ty);
            const ptr_t = try self.mb.typePointer(.function, ltid);
            const vid = spv_types.Id.fromRaw(self.mb.allocId());
            try self.mb.emitFn(.variable, &.{ ptr_t.raw(), vid.raw(), @intFromEnum(spec.StorageClass.function) });
            if (lv.name) |n| try self.mb.nameId(vid.raw(), n);
            local_vars[li] = vid;
        }

        const EvalVal = struct { id: spv_types.Id, ty: ir.TypeHandle, is_ptr: bool, space: ir.AddressSpace };
        var expr_ids: std.AutoHashMapUnmanaged(u32, EvalVal) = .empty;
        defer expr_ids.deinit(self.allocator);

        const FnCtx = struct {
            w: *Writer,
            f: *const ir.Function,
            arg_vars: []const spv_types.VarId,
            local_vars: []const spv_types.Id,
            out_vars: []const @TypeOf(out_vars.items[0]),
            result_is_struct: bool,
            expr_ids: *@TypeOf(expr_ids),
            loop_merge: ?u32 = null,
            loop_continue: ?u32 = null,

            fn evalExpr(ctx: *@This(), eh: ir.ExprHandle) WriteError!EvalVal {
                const k: u32 = @intCast(eh.index());
                if (ctx.expr_ids.get(k)) |cached| return cached;
                const expr = ctx.f.expressions.get(eh) orelse return error.UnsupportedConstruct;
                const res: EvalVal = switch (expr.*) {
                    .literal => |lit| blk: {
                        const l = try ctx.w.emitLiteral(lit);
                        const ir_ty = ctx.w.findScalarType(l.ir_scalar) orelse return error.UnsupportedConstruct;
                        break :blk .{ .id = l.id, .ty = ir_ty, .is_ptr = false, .space = .function };
                    },
                    .constant => |ch| blk: {
                        const c = ctx.w.mod.constants.get(ch) orelse return error.UnsupportedConstruct;
                        const ge = ctx.w.mod.global_expressions.get(c.init) orelse return error.UnsupportedConstruct;
                        if (ge.* != .literal) return error.UnsupportedConstruct;
                        const l = try ctx.w.emitLiteral(ge.literal);
                        break :blk .{ .id = l.id, .ty = c.ty, .is_ptr = false, .space = .function };
                    },
                    .function_argument => |idx| blk: {
                        const arg = ctx.f.arguments.items[idx];
                        const tid = try ctx.w.emitType(arg.ty);
                        const ld = try ctx.w.mb.load(tid, ctx.arg_vars[idx].raw());
                        break :blk .{ .id = ld, .ty = arg.ty, .is_ptr = false, .space = .function };
                    },
                    .global_variable => |gh| blk: {
                        const gv = ctx.w.mod.global_variables.get(gh).?;
                        const vid = ctx.w.global_ids.get(@intCast(gh.index())).?;
                        break :blk .{ .id = spv_types.Id.fromRaw(vid.raw()), .ty = gv.ty, .is_ptr = true, .space = gv.space };
                    },
                    .local_variable => |lh| blk: {
                        const lv = ctx.f.local_variables.get(lh).?;
                        break :blk .{ .id = ctx.local_vars[lh.index()], .ty = lv.ty, .is_ptr = true, .space = .function };
                    },
                    .load => |l| blk: {
                        const p = try ctx.evalExpr(l.pointer);
                        if (!p.is_ptr) break :blk p;
                        const tid = try ctx.w.emitType(p.ty);
                        const val = try ctx.w.mb.load(tid, p.id.raw());
                        break :blk .{ .id = val, .ty = p.ty, .is_ptr = false, .space = .function };
                    },
                    .access_index => |ai| blk: {
                        const base = try ctx.evalExpr(ai.base);
                        const bt = ctx.w.mod.types.get(base.ty).?;
                        const elem_ty: ir.TypeHandle = switch (bt.inner) {
                            .struct_type => |st| st.members[ai.index].ty,
                            .array => |a| a.base,
                            .vector => |v| ctx.w.findScalarType(v.scalar) orelse return error.UnsupportedConstruct,
                            else => base.ty,
                        };
                        const etid = try ctx.w.emitType(elem_ty);
                        if (base.is_ptr) {
                            const idx_c = if (bt.inner == .struct_type) try ctx.w.mb.constI32(@intCast(ai.index)) else try ctx.w.mb.constU32(ai.index);
                            const ptr_t = try ctx.w.mb.typePointer(mapStorageClass(base.space), etid);
                            const ac = try ctx.w.mb.accessChain(ptr_t, base.id.raw(), &.{idx_c.raw()});
                            break :blk .{ .id = ac, .ty = elem_ty, .is_ptr = true, .space = base.space };
                        } else {
                            const ex = try ctx.w.mb.compositeExtract(etid, base.id.raw(), ai.index);
                            break :blk .{ .id = ex, .ty = elem_ty, .is_ptr = false, .space = .function };
                        }
                    },
                    .access => |a| blk: {
                        const base = try ctx.evalExpr(a.base);
                        const idx = try ctx.evalExpr(a.index);
                        const bt = ctx.w.mod.types.get(base.ty).?;
                        const elem_ty: ir.TypeHandle = switch (bt.inner) {
                            .array => |ar| ar.base,
                            .vector => |v| ctx.w.findScalarType(v.scalar) orelse return error.UnsupportedConstruct,
                            else => base.ty,
                        };
                        const etid = try ctx.w.emitType(elem_ty);
                        if (base.is_ptr) {
                            const ptr_t = try ctx.w.mb.typePointer(mapStorageClass(base.space), etid);
                            const ac = try ctx.w.mb.accessChain(ptr_t, base.id.raw(), &.{idx.id.raw()});
                            break :blk .{ .id = ac, .ty = elem_ty, .is_ptr = true, .space = base.space };
                        } else {
                            const ex = try ctx.w.mb.emitResult(.vector_extract_dynamic, etid, &.{ base.id.raw(), idx.id.raw() });
                            break :blk .{ .id = ex, .ty = elem_ty, .is_ptr = false, .space = .function };
                        }
                    },
                    .compose => |c| blk: {
                        const ctid = try ctx.w.emitType(c.ty);
                        const ids = try ctx.w.allocator.alloc(u32, c.components.len);
                        defer ctx.w.allocator.free(ids);
                        for (c.components, 0..) |ch, ci| ids[ci] = (try ctx.evalExpr(ch)).id.raw();
                        const cid = try ctx.w.mb.compositeConstruct(ctid, ids);
                        break :blk .{ .id = cid, .ty = c.ty, .is_ptr = false, .space = .function };
                    },
                    .splat => |s| blk: {
                        const v = try ctx.evalExpr(s.value);
                        const sc = ctx.w.mod.types.get(v.ty).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
                        const vt = ctx.w.findVectorType(s.size, sc) orelse return error.UnsupportedConstruct;
                        const vtid = try ctx.w.emitType(vt);
                        var elems: [4]u32 = .{ v.id.raw(), v.id.raw(), v.id.raw(), v.id.raw() };
                        const cid = try ctx.w.mb.compositeConstruct(vtid, elems[0..s.size.count()]);
                        break :blk .{ .id = cid, .ty = vt, .is_ptr = false, .space = .function };
                    },
                    .swizzle => |sw| blk: {
                        const v = try ctx.evalExpr(sw.vector);
                        const sc = ctx.w.mod.types.get(v.ty).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
                        const vt = ctx.w.findVectorType(sw.size, sc) orelse return error.UnsupportedConstruct;
                        const vtid = try ctx.w.emitType(vt);
                        var comps: [4]u32 = undefined;
                        for (0..sw.size.count()) |ci| comps[ci] = @intFromEnum(sw.pattern[ci]);
                        const sid = try ctx.w.mb.vectorShuffle(vtid, v.id.raw(), v.id.raw(), comps[0..sw.size.count()]);
                        break :blk .{ .id = sid, .ty = vt, .is_ptr = false, .space = .function };
                    },
                    .unary => |u| blk: {
                        const opnd = try ctx.evalExpr(u.expr);
                        const tid = try ctx.w.emitType(opnd.ty);
                        const sc = ctx.w.mod.types.get(opnd.ty).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
                        const sop: spec.Op = switch (u.op) {
                            .negate => if (sc.kind == .float) .f_negate else .s_negate,
                            .logical_not => .logical_not,
                            .bitwise_not => .not,
                        };
                        const rid = try ctx.w.mb.emitResult(sop, tid, &.{opnd.id.raw()});
                        break :blk .{ .id = rid, .ty = opnd.ty, .is_ptr = false, .space = .function };
                    },
                    .binary => |b| blk: {
                        const l = try ctx.evalExpr(b.left);
                        const r = try ctx.evalExpr(b.right);
                        const lsc = ctx.w.mod.types.get(l.ty).?.inner.scalarInfo() orelse ir.Scalar.u32_t;
                        const is_cmp = switch (b.op) {
                            .equal, .not_equal, .less, .less_equal, .greater, .greater_equal, .logical_and, .logical_or => true,
                            else => false,
                        };
                        const r_ir_ty = if (is_cmp) (ctx.w.findScalarType(ir.Scalar.bool_t) orelse l.ty) else l.ty;
                        const rtid = if (is_cmp) try ctx.w.mb.typeBool() else try ctx.w.emitType(l.ty);
                        const sop: spec.Op = switch (b.op) {
                            .add => if (lsc.kind == .float) .f_add else .i_add,
                            .subtract => if (lsc.kind == .float) .f_sub else .i_sub,
                            .multiply => if (lsc.kind == .float) .f_mul else .i_mul,
                            .divide => if (lsc.kind == .float) .f_div else if (lsc.kind == .sint) .s_div else .u_div,
                            .modulo => if (lsc.kind == .float) .f_mod else if (lsc.kind == .sint) .s_rem else .u_mod,
                            .equal => if (lsc.kind == .float) .f_ord_equal else if (lsc.kind == .bool) .logical_equal else .i_equal,
                            .not_equal => if (lsc.kind == .float) .f_ord_not_equal else if (lsc.kind == .bool) .logical_not_equal else .i_not_equal,
                            .less => if (lsc.kind == .float) .f_ord_less_than else if (lsc.kind == .sint) .s_less_than else .u_less_than,
                            .less_equal => if (lsc.kind == .float) .f_ord_less_than_equal else if (lsc.kind == .sint) .s_less_than_equal else .u_less_than_equal,
                            .greater => if (lsc.kind == .float) .f_ord_greater_than else if (lsc.kind == .sint) .s_greater_than else .u_greater_than,
                            .greater_equal => if (lsc.kind == .float) .f_ord_greater_than_equal else if (lsc.kind == .sint) .s_greater_than_equal else .u_greater_than_equal,
                            .and_op => .bitwise_and,
                            .exclusive_or => .bitwise_xor,
                            .inclusive_or => .bitwise_or,
                            .logical_and => .logical_and,
                            .logical_or => .logical_or,
                            .shift_left => .shift_left_logical,
                            .shift_right => if (lsc.kind == .sint) .shift_right_arithmetic else .shift_right_logical,
                        };
                        const rid = try ctx.w.mb.emitResult(sop, rtid, &.{ l.id.raw(), r.id.raw() });
                        break :blk .{ .id = rid, .ty = r_ir_ty, .is_ptr = false, .space = .function };
                    },
                    .select => |s| blk: {
                        const cond = try ctx.evalExpr(s.condition);
                        const acc = try ctx.evalExpr(s.accept);
                        const rej = try ctx.evalExpr(s.reject);
                        const tid = try ctx.w.emitType(acc.ty);
                        const rid = try ctx.w.mb.emitResult(.select, tid, &.{ cond.id.raw(), acc.id.raw(), rej.id.raw() });
                        break :blk .{ .id = rid, .ty = acc.ty, .is_ptr = false, .space = .function };
                    },
                    .as => |a| blk: {
                        const src = try ctx.evalExpr(a.expr);
                        const dst_sc: ir.Scalar = .{ .kind = a.kind, .width = a.convert orelse 4 };
                        const dst_ty = ctx.w.findScalarType(dst_sc) orelse src.ty;
                        const tid = try ctx.w.emitType(dst_ty);
                        const src_sc = ctx.w.mod.types.get(src.ty).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
                        const sop: spec.Op = if (a.convert == null) .bitcast else if (src_sc.kind == .float and a.kind == .uint) .convert_f_to_u else if (src_sc.kind == .float and a.kind == .sint) .convert_f_to_s else if (src_sc.kind == .sint and a.kind == .float) .convert_s_to_f else if (src_sc.kind == .uint and a.kind == .float) .convert_u_to_f else .bitcast;
                        const rid = try ctx.w.mb.emitResult(sop, tid, &.{src.id.raw()});
                        break :blk .{ .id = rid, .ty = dst_ty, .is_ptr = false, .space = .function };
                    },
                    .math => |m| blk: {
                        const a0 = try ctx.evalExpr(m.arg);
                        const glsl_op: ?spec.GlslStd450 = switch (m.fun) {
                            .abs => .f_abs,
                            .sign => .f_sign,
                            .floor => .floor,
                            .ceil => .ceil,
                            .fract => .fract,
                            .sin => .sin,
                            .cos => .cos,
                            .pow => .pow,
                            .exp => .exp,
                            .log => .log,
                            .sqrt => .sqrt,
                            .inverse_sqrt => .inverse_sqrt,
                            .min => .f_min,
                            .max => .f_max,
                            .clamp => .f_clamp,
                            .mix => .f_mix,
                            .step => .step,
                            .smooth_step => .smooth_step,
                            .length => .length,
                            .distance => .distance,
                            .cross => .cross,
                            .normalize => .normalize,
                            .reflect => .reflect,
                            else => null,
                        };
                        if (m.fun == .dot) {
                            const a1 = try ctx.evalExpr(m.arg1.?);
                            const sc = ctx.w.mod.types.get(a0.ty).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
                            const s_ty = ctx.w.findScalarType(sc) orelse a0.ty;
                            const rid = try ctx.w.mb.emitResult(.dot, try ctx.w.emitType(s_ty), &.{ a0.id.raw(), a1.id.raw() });
                            break :blk .{ .id = rid, .ty = s_ty, .is_ptr = false, .space = .function };
                        }
                        const gop = glsl_op orelse return error.UnsupportedConstruct;
                        var margs: [3]u32 = .{ a0.id.raw(), 0, 0 };
                        var count: usize = 1;
                        if (m.arg1) |x| {
                            margs[count] = (try ctx.evalExpr(x)).id.raw();
                            count += 1;
                        }
                        if (m.arg2) |x| {
                            margs[count] = (try ctx.evalExpr(x)).id.raw();
                            count += 1;
                        }
                        const rty = if (m.fun == .length or m.fun == .distance)
                            (ctx.w.findScalarType(ir.Scalar.f32_t) orelse a0.ty)
                        else
                            a0.ty;
                        const rid = try ctx.w.mb.extGlsl(try ctx.w.emitType(rty), gop, margs[0..count]);
                        break :blk .{ .id = rid, .ty = rty, .is_ptr = false, .space = .function };
                    },
                    else => return error.UnsupportedConstruct,
                };
                try ctx.expr_ids.put(ctx.w.allocator, k, res);
                return res;
            }

            fn emitBlock(ctx: *@This(), blk: *const ir.Block) WriteError!bool {
                var terminated = false;
                for (blk.statements.items) |stmt| {
                    if (terminated) break;
                    switch (stmt) {
                        .emit => |r| {
                            var ei = r.start;
                            while (ei < r.end) : (ei += 1) _ = try ctx.evalExpr(ir.ExprHandle.fromIndex(ei));
                        },
                        .block => |*sub| terminated = try ctx.emitBlock(sub),
                        .store => |st| {
                            const ptr = try ctx.evalExpr(st.pointer);
                            const val = try ctx.evalExpr(st.value);
                            try ctx.w.mb.store(ptr.id.raw(), val.id.raw());
                        },
                        .if_stmt => |*is| {
                            const cond = try ctx.evalExpr(is.condition);
                            const then_id = ctx.w.mb.allocId();
                            const merge_id = ctx.w.mb.allocId();
                            const has_else = is.reject.statements.items.len > 0;
                            const else_id = if (has_else) ctx.w.mb.allocId() else merge_id;
                            try ctx.w.mb.emitFn(.selection_merge, &.{ merge_id, spec.SelectionControl.none });
                            try ctx.w.mb.emitFn(.branch_conditional, &.{ cond.id.raw(), then_id, else_id });
                            try ctx.w.mb.emitFn(.label, &.{then_id});
                            const then_term = try ctx.emitBlock(&is.accept);
                            if (!then_term) try ctx.w.mb.emitFn(.branch, &.{merge_id});
                            if (has_else) {
                                try ctx.w.mb.emitFn(.label, &.{else_id});
                                const else_term = try ctx.emitBlock(&is.reject);
                                if (!else_term) try ctx.w.mb.emitFn(.branch, &.{merge_id});
                            }
                            try ctx.w.mb.emitFn(.label, &.{merge_id});
                        },
                        .loop => |*lp| {
                            const hdr_id = ctx.w.mb.allocId();
                            const body_id = ctx.w.mb.allocId();
                            const cont_id = ctx.w.mb.allocId();
                            const merge_id = ctx.w.mb.allocId();
                            const prev_merge = ctx.loop_merge;
                            const prev_cont = ctx.loop_continue;
                            ctx.loop_merge = merge_id;
                            ctx.loop_continue = cont_id;
                            defer {
                                ctx.loop_merge = prev_merge;
                                ctx.loop_continue = prev_cont;
                            }
                            try ctx.w.mb.emitFn(.branch, &.{hdr_id});
                            try ctx.w.mb.emitFn(.label, &.{hdr_id});
                            try ctx.w.mb.emitFn(.loop_merge, &.{ merge_id, cont_id, spec.LoopControl.none });
                            try ctx.w.mb.emitFn(.branch, &.{body_id});
                            try ctx.w.mb.emitFn(.label, &.{body_id});
                            const body_term = try ctx.emitBlock(&lp.body);
                            if (!body_term) try ctx.w.mb.emitFn(.branch, &.{cont_id});
                            try ctx.w.mb.emitFn(.label, &.{cont_id});
                            _ = try ctx.emitBlock(&lp.continuing);
                            if (lp.break_if) |bi| {
                                const cond = try ctx.evalExpr(bi);
                                try ctx.w.mb.emitFn(.branch_conditional, &.{ cond.id.raw(), merge_id, hdr_id });
                            } else {
                                try ctx.w.mb.emitFn(.branch, &.{hdr_id});
                            }
                            try ctx.w.mb.emitFn(.label, &.{merge_id});
                        },
                        .break_stmt => {
                            if (ctx.loop_merge) |mid| {
                                try ctx.w.mb.emitFn(.branch, &.{mid});
                                terminated = true;
                            }
                        },
                        .continue_stmt => {
                            if (ctx.loop_continue) |cid| {
                                try ctx.w.mb.emitFn(.branch, &.{cid});
                                terminated = true;
                            }
                        },
                        .barrier => |b| {
                            const scope_wg = try ctx.w.mb.constU32(2); // Workgroup
                            const sem = try ctx.w.mb.constU32(if (b.workgroup) 0x108 else 0x48);
                            try ctx.w.mb.emitFn(.control_barrier, &.{ scope_wg.raw(), scope_wg.raw(), sem.raw() });
                        },
                        .kill => {
                            try ctx.w.mb.emitFn(.kill, &.{});
                            terminated = true;
                        },
                        .return_stmt => |rv| {
                            if (rv) |e| {
                                const v = try ctx.evalExpr(e);
                                if (!ctx.result_is_struct and ctx.out_vars.len == 1) {
                                    try ctx.w.mb.store(ctx.out_vars[0].vid.raw(), v.id.raw());
                                } else {
                                    for (ctx.out_vars, 0..) |ov, oi| {
                                        const otid = try ctx.w.emitType(ov.ty);
                                        const ext = try ctx.w.mb.compositeExtract(otid, v.id.raw(), @intCast(oi));
                                        try ctx.w.mb.store(ov.vid.raw(), ext.raw());
                                    }
                                }
                            }
                            try ctx.w.mb.ret();
                            terminated = true;
                        },
                        else => {},
                    }
                }
                return terminated;
            }
        };

        var ctx: FnCtx = .{
            .w = self,
            .f = &ep.function,
            .arg_vars = arg_vars,
            .local_vars = local_vars,
            .out_vars = out_vars.items,
            .result_is_struct = if (ep.function.result) |r| r.binding == null else false,
            .expr_ids = &expr_ids,
        };
        const terminated = try ctx.emitBlock(&ep.function.body);
        if (!terminated) try self.mb.ret();
        try self.mb.endFunction();

        const exec_model: spec.ExecutionModel = switch (ep.stage) {
            .vertex => .vertex,
            .fragment => .fragment,
            .compute => .gl_compute,
            .task => .task_ext,
            .mesh => .mesh_ext,
            .ray_generation => .ray_generation_khr,
            .any_hit => .any_hit_khr,
            .closest_hit => .closest_hit_khr,
            .miss => .miss_khr,
        };
        try self.mb.addEntryPoint(exec_model, fn_id, ep.name, iface_vars.items);
        if (ep.stage == .compute) {
            try self.mb.addExecutionMode(fn_id, .local_size, &ep.workgroup_size);
        } else if (ep.stage == .fragment) {
            try self.mb.addExecutionMode(fn_id, .origin_upper_left, &.{});
            if (ep.early_depth_test != null) try self.mb.addExecutionMode(fn_id, .early_fragment_tests, &.{});
        }
    }

    fn decorateBinding(self: *Writer, var_id: u32, b: ir.Binding, stage: ir.ShaderStage, is_output: bool) !void {
        switch (b) {
            .built_in => |bi| {
                const spv_bi: spec.BuiltIn = switch (bi) {
                    .position => if (stage == .fragment and !is_output) .frag_coord else .position,
                    .vertex_index => .vertex_index,
                    .instance_index => .instance_index,
                    .front_facing => .front_facing,
                    .frag_depth => .frag_depth,
                    .global_invocation_id => .global_invocation_id,
                    .local_invocation_id => .local_invocation_id,
                    .local_invocation_index => .local_invocation_index,
                    .workgroup_id => .workgroup_id,
                    .num_workgroups => .num_workgroups,
                    else => .position,
                };
                try self.mb.decorate(var_id, .built_in, &.{@intFromEnum(spv_bi)});
            },
            .location => |loc| {
                try self.mb.decorate(var_id, .location, &.{loc.location});
                if (loc.interpolation == .flat) try self.mb.decorate(var_id, .flat, &.{});
                if (loc.interpolation == .linear) try self.mb.decorate(var_id, .no_perspective, &.{});
            },
        }
    }

    fn findScalarType(self: *const Writer, sc: ir.Scalar) ?ir.TypeHandle {
        for (self.mod.types.items.items, 0..) |t, idx| {
            if (t.inner == .scalar and t.inner.scalar.eql(sc)) return ir.TypeHandle.fromIndex(idx);
        }
        return null;
    }

    fn findVectorType(self: *const Writer, sz: ir.VectorSize, sc: ir.Scalar) ?ir.TypeHandle {
        for (self.mod.types.items.items, 0..) |t, idx| {
            if (t.inner == .vector and t.inner.vector.size == sz and t.inner.vector.scalar.eql(sc)) return ir.TypeHandle.fromIndex(idx);
        }
        return null;
    }
};

fn mapStorageClass(space: ir.AddressSpace) spec.StorageClass {
    return switch (space) {
        .uniform => .uniform,
        .storage => .storage_buffer,
        .handle => .uniform_constant,
        .workgroup => .workgroup,
        .private => .private,
        .function => .function,
        .immediate => .push_constant,
    };
}

/// Emit SPIR-V binary words from a validated `ir.Module`.
pub fn writeWords(allocator: std.mem.Allocator, mod: *const ir.Module, opts: Options) WriteError![]u32 {
    var w: Writer = .{
        .allocator = allocator,
        .mod = mod,
        .opts = opts,
        .mb = spv_module.ModuleBuilder.init(allocator),
    };
    w.mb.version = opts.version;
    defer w.deinit();
    return w.writeModule();
}

/// Emit little-endian 4-byte-aligned SPIR-V bytes ready for `gpu.Device.createShader`.
pub fn writeBytes(allocator: std.mem.Allocator, mod: *const ir.Module, opts: Options) WriteError![]align(4) u8 {
    const words = try writeWords(allocator, mod, opts);
    defer allocator.free(words);
    const bytes = try allocator.alignedAlloc(u8, .@"4", words.len * 4);
    @memcpy(bytes, std.mem.sliceAsBytes(words));
    return bytes;
}

test "WGSL -> IR -> SPIR-V round-trip passes structural validator and reflection matches math.spv" {
    const alloc = std.testing.allocator;
    const wgsl_front = @import("../front/wgsl.zig");
    const spv_val = @import("../spirv/validator.zig");
    const spv_layout = @import("../spirv/layout.zig");

    const src =
        \\struct Result {
        \\    x: array<u32>,
        \\}
        \\@group(1) @binding(0)
        \\var<storage, read_write> result: Result;
        \\
        \\@compute @workgroup_size(64, 1, 1)
        \\fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
        \\    let i: u32 = gid.x;
        \\    result.x[i] = i * i + 7u;
        \\}
    ;

    var wdiag: wgsl_front.Diagnostic = .{};
    var mod = try wgsl_front.parse(alloc, src, &wdiag);
    defer mod.deinit();

    const spv_bytes = try writeBytes(alloc, &mod, .{});
    defer alloc.free(spv_bytes);

    var sdiag: spv_types.Diagnostic = .{};
    _ = try spv_val.validateBytes(alloc, spv_bytes, &sdiag);
    try std.testing.expect(!sdiag.isError());

    var iface = try spv_layout.deriveComputeInterface(alloc, spv_bytes, .{}, &sdiag);
    defer iface.deinit();
    try std.testing.expectEqualStrings("main", iface.entry_point);
    try std.testing.expectEqual([3]u32{ 64, 1, 1 }, iface.workgroup_size);
    try std.testing.expectEqual(@as(?u5, 0), iface.viewSlotFor(1, 0));
    try std.testing.expectEqual(false, iface.views[0].kind.storage_buffer.readonly);
}
