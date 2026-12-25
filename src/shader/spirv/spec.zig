//! Official Khronos SPIR-V 1.3 binary specification constants, enumerations,
//! opcodes, and `GLSL.std.450` extended instruction numbers in pure Zig.
const std = @import("std");

pub const magic_number: u32 = 0x07230203;
pub const version_1_0: u32 = 0x00010000;
pub const version_1_1: u32 = 0x00010100;
pub const version_1_2: u32 = 0x00010200;
pub const version_1_3: u32 = 0x00010300;
pub const version_1_4: u32 = 0x00010400;
pub const version_1_5: u32 = 0x00010500;
pub const generator_id_zer0: u32 = 0x5A30_0001; // 'Z0' v1

pub const Header = extern struct {
    magic: u32 = magic_number,
    version: u32 = version_1_3,
    generator: u32 = generator_id_zer0,
    bound: u32 = 1,
    schema: u32 = 0,
};

pub fn encodeOp(word_count: u16, opcode: Op) u32 {
    return (@as(u32, word_count) << 16) | @intFromEnum(opcode);
}

pub fn decodeWordCount(instruction: u32) u16 {
    return @intCast(instruction >> 16);
}

pub fn decodeOpcode(instruction: u32) u16 {
    return @truncate(instruction);
}

pub const Capability = enum(u32) {
    matrix = 0,
    shader = 1,
    geometry = 2,
    tessellation = 3,
    addresses = 4,
    linkage = 5,
    kernel = 6,
    float16 = 9,
    float64 = 10,
    int64 = 11,
    int64_atomics = 12,
    int16 = 22,
    image_basic = 25,
    derivative_control = 27,
    int8 = 39,
    image_1d = 43,
    sampled_buffer = 46,
    image_buffer = 47,
    storage_image_extended_formats = 55,
    group_non_uniform = 61,
    group_non_uniform_vote = 62,
    group_non_uniform_arithmetic = 63,
    group_non_uniform_ballot = 64,
    group_non_uniform_shuffle = 65,
    group_non_uniform_shuffle_relative = 66,
    group_non_uniform_clustered = 67,
    group_non_uniform_quad = 68,
    multi_view = 4439,
    ray_query_khr = 4472,
    ray_tracing_khr = 4479,
    runtime_descriptor_array = 5302,
    mesh_shading_ext = 5283,
    cooperative_matrix_khr = 6022,
    _,
};

pub const AddressingModel = enum(u32) {
    logical = 0,
    physical32 = 1,
    physical64 = 2,
    physical_storage_buffer64 = 5348,
    _,
};

pub const MemoryModel = enum(u32) {
    simple = 0,
    glsl450 = 1,
    opencl = 2,
    vulkan = 3,
    _,
};

pub const ExecutionModel = enum(u32) {
    vertex = 0,
    tessellation_control = 1,
    tessellation_evaluation = 2,
    geometry = 3,
    fragment = 4,
    gl_compute = 5,
    kernel = 6,
    ray_generation_khr = 5313,
    intersection_khr = 5314,
    any_hit_khr = 5315,
    closest_hit_khr = 5316,
    miss_khr = 5317,
    callable_khr = 5318,
    task_ext = 5364,
    mesh_ext = 5365,
    _,
};

pub const ExecutionMode = enum(u32) {
    invocations = 0,
    spacing_equal = 1,
    origin_upper_left = 7,
    origin_lower_left = 8,
    early_fragment_tests = 9,
    depth_replacing = 12,
    local_size = 17,
    local_size_hint = 18,
    local_size_id = 38,
    _,
};

pub const StorageClass = enum(u32) {
    uniform_constant = 0,
    input = 1,
    uniform = 2,
    output = 3,
    workgroup = 4,
    cross_workgroup = 5,
    private = 6,
    function = 7,
    generic = 8,
    push_constant = 9,
    image = 11,
    storage_buffer = 12,
    ray_payload_khr = 5338,
    hit_attribute_khr = 5339,
    incoming_ray_payload_khr = 5342,
    shader_record_buffer_khr = 5343,
    physical_storage_buffer = 5349,
    task_payload_workgroup_ext = 5402,
    _,
};

pub const Decoration = enum(u32) {
    relaxed_precision = 0,
    spec_id = 1,
    block = 2,
    buffer_block = 3,
    row_major = 4,
    col_major = 5,
    array_stride = 6,
    matrix_stride = 7,
    built_in = 11,
    no_perspective = 13,
    flat = 14,
    invariant = 15,
    restrict = 19,
    aliased = 20,
    volatile_mem = 21,
    coherent = 22,
    non_writable = 24,
    non_readable = 25,
    location = 30,
    component = 31,
    binding = 33,
    descriptor_set = 34,
    offset = 35,
    non_uniform = 5300,
    _,
};

