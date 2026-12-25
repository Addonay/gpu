//! Portable allocator-owned typed Shader Intermediate Representation (IR).
//!
//! Models modules, types, constants, pipeline-overridable constants, global
//! variables, expressions, structured control-flow statements, functions,
//! entry points, stage IO bindings, address spaces, and source spans with
//! stable typed handles, deterministic iteration, and explicit ownership.
const std = @import("std");

pub const compiler_version: u32 = 1;

/// Byte range in original source text (or instruction word range for SPIR-V).
pub const Span = struct {
    start: u32 = 0,
    end: u32 = 0,

    pub const undefined_span: Span = .{ .start = 0, .end = 0 };

    pub fn isDefined(self: Span) bool {
        return self.end > self.start;
    }

    pub fn merge(a: Span, b: Span) Span {
        if (!a.isDefined()) return b;
        if (!b.isDefined()) return a;
        return .{ .start = @min(a.start, b.start), .end = @max(a.end, b.end) };
    }
};

/// Typed stable index into an `Arena(T)`.
pub fn Handle(comptime T: type) type {
    return enum(u32) {
        invalid = std.math.maxInt(u32),
        _,

        pub const ValueType = T;

        pub fn fromIndex(idx: usize) @This() {
            return @enumFromInt(@as(u32, @intCast(idx)));
        }

        pub fn index(self: @This()) usize {
            return @intFromEnum(self);
        }

        pub fn isValid(self: @This()) bool {
            return self != .invalid;
        }
    };
}

/// Contiguous range `[start, end)` of handles inside an `Arena(T)`.
pub fn Range(comptime T: type) type {
    return struct {
        start: u32 = 0,
        end: u32 = 0,

        pub fn len(self: @This()) usize {
            return self.end - self.start;
        }

        pub fn isEmpty(self: @This()) bool {
            return self.start >= self.end;
        }

        pub fn handleAt(self: @This(), offset: usize) Handle(T) {
            return Handle(T).fromIndex(self.start + offset);
        }
    };
}

/// Allocator-owned deterministic arena storing elements and parallel spans.
pub fn Arena(comptime T: type) type {
    return struct {
        const Self = @This();
        items: std.ArrayList(T) = .empty,
        spans: std.ArrayList(Span) = .empty,

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.items.deinit(allocator);
            self.spans.deinit(allocator);
            self.* = undefined;
        }

        pub fn append(self: *Self, allocator: std.mem.Allocator, value: T, span: Span) !Handle(T) {
            const idx = self.items.items.len;
            try self.items.append(allocator, value);
            errdefer _ = self.items.pop();
            try self.spans.append(allocator, span);
            return Handle(T).fromIndex(idx);
        }

        pub fn get(self: *const Self, handle: Handle(T)) ?*const T {
            if (!handle.isValid()) return null;
            const idx = handle.index();
            if (idx >= self.items.items.len) return null;
            return &self.items.items[idx];
        }

        pub fn getMut(self: *Self, handle: Handle(T)) ?*T {
            if (!handle.isValid()) return null;
            const idx = handle.index();
            if (idx >= self.items.items.len) return null;
            return &self.items.items[idx];
        }

        pub fn getSpan(self: *const Self, handle: Handle(T)) Span {
            if (!handle.isValid()) return .undefined_span;
            const idx = handle.index();
            if (idx >= self.spans.items.len) return .undefined_span;
            return self.spans.items[idx];
        }

        pub fn len(self: *const Self) usize {
            return self.items.items.len;
        }
    };
}

pub const TypeHandle = Handle(Type);
pub const ConstantHandle = Handle(Constant);
pub const OverrideHandle = Handle(Override);
pub const GlobalHandle = Handle(GlobalVariable);
pub const FunctionHandle = Handle(Function);
pub const LocalHandle = Handle(LocalVariable);
pub const ExprHandle = Handle(Expression);

pub const ShaderStage = enum {
    vertex,
    fragment,
    compute,
    task,
    mesh,
    ray_generation,
    any_hit,
    closest_hit,
    miss,
};

pub const EarlyDepthTest = union(enum) {
    force,
    allow: ConservativeDepth,
};

pub const ConservativeDepth = enum {
    greater_equal,
    less_equal,
    unchanged,
};