pub const BuiltIn = enum(u32) {
    position = 0,
    point_size = 1,
    clip_distance = 3,
    cull_distance = 4,
    vertex_id = 5,
    instance_id = 6,
    primitive_id = 7,
    layer = 9,
    viewport_index = 10,
    frag_coord = 15,
    point_coord = 16,
    front_facing = 17,
    sample_id = 18,
    sample_position = 19,
    sample_mask = 20,
    frag_depth = 22,
    helper_invocation = 23,
    num_workgroups = 24,
    workgroup_size = 25,
    workgroup_id = 26,
    local_invocation_id = 27,
    global_invocation_id = 28,
    local_invocation_index = 29,
    subgroup_size = 36,
    num_subgroups = 38,
    subgroup_id = 40,
    subgroup_local_invocation_id = 41,
    vertex_index = 42,
    instance_index = 43,
    draw_index = 4426,
    view_index = 4440,
    bary_coord_khr = 5286,
    _,
};

pub const Dim = enum(u32) {
    @"1d" = 0,
    @"2d" = 1,
    @"3d" = 2,
    cube = 3,
    rect = 4,
    buffer = 5,
    subpass_data = 6,
    _,
};

pub const AccessQualifier = enum(u32) {
    read_only = 0,
    write_only = 1,
    read_write = 2,
    _,
};

pub const ImageFormat = enum(u32) {
    unknown = 0,
    rgba32f = 1,
    rgba16f = 2,
    r32f = 3,
    rgba8 = 4,
    rgba8_snorm = 5,
    rg32f = 6,
    rg16f = 7,
    r11f_g11f_b10f = 8,
    r16f = 9,
    rgba16 = 10,
    rgb10a2 = 11,
    rg16 = 12,
    rg8 = 13,
    r16 = 14,
    r8 = 15,
    rgba16_snorm = 16,
    rg16_snorm = 17,
    rg8_snorm = 18,
    r16_snorm = 19,
    r8_snorm = 20,
    rgba32i = 21,
    rgba16i = 22,
    rgba8i = 23,
    r32i = 24,
    rg32i = 25,
    rg16i = 26,
    rg8i = 27,
    r16i = 28,
    r8i = 29,
    rgba32ui = 30,
    rgba16ui = 31,
    rgba8ui = 32,
    r32ui = 33,
    rgb10a2ui = 34,
    rg32ui = 35,
    rg16ui = 36,
    rg8ui = 37,
    r16ui = 38,
    r8ui = 39,
    r64ui = 40,
    r64i = 41,
    _,
};

pub const ImageOperands = struct {
    pub const none: u32 = 0x0;
    pub const bias: u32 = 0x1;
    pub const lod: u32 = 0x2;
    pub const grad: u32 = 0x4;
    pub const const_offset: u32 = 0x8;
};

pub const FunctionControl = struct {
    pub const none: u32 = 0x0;
    pub const @"inline": u32 = 0x1;
    pub const dont_inline: u32 = 0x2;
    pub const pure: u32 = 0x4;
    pub const @"const": u32 = 0x8;
};

pub const SelectionControl = struct {
    pub const none: u32 = 0x0;
    pub const flatten: u32 = 0x1;
    pub const dont_flatten: u32 = 0x2;
};

pub const LoopControl = struct {
    pub const none: u32 = 0x0;
    pub const unroll: u32 = 0x1;
    pub const dont_unroll: u32 = 0x2;
};