pub const StorageAccess = packed struct(u8) {
    load: bool = false,
    store: bool = false,
    atomic: bool = false,
    _pad: u5 = 0,

    pub const read_only: StorageAccess = .{ .load = true };
    pub const write_only: StorageAccess = .{ .store = true };
    pub const read_write: StorageAccess = .{ .load = true, .store = true };
};

pub const AddressSpace = union(enum) {
    function,
    private,
    workgroup,
    uniform,
    storage: StorageAccess,
    handle,
    immediate,

    pub fn eql(a: AddressSpace, b: AddressSpace) bool {
        return std.meta.eql(a, b);
    }
};

pub const ScalarKind = enum {
    sint,
    uint,
    float,
    bool,
    abstract_int,
    abstract_float,
};

pub const Scalar = struct {
    kind: ScalarKind,
    width: u8, // bytes: 1, 2, 4, 8

    pub const f16_t: Scalar = .{ .kind = .float, .width = 2 };
    pub const f32_t: Scalar = .{ .kind = .float, .width = 4 };
    pub const f64_t: Scalar = .{ .kind = .float, .width = 8 };
    pub const i32_t: Scalar = .{ .kind = .sint, .width = 4 };
    pub const u32_t: Scalar = .{ .kind = .uint, .width = 4 };
    pub const i64_t: Scalar = .{ .kind = .sint, .width = 8 };
    pub const u64_t: Scalar = .{ .kind = .uint, .width = 8 };
    pub const bool_t: Scalar = .{ .kind = .bool, .width = 1 };

    pub fn eql(a: Scalar, b: Scalar) bool {
        return a.kind == b.kind and a.width == b.width;
    }
};

pub const VectorSize = enum(u8) {
    bi = 2,
    tri = 3,
    quad = 4,

    pub fn count(self: VectorSize) u8 {
        return @intFromEnum(self);
    }

    pub fn fromCount(n: u32) ?VectorSize {
        return switch (n) {
            2 => .bi,
            3 => .tri,
            4 => .quad,
            else => null,
        };
    }
};

pub const ImageDimension = enum {
    d1,
    d2,
    d3,
    cube,
};

pub const StorageFormat = enum {
    r8_unorm,
    r8_snorm,
    r8_uint,
    r8_sint,
    r16_uint,
    r16_sint,
    r16_float,
    rg8_unorm,
    rg8_snorm,
    rg8_uint,
    rg8_sint,
    r32_uint,
    r32_sint,
    r32_float,
    rg16_uint,
    rg16_sint,
    rg16_float,
    rgba8_unorm,
    rgba8_snorm,
    rgba8_uint,
    rgba8_sint,
    bgra8_unorm,
    rgb10a2_uint,
    rgb10a2_unorm,
    rg11b10_ufloat,
    r64_uint,
    rg32_uint,
    rg32_sint,
    rg32_float,
    rgba16_uint,
    rgba16_sint,
    rgba16_float,
    rgba32_uint,
    rgba32_sint,
    rgba32_float,
    r16_unorm,
    r16_snorm,
    rg16_unorm,
    rg16_snorm,
    rgba16_unorm,
    rgba16_snorm,

    pub fn scalar(self: StorageFormat) Scalar {
        return switch (self) {
            .r8_uint, .r16_uint, .rg8_uint, .r32_uint, .rg16_uint, .rgba8_uint, .rgb10a2_uint, .rg32_uint, .rgba16_uint, .rgba32_uint => Scalar.u32_t,
            .r64_uint => Scalar.u64_t,
            .r8_sint, .r16_sint, .rg8_sint, .r32_sint, .rg16_sint, .rgba8_sint, .rg32_sint, .rgba16_sint, .rgba32_sint => Scalar.i32_t,
            else => Scalar.f32_t,
        };
    }
};

pub const ImageClass = union(enum) {
    sampled: struct { kind: ScalarKind, multi: bool = false },
    depth: struct { multi: bool = false },
    storage: struct { format: StorageFormat, access: StorageAccess },
    external,
};

pub const ArraySize = union(enum) {
    constant: u32,
    pending: OverrideHandle,
    dynamic,
};

pub const BuiltIn = enum {
    position,
    view_index,
    base_instance,
    base_vertex,
    clip_distance,
    cull_distance,
    instance_index,
    point_size,
    vertex_index,
    draw_index,
    frag_depth,
    point_coord,
    front_facing,
    primitive_index,
    barycentric,
    sample_index,
    sample_mask,
    global_invocation_id,
    local_invocation_id,
    local_invocation_index,
    workgroup_id,
    num_workgroups,
    subgroup_size,
    subgroup_invocation_id,
    num_subgroups,
    subgroup_id,
};

pub const Interpolation = enum {
    flat,
    linear,
    perspective,
};

pub const Sampling = enum {
    center,
    centroid,
    sample,
    first,
    either,
};

pub const Binding = union(enum) {
    built_in: BuiltIn,
    location: struct {
        location: u32,
        interpolation: ?Interpolation = null,
        sampling: ?Sampling = null,
        second_blend_source: bool = false,
    },
};

pub const StructMember = struct {
    name: ?[]const u8 = null,
    ty: TypeHandle,
    binding: ?Binding = null,
    offset: u32 = 0,
};

pub const TypeInner = union(enum) {
    scalar: Scalar,
    vector: struct { size: VectorSize, scalar: Scalar },
    matrix: struct { columns: VectorSize, rows: VectorSize, scalar: Scalar },
    atomic: Scalar,
    pointer: struct { base: TypeHandle, space: AddressSpace },
    value_pointer: struct { size: ?VectorSize = null, scalar: Scalar, space: AddressSpace },
    array: struct { base: TypeHandle, size: ArraySize, stride: u32 },
    struct_type: struct { members: []StructMember, span: u32 },
    image: struct { dim: ImageDimension, arrayed: bool = false, class: ImageClass },
    sampler: struct { comparison: bool = false },
    acceleration_structure,
    ray_query,
    binding_array: struct { base: TypeHandle, size: ArraySize },

    pub fn scalarInfo(self: TypeInner) ?Scalar {
        return switch (self) {
            .scalar => |s| s,
            .vector => |v| v.scalar,
            .matrix => |m| m.scalar,
            .atomic => |s| s,
            else => null,
        };
    }

    pub fn eqlShallow(a: TypeInner, b: TypeInner) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .scalar => |s| s.eql(b.scalar),
            .vector => |v| v.size == b.vector.size and v.scalar.eql(b.vector.scalar),
            .matrix => |m| m.columns == b.matrix.columns and m.rows == b.matrix.rows and m.scalar.eql(b.matrix.scalar),
            .atomic => |s| s.eql(b.atomic),
            .pointer => |p| p.base == b.pointer.base and p.space.eql(b.pointer.space),
            .value_pointer => |p| p.size == b.value_pointer.size and p.scalar.eql(b.value_pointer.scalar) and p.space.eql(b.value_pointer.space),
            .array => |arr| arr.base == b.array.base and arr.stride == b.array.stride and std.meta.eql(arr.size, b.array.size),
            .struct_type => false, // structs are nominal
            .image => |im| std.meta.eql(im, b.image),
            .sampler => |sm| sm.comparison == b.sampler.comparison,
            .acceleration_structure, .ray_query => true,
            .binding_array => |ba| ba.base == b.binding_array.base and std.meta.eql(ba.size, b.binding_array.size),
        };
    }
};

pub const Type = struct {
    name: ?[]const u8 = null,
    inner: TypeInner,
};

pub const Literal = union(enum) {
    f64: f64,
    f32: f32,
    f16: f16,
    u32: u32,
    i32: i32,
    u64: u64,
    i64: i64,
    bool: bool,
    abstract_int: i64,
    abstract_float: f64,

    pub fn scalar(self: Literal) Scalar {
        return switch (self) {
            .f64 => Scalar.f64_t,
            .f32 => Scalar.f32_t,
            .f16 => Scalar.f16_t,
            .u32 => Scalar.u32_t,
            .i32 => Scalar.i32_t,
            .u64 => Scalar.u64_t,
            .i64 => Scalar.i64_t,
            .bool => Scalar.bool_t,
            .abstract_int => .{ .kind = .abstract_int, .width = 8 },
            .abstract_float => .{ .kind = .abstract_float, .width = 8 },
        };
    }
};

pub const Constant = struct {
    name: ?[]const u8 = null,
    ty: TypeHandle,
    init: ExprHandle, // index into module.global_expressions
};

pub const Override = struct {
    name: ?[]const u8 = null,
    id: ?u16 = null,
    ty: TypeHandle,
    init: ?ExprHandle = null, // index into module.global_expressions
};