/// Core SPIR-V 1.3 opcodes required for vertex, fragment, and compute modules.
pub const Op = enum(u16) {
    nop = 0,
    undef = 1,
    source_continued = 2,
    source = 3,
    source_extension = 4,
    name = 5,
    member_name = 6,
    string = 7,
    line = 8,
    extension = 10,
    ext_inst_import = 11,
    ext_inst = 12,
    memory_model = 14,
    entry_point = 15,
    execution_mode = 16,
    capability = 17,
    type_void = 19,
    type_bool = 20,
    type_int = 21,
    type_float = 22,
    type_vector = 23,
    type_matrix = 24,
    type_image = 25,
    type_sampler = 26,
    type_sampled_image = 27,
    type_array = 28,
    type_runtime_array = 29,
    type_struct = 30,
    type_pointer = 32,
    type_function = 33,
    constant_true = 41,
    constant_false = 42,
    constant = 43,
    constant_composite = 44,
    constant_null = 46,
    spec_constant_true = 48,
    spec_constant_false = 49,
    spec_constant = 50,
    spec_constant_composite = 51,
    spec_constant_op = 52,
    function = 54,
    function_parameter = 55,
    function_end = 56,
    function_call = 57,
    variable = 59,
    load = 61,
    store = 62,
    access_chain = 65,
    in_bounds_access_chain = 66,
    ptr_access_chain = 67,
    array_length = 68,
    decorate = 71,
    member_decorate = 72,
    vector_extract_dynamic = 77,
    vector_insert_dynamic = 78,
    vector_shuffle = 79,
    composite_construct = 80,
    composite_extract = 81,
    composite_insert = 82,
    copy_object = 83,
    transpose = 84,
    sampled_image = 86,
    image_sample_implicit_lod = 87,
    image_sample_explicit_lod = 88,
    image_sample_dref_implicit_lod = 89,
    image_sample_dref_explicit_lod = 90,
    image_fetch = 95,
    image_gather = 96,
    image_dref_gather = 97,
    image_read = 98,
    image_write = 99,
    image_query_size_lod = 103,
    image_query_size = 104,
    image_query_levels = 106,
    image_query_samples = 107,
    convert_f_to_u = 109,
    convert_f_to_s = 110,
    convert_s_to_f = 111,
    convert_u_to_f = 112,
    u_convert = 113,
    s_convert = 114,
    f_convert = 115,
    bitcast = 124,
    s_negate = 126,
    f_negate = 127,
    i_add = 128,
    f_add = 129,
    i_sub = 130,
    f_sub = 131,
    i_mul = 132,
    f_mul = 133,
    u_div = 134,
    s_div = 135,
    f_div = 136,
    u_mod = 137,
    s_rem = 138,
    s_mod = 139,
    f_rem = 140,
    f_mod = 141,
    vector_times_scalar = 142,
    matrix_times_scalar = 143,
    vector_times_matrix = 144,
    matrix_times_vector = 145,
    matrix_times_matrix = 146,
    outer_product = 147,
    dot = 148,
    any = 154,
    all = 155,
    logical_equal = 164,
    logical_not_equal = 165,
    logical_or = 166,
    logical_and = 167,
    logical_not = 168,
    select = 169,
    i_equal = 170,
    i_not_equal = 171,
    u_greater_than = 172,
    s_greater_than = 173,
    u_greater_than_equal = 174,
    s_greater_than_equal = 175,
    u_less_than = 176,
    s_less_than = 177,
    u_less_than_equal = 178,
    s_less_than_equal = 179,
    f_ord_equal = 180,
    f_ord_not_equal = 182,
    f_ord_less_than = 184,
    f_ord_greater_than = 186,
    f_ord_less_than_equal = 188,
    f_ord_greater_than_equal = 190,
    shift_right_logical = 194,
    shift_right_arithmetic = 195,
    shift_left_logical = 196,
    bitwise_or = 197,
    bitwise_xor = 198,
    bitwise_and = 199,
    not = 200,
    dpdx = 207,
    dpdy = 208,
    fwidth = 209,
    control_barrier = 224,
    memory_barrier = 225,
    atomic_load = 227,
    atomic_store = 228,
    atomic_exchange = 229,
    atomic_compare_exchange = 230,
    atomic_i_increment = 232,
    atomic_i_decrement = 233,
    atomic_i_add = 234,
    atomic_i_sub = 235,
    atomic_s_min = 236,
    atomic_u_min = 237,
    atomic_s_max = 238,
    atomic_u_max = 239,
    atomic_and = 240,
    atomic_or = 241,
    atomic_xor = 242,
    phi = 245,
    loop_merge = 246,
    selection_merge = 247,
    label = 248,
    branch = 249,
    branch_conditional = 250,
    switch_op = 251,
    kill = 252,
    @"return" = 253,
    return_value = 254,
    @"unreachable" = 255,
    no_line = 317,
    execution_mode_id = 331,
    decorate_id = 332,
    terminate_invocation = 4416,
    type_cooperative_matrix_khr = 4456,
    type_ray_query_khr = 4472,
    type_acceleration_structure_khr = 5341,
    demote_to_helper_invocation = 5380,
    _,
};

/// `GLSL.std.450` extended instruction opcodes.
pub const GlslStd450 = enum(u32) {
    f_abs = 4,
    f_sign = 6,
    floor = 8,
    ceil = 9,
    fract = 10,
    sin = 13,
    cos = 14,
    pow = 26,
    exp = 27,
    log = 28,
    sqrt = 31,
    inverse_sqrt = 32,
    f_min = 37,
    f_max = 40,
    f_clamp = 43,
    f_mix = 46,
    step = 48,
    smooth_step = 49,
    length = 66,
    distance = 67,
    cross = 68,
    normalize = 69,
    reflect = 71,
    _,
};

/// Compute word length of a NUL-terminated UTF-8 literal string in SPIR-V.
pub fn stringWordCount(s: []const u8) u16 {
    return @intCast((s.len + 1 + 3) / 4);
}

test "SPIR-V instruction word encoding round-trips cleanly" {
    const word = encodeOp(4, .entry_point);
    try std.testing.expectEqual(@as(u16, 4), decodeWordCount(word));
    try std.testing.expectEqual(@intFromEnum(Op.entry_point), decodeOpcode(word));
    try std.testing.expectEqual(@as(u16, 2), stringWordCount("main"));
    try std.testing.expectEqual(@as(u16, 3), stringWordCount("GLSL.std.450"[0..8]));
}