pub const ResourceBinding = struct {
    group: u32,
    binding: u32,

    pub fn eql(a: ResourceBinding, b: ResourceBinding) bool {
        return a.group == b.group and a.binding == b.binding;
    }
};

pub const GlobalVariable = struct {
    name: ?[]const u8 = null,
    space: AddressSpace,
    binding: ?ResourceBinding = null,
    ty: TypeHandle,
    init: ?ExprHandle = null, // index into module.global_expressions
};

pub const LocalVariable = struct {
    name: ?[]const u8 = null,
    ty: TypeHandle,
    init: ?ExprHandle = null, // index into function.expressions
};

pub const SwizzleComponent = enum(u8) {
    x = 0,
    y = 1,
    z = 2,
    w = 3,

    pub fn char(self: SwizzleComponent) u8 {
        return switch (self) {
            .x => 'x',
            .y => 'y',
            .z => 'z',
            .w => 'w',
        };
    }

    pub fn fromChar(c: u8) ?SwizzleComponent {
        return switch (c) {
            'x', 'r' => .x,
            'y', 'g' => .y,
            'z', 'b' => .z,
            'w', 'a' => .w,
            else => null,
        };
    }
};

pub const UnaryOperator = enum {
    negate,
    logical_not,
    bitwise_not,
};

pub const BinaryOperator = enum {
    add,
    subtract,
    multiply,
    divide,
    modulo,
    equal,
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    and_op,
    exclusive_or,
    inclusive_or,
    logical_and,
    logical_or,
    shift_left,
    shift_right,
};

pub const MathFunction = enum {
    abs,
    min,
    max,
    clamp,
    saturate,
    cos,
    cosh,
    sin,
    sinh,
    tan,
    tanh,
    acos,
    asin,
    atan,
    atan2,
    asinh,
    acosh,
    atanh,
    radians,
    degrees,
    ceil,
    floor,
    round,
    fract,
    trunc,
    modf,
    frexp,
    ldexp,
    exp,
    exp2,
    log,
    log2,
    pow,
    dot,
    outer,
    cross,
    distance,
    length,
    normalize,
    face_forward,
    reflect,
    refract,
    sign,
    fma,
    mix,
    step,
    smooth_step,
    sqrt,
    inverse_sqrt,
    transpose,
    determinant,
    count_trailing_zeros,
    count_leading_zeros,
    count_one_bits,
    reverse_bits,
    extract_bits,
    insert_bits,
    first_trailing_bit,
    first_leading_bit,
    pack4x8snorm,
    pack4x8unorm,
    pack2x16snorm,
    pack2x16unorm,
    pack2x16float,
    unpack4x8snorm,
    unpack4x8unorm,
    unpack2x16snorm,
    unpack2x16unorm,
    unpack2x16float,
};

pub const RelationalFunction = enum {
    all,
    any,
    is_nan,
    is_inf,
};

pub const DerivativeAxis = enum {
    x,
    y,
    width,
};

pub const DerivativeControl = enum {
    coarse,
    fine,
    none,
};

pub const SampleLevel = union(enum) {
    auto,
    zero,
    exact: ExprHandle,
    bias: ExprHandle,
    gradient: struct { x: ExprHandle, y: ExprHandle },
};

pub const ImageQuery = union(enum) {
    size: ?ExprHandle,
    num_levels,
    num_layers,
    num_samples,
};

pub const AtomicFunction = union(enum) {
    add,
    subtract,
    and_op,
    exclusive_or,
    inclusive_or,
    min,
    max,
    exchange: ?ExprHandle, // compare value when compare-exchange
};

pub const Barrier = packed struct(u8) {
    storage: bool = false,
    workgroup: bool = false,
    sub_group: bool = false,
    texture: bool = false,
    _pad: u4 = 0,
};

pub const SubgroupOperation = enum {
    all,
    any,
    add,
    mul,
    min,
    max,
    and_op,
    or_op,
    xor_op,
};

pub const CollectiveOperation = enum {
    reduce,
    inclusive_scan,
    exclusive_scan,
};

pub const Expression = union(enum) {
    literal: Literal,
    constant: ConstantHandle,
    override: OverrideHandle,
    zero_value: TypeHandle,
    compose: struct { ty: TypeHandle, components: []ExprHandle },
    access: struct { base: ExprHandle, index: ExprHandle },
    access_index: struct { base: ExprHandle, index: u32 },
    splat: struct { size: VectorSize, value: ExprHandle },
    swizzle: struct {
        size: VectorSize,
        vector: ExprHandle,
        pattern: [4]SwizzleComponent,
    },
    function_argument: u32,
    global_variable: GlobalHandle,
    local_variable: LocalHandle,
    load: struct { pointer: ExprHandle },
    image_sample: struct {
        image: ExprHandle,
        sampler: ExprHandle,
        gather: ?SwizzleComponent = null,
        coordinate: ExprHandle,
        array_index: ?ExprHandle = null,
        offset: ?ExprHandle = null,
        level: SampleLevel = .auto,
        depth_ref: ?ExprHandle = null,
        clamp_to_edge: bool = false,
    },
    image_load: struct {
        image: ExprHandle,
        coordinate: ExprHandle,
        array_index: ?ExprHandle = null,
        sample: ?ExprHandle = null,
        level: ?ExprHandle = null,
    },
    image_query: struct {
        image: ExprHandle,
        query: ImageQuery,
    },
    unary: struct { op: UnaryOperator, expr: ExprHandle },
    binary: struct { op: BinaryOperator, left: ExprHandle, right: ExprHandle },
    select: struct { condition: ExprHandle, accept: ExprHandle, reject: ExprHandle },
    derivative: struct { axis: DerivativeAxis, ctrl: DerivativeControl = .none, expr: ExprHandle },
    relational: struct { fun: RelationalFunction, argument: ExprHandle },
    math: struct {
        fun: MathFunction,
        arg: ExprHandle,
        arg1: ?ExprHandle = null,
        arg2: ?ExprHandle = null,
        arg3: ?ExprHandle = null,
    },
    as: struct { expr: ExprHandle, kind: ScalarKind, convert: ?u8 = null }, // null convert = bitcast
    call_result: FunctionHandle,
    atomic_result: struct { ty: TypeHandle, comparison: bool = false },
    workgroup_uniform_load_result: TypeHandle,
    array_length: ExprHandle,
    subgroup_ballot_result,
    subgroup_operation_result: TypeHandle,

    pub fn isPreEvaluated(self: Expression) bool {
        return switch (self) {
            .literal, .constant, .override, .zero_value, .function_argument, .global_variable, .local_variable => true,
            else => false,
        };
    }
};

pub const SwitchValue = union(enum) {
    i32: i32,
    u32: u32,
    default,
};

pub const SwitchCase = struct {
    value: SwitchValue,
    body: Block = .{},
    fall_through: bool = false,
};

pub const Block = struct {
    statements: std.ArrayList(Statement) = .empty,
    spans: std.ArrayList(Span) = .empty,

    pub fn deinit(self: *Block, allocator: std.mem.Allocator) void {
        for (self.statements.items) |*st| st.deinit(allocator);
        self.statements.deinit(allocator);
        self.spans.deinit(allocator);
        self.* = undefined;
    }

    pub fn append(self: *Block, allocator: std.mem.Allocator, stmt: Statement, span: Span) !void {
        try self.statements.append(allocator, stmt);
        errdefer _ = self.statements.pop();
        try self.spans.append(allocator, span);
    }
};

pub const Statement = union(enum) {
    emit: Range(Expression),
    block: Block,
    if_stmt: struct {
        condition: ExprHandle,
        accept: Block = .{},
        reject: Block = .{},
    },
    switch_stmt: struct {
        selector: ExprHandle,
        cases: []SwitchCase,
    },
    loop: struct {
        body: Block = .{},
        continuing: Block = .{},
        break_if: ?ExprHandle = null,
    },
    break_stmt,
    continue_stmt,
    return_stmt: ?ExprHandle,
    kill,
    barrier: Barrier,
    store: struct { pointer: ExprHandle, value: ExprHandle },
    image_store: struct {
        image: ExprHandle,
        coordinate: ExprHandle,
        array_index: ?ExprHandle = null,
        value: ExprHandle,
    },
    atomic: struct {
        pointer: ExprHandle,
        fun: AtomicFunction,
        value: ExprHandle,
        result: ?ExprHandle = null,
    },
    workgroup_uniform_load: struct { pointer: ExprHandle, result: ExprHandle },
    call: struct {
        function: FunctionHandle,
        arguments: []ExprHandle,
        result: ?ExprHandle = null,
    },
    subgroup_ballot: struct { result: ExprHandle, predicate: ?ExprHandle = null },
    subgroup_collective_op: struct {
        op: SubgroupOperation,
        collective_op: CollectiveOperation,
        argument: ExprHandle,
        result: ExprHandle,
    },

    pub fn deinit(self: *Statement, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .block => |*b| b.deinit(allocator),
            .if_stmt => |*is| {
                is.accept.deinit(allocator);
                is.reject.deinit(allocator);
            },
            .switch_stmt => |*sw| {
                for (sw.cases) |*c| c.body.deinit(allocator);
                allocator.free(sw.cases);
            },
            .loop => |*lp| {
                lp.body.deinit(allocator);
                lp.continuing.deinit(allocator);
            },
            .call => |c| if (c.arguments.len > 0) allocator.free(c.arguments),
            else => {},
        }
    }
};

pub const FunctionArgument = struct {
    name: ?[]const u8 = null,
    ty: TypeHandle,
    binding: ?Binding = null,
};

pub const FunctionResult = struct {
    ty: TypeHandle,
    binding: ?Binding = null,
};

pub const Function = struct {
    name: ?[]const u8 = null,
    arguments: std.ArrayList(FunctionArgument) = .empty,
    result: ?FunctionResult = null,
    local_variables: Arena(LocalVariable) = .{},
    expressions: Arena(Expression) = .{},
    named_expressions: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    body: Block = .{},

    pub fn deinit(self: *Function, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        for (self.arguments.items) |a| if (a.name) |n| allocator.free(n);
        self.arguments.deinit(allocator);
        for (self.local_variables.items.items) |lv| if (lv.name) |n| allocator.free(n);
        self.local_variables.deinit(allocator);
        for (self.expressions.items.items) |expr| {
            switch (expr) {
                .compose => |c| if (c.components.len > 0) allocator.free(c.components),
                else => {},
            }
        }
        self.expressions.deinit(allocator);
        var nit = self.named_expressions.valueIterator();
        while (nit.next()) |n| allocator.free(n.*);
        self.named_expressions.deinit(allocator);
        self.body.deinit(allocator);
        self.* = undefined;
    }

    pub fn appendExpr(self: *Function, allocator: std.mem.Allocator, expr: Expression, span: Span) !ExprHandle {
        return self.expressions.append(allocator, expr, span);
    }

    /// Appends an expression AND emits it immediately into `block` if it is not pre-evaluated.
    pub fn emitExpr(self: *Function, allocator: std.mem.Allocator, block: *Block, expr: Expression, span: Span) !ExprHandle {
        const h = try self.expressions.append(allocator, expr, span);
        if (!expr.isPreEvaluated()) {
            const idx: u32 = @intCast(h.index());
            // Coalesce contiguous Emit ranges at the tail of `block`.
            if (block.statements.items.len > 0) {
                const last = &block.statements.items[block.statements.items.len - 1];
                if (last.* == .emit and last.emit.end == idx) {
                    last.emit.end = idx + 1;
                    return h;
                }
            }
            try block.append(allocator, .{ .emit = .{ .start = idx, .end = idx + 1 } }, span);
        }
        return h;
    }
};

pub const EntryPoint = struct {
    name: []const u8,
    stage: ShaderStage,
    early_depth_test: ?EarlyDepthTest = null,
    workgroup_size: [3]u32 = .{ 0, 0, 0 },
    workgroup_size_overrides: [3]?ExprHandle = .{ null, null, null },
    function: Function = .{},

    pub fn deinit(self: *EntryPoint, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.function.deinit(allocator);
        self.* = undefined;
    }
};

/// Top-level allocator-owned portable shader IR module.
pub const Module = struct {
    allocator: std.mem.Allocator,
    types: Arena(Type) = .{},
    constants: Arena(Constant) = .{},
    overrides: Arena(Override) = .{},
    global_expressions: Arena(Expression) = .{},
    global_variables: Arena(GlobalVariable) = .{},
    functions: Arena(Function) = .{},
    entry_points: std.ArrayList(EntryPoint) = .empty,

    pub fn init(allocator: std.mem.Allocator) Module {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Module) void {
        const a = self.allocator;
        for (self.entry_points.items) |*ep| ep.deinit(a);
        self.entry_points.deinit(a);
        for (self.functions.items.items) |*f| f.deinit(a);
        self.functions.deinit(a);
        for (self.global_variables.items.items) |gv| if (gv.name) |n| a.free(n);
        self.global_variables.deinit(a);
        for (self.global_expressions.items.items) |expr| {
            switch (expr) {
                .compose => |c| if (c.components.len > 0) a.free(c.components),
                else => {},
            }
        }
        self.global_expressions.deinit(a);
        for (self.overrides.items.items) |ov| if (ov.name) |n| a.free(n);
        self.overrides.deinit(a);
        for (self.constants.items.items) |c| if (c.name) |n| a.free(n);
        self.constants.deinit(a);
        for (self.types.items.items) |t| {
            if (t.name) |n| a.free(n);
            if (t.inner == .struct_type) {
                for (t.inner.struct_type.members) |m| if (m.name) |mn| a.free(mn);
                a.free(t.inner.struct_type.members);
            }
        }
        self.types.deinit(a);
        self.* = undefined;
    }

    /// Interns non-struct types for compact deterministic IR; always allocates fresh handle for structs.
    pub fn internType(self: *Module, inner: TypeInner, name: ?[]const u8, span: Span) !TypeHandle {
        if (inner != .struct_type and name == null) {
            for (self.types.items.items, 0..) |existing, idx| {
                if (existing.name == null and existing.inner.eqlShallow(inner)) {
                    return TypeHandle.fromIndex(idx);
                }
            }
        }
        const owned_name: ?[]u8 = if (name) |n| try self.allocator.dupe(u8, n) else null;
        errdefer if (owned_name) |n| self.allocator.free(n);
        return self.types.append(self.allocator, .{ .name = owned_name, .inner = inner }, span);
    }

    pub fn addStructType(self: *Module, name: ?[]const u8, members: []const StructMember, struct_span: u32, src_span: Span) !TypeHandle {
        const owned_name: ?[]u8 = if (name) |n| try self.allocator.dupe(u8, n) else null;
        errdefer if (owned_name) |n| self.allocator.free(n);
        const dup_members = try self.allocator.alloc(StructMember, members.len);
        var inited: usize = 0;
        errdefer {
            for (dup_members[0..inited]) |m| if (m.name) |mn| self.allocator.free(mn);
            self.allocator.free(dup_members);
        }
        for (members, 0..) |m, idx| {
            dup_members[idx] = .{
                .name = if (m.name) |mn| try self.allocator.dupe(u8, mn) else null,
                .ty = m.ty,
                .binding = m.binding,
                .offset = m.offset,
            };
            inited = idx + 1;
        }
        return self.types.append(self.allocator, .{
            .name = owned_name,
            .inner = .{ .struct_type = .{ .members = dup_members, .span = struct_span } },
        }, src_span);
    }

    pub fn addGlobal(self: *Module, gv: GlobalVariable, span: Span) !GlobalHandle {
        const owned_name: ?[]u8 = if (gv.name) |n| try self.allocator.dupe(u8, n) else null;
        errdefer if (owned_name) |n| self.allocator.free(n);
        var copy = gv;
        copy.name = owned_name;
        return self.global_variables.append(self.allocator, copy, span);
    }

    pub fn addConstant(self: *Module, name: ?[]const u8, ty: TypeHandle, init_expr: ExprHandle, span: Span) !ConstantHandle {
        const owned_name: ?[]u8 = if (name) |n| try self.allocator.dupe(u8, n) else null;
        errdefer if (owned_name) |n| self.allocator.free(n);
        return self.constants.append(self.allocator, .{ .name = owned_name, .ty = ty, .init = init_expr }, span);
    }

    pub fn addOverride(self: *Module, name: ?[]const u8, id: ?u16, ty: TypeHandle, init_expr: ?ExprHandle, span: Span) !OverrideHandle {
        const owned_name: ?[]u8 = if (name) |n| try self.allocator.dupe(u8, n) else null;
        errdefer if (owned_name) |n| self.allocator.free(n);
        return self.overrides.append(self.allocator, .{ .name = owned_name, .id = id, .ty = ty, .init = init_expr }, span);
    }

    pub const TypeLayout = struct { size: u32, alignment: u32 };

    /// Compute byte size and required alignment of a type under WGSL/std430 host-shareable layout rules.
    pub fn typeLayout(self: *const Module, ty: TypeHandle) TypeLayout {
        return self.typeLayoutBounded(ty, 0);
    }

    fn typeLayoutBounded(self: *const Module, ty: TypeHandle, depth: u32) TypeLayout {
        if (depth >= 64) return .{ .size = 0, .alignment = 1 };
        const t = self.types.get(ty) orelse return .{ .size = 0, .alignment = 1 };
        return switch (t.inner) {
            .scalar => |s| .{ .size = if (s.kind == .bool) 4 else s.width, .alignment = if (s.kind == .bool) 4 else s.width },
            .vector => |v| blk: {
                const sw: u32 = if (v.scalar.kind == .bool) 4 else v.scalar.width;
                const align_count: u32 = if (v.size == .tri) 4 else v.size.count();
                break :blk .{ .size = sw * v.size.count(), .alignment = sw * align_count };
            },
            .matrix => |m| blk: {
                const sw: u32 = m.scalar.width;
                const col_align: u32 = sw * (if (m.rows == .tri) @as(u32, 4) else m.rows.count());
                break :blk .{ .size = col_align * m.columns.count(), .alignment = col_align };
            },
            .atomic => |s| .{ .size = s.width, .alignment = s.width },
            .array => |arr| blk: {
                const elem = self.typeLayoutBounded(arr.base, depth + 1);
                const stride = if (arr.stride > 0) arr.stride else alignUp(elem.size, elem.alignment);
                const sz: u32 = switch (arr.size) {
                    .constant => |n| stride * n,
                    .pending => 0,
                    .dynamic => stride, // minimum binding size includes 1 element
                };
                break :blk .{ .size = sz, .alignment = elem.alignment };
            },
            .struct_type => |st| blk: {
                var max_align: u32 = 1;
                var max_end: u32 = st.span;
                for (st.members) |m| {
                    const ml = self.typeLayoutBounded(m.ty, depth + 1);
                    max_align = @max(max_align, ml.alignment);
                    max_end = @max(max_end, m.offset + ml.size);
                }
                break :blk .{ .size = alignUp(max_end, max_align), .alignment = max_align };
            },
            else => .{ .size = 0, .alignment = 1 },
        };
    }

    pub fn findEntryPoint(self: *const Module, name: []const u8) ?*const EntryPoint {
        for (self.entry_points.items) |*ep| {
            if (std.mem.eql(u8, ep.name, name)) return ep;
        }
        return null;
    }
};

pub fn alignUp(value: u32, alignment: u32) u32 {
    if (alignment <= 1) return value;
    const rem = value % alignment;
    return if (rem == 0) value else value + (alignment - rem);
}

test "shader IR module builds, intern types, computes layout, and cleans up without leaks" {
    const alloc = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn run(a: std.mem.Allocator) !void {
            var m = Module.init(a);
            defer m.deinit();
            const u32_t = try m.internType(.{ .scalar = Scalar.u32_t }, null, .{ .start = 0, .end = 3 });
            const u32_t2 = try m.internType(.{ .scalar = Scalar.u32_t }, null, .{});
            try std.testing.expectEqual(u32_t, u32_t2);
            const vec3f = try m.internType(.{ .vector = .{ .size = .tri, .scalar = Scalar.f32_t } }, null, .{});
            const vl = m.typeLayout(vec3f);
            try std.testing.expectEqual(@as(u32, 12), vl.size);
            try std.testing.expectEqual(@as(u32, 16), vl.alignment);

            const rt_arr = try m.internType(.{ .array = .{ .base = u32_t, .size = .dynamic, .stride = 4 } }, null, .{});
            const st = try m.addStructType("Result", &.{.{ .name = "x", .ty = rt_arr, .offset = 0 }}, 4, .{});
            const sl = m.typeLayout(st);
            try std.testing.expectEqual(@as(u32, 4), sl.size);
            try std.testing.expectEqual(@as(u32, 4), sl.alignment);

            const gv = try m.addGlobal(.{
                .name = "result",
                .space = .{ .storage = StorageAccess.read_write },
                .binding = .{ .group = 1, .binding = 0 },
                .ty = st,
            }, .{});
            try std.testing.expect(gv.isValid());
        }
    }.run, .{});
}
