//! Comprehensive wgpu-aligned FeatureSet, GranularLimits, DownlevelFlags,
//! FormatCapabilities, QueueFamilyInfo, and AdapterInfo.
const std = @import("std");
const shader_valid = @import("../shader/valid.zig");

/// Negotiable GPU features covering WebGPU core optional features, native
/// wgpu extensions, and individually-gated experimental capabilities.
pub const FeatureSet = packed struct(u64) {
    // WebGPU optional features
    depth_clip_control: bool = false,
    depth32float_stencil8: bool = false,
    timestamp_query: bool = false,
    texture_compression_bc: bool = false,
    texture_compression_etc2: bool = false,
    texture_compression_astc: bool = false,
    indirect_first_instance: bool = false,
    shader_f16: bool = false,
    rg11b10ufloat_renderable: bool = false,
    bgra8unorm_storage: bool = false,
    float32_filterable: bool = false,
    dual_source_blending: bool = false,
    clip_distances: bool = false,
    subgroup: bool = false,
    primitive_index: bool = false,
    texture_formats_tier1: bool = false,
    texture_formats_tier2: bool = false,

    // Native wgpu features
    timestamp_query_inside_encoders: bool = false,
    timestamp_query_inside_passes: bool = false,
    pipeline_statistics_query: bool = false,
    mappable_primary_buffers: bool = false,
    texture_binding_array: bool = false,
    buffer_binding_array: bool = false,
    storage_resource_binding_array: bool = false,
    non_uniform_indexing: bool = false,
    partially_bound_binding_array: bool = false,
    multi_draw_indirect: bool = false,
    multi_draw_indirect_count: bool = false,
    immediates: bool = false,
    address_mode_clamp_to_border: bool = false,
    polygon_mode_line: bool = false,
    polygon_mode_point: bool = false,
    conservative_rasterization: bool = false,
    vertex_writable_storage: bool = false,
    clear_texture: bool = false,
    multiview: bool = false,
    shader_f64: bool = false,
    shader_i16: bool = false,
    shader_int64: bool = false,
    shader_early_depth_test: bool = false,
    subgroup_vertex: bool = false,
    subgroup_barrier: bool = false,
    pipeline_cache: bool = false,
    external_texture: bool = false,
    shader_int64_atomic_min_max: bool = false,
    shader_int64_atomic_all_ops: bool = false,
    shader_float32_atomic: bool = false,
    texture_atomic: bool = false,
    texture_format_16bit_norm: bool = false,
    shader_barycentrics: bool = false,
    shader_draw_index: bool = false,
    independent_blend: bool = false,

    // Experimental features — tracked individually and never faked on incapable hardware
    experimental_mesh_shader: bool = false,
    experimental_mesh_shader_multiview: bool = false,
    experimental_mesh_shader_points: bool = false,
    experimental_ray_query: bool = false,
    experimental_ray_tracing_pipelines: bool = false,
    experimental_ray_hit_vertex_return: bool = false,
    experimental_cooperative_matrix: bool = false,
    experimental_passthrough_shaders: bool = false,

    _pad: u4 = 0,

    pub const empty: FeatureSet = .{};

    pub fn bits(self: FeatureSet) u64 {
        return @bitCast(self);
    }

    pub fn fromBits(raw: u64) FeatureSet {
        return @bitCast(raw);
    }

    pub fn contains(self: FeatureSet, required: FeatureSet) bool {
        return (self.bits() & required.bits()) == required.bits();
    }

    pub fn missing(self: FeatureSet, required: FeatureSet) FeatureSet {
        return fromBits(required.bits() & ~self.bits());
    }

    pub fn unionWith(self: FeatureSet, other: FeatureSet) FeatureSet {
        return fromBits(self.bits() | other.bits());
    }

    pub fn intersectWith(self: FeatureSet, other: FeatureSet) FeatureSet {
        return fromBits(self.bits() & other.bits());
    }

    pub fn isEmpty(self: FeatureSet) bool {
        return self.bits() == 0;
    }

    /// Maps enabled device features and downlevel flags to `gpu.shader.valid.Capabilities`
    /// (Zig equivalent of `wgpu_naga_bridge::features_to_naga_capabilities`).
    pub fn toShaderCapabilities(self: FeatureSet, dl: DownlevelFlags) shader_valid.Capabilities {
        return .{
            .immediates = self.immediates,
            .float64 = self.shader_f64,
            .primitive_index = self.primitive_index,
            .texture_and_sampler_binding_array = self.texture_binding_array,
            .buffer_binding_array = self.buffer_binding_array,
            .storage_texture_binding_array = self.texture_binding_array and self.storage_resource_binding_array,
            .storage_buffer_binding_array = self.buffer_binding_array and self.storage_resource_binding_array,
            .clip_distances = self.clip_distances,
            .storage_texture_16bit_norm_formats = self.texture_format_16bit_norm,
            .multiview = self.multiview,
            .early_depth_test = self.shader_early_depth_test,
            .multisampled_shading = dl.multisampled_shading,
            .ray_query = self.experimental_ray_query,
            .dual_source_blending = self.dual_source_blending,
            .cube_array_textures = dl.cube_array_textures,
            .shader_int64 = self.shader_int64,
            .subgroup = self.subgroup or self.subgroup_vertex,
            .subgroup_barrier = self.subgroup_barrier,
            .subgroup_vertex_stage = self.subgroup_vertex,
            .shader_int64_atomic_min_max = self.shader_int64_atomic_min_max or self.shader_int64_atomic_all_ops,
            .shader_int64_atomic_all_ops = self.shader_int64_atomic_all_ops,
            .shader_float32_atomic = self.shader_float32_atomic,
            .texture_atomic = self.texture_atomic,
            .ray_hit_vertex_position = self.experimental_ray_hit_vertex_return,
            .shader_float16 = self.shader_f16,
            .texture_external = self.external_texture,
            .shader_barycentrics = self.shader_barycentrics,
            .mesh_shader = self.experimental_mesh_shader,
            .mesh_shader_point_topology = self.experimental_mesh_shader_points,
            .non_uniform_indexing = self.non_uniform_indexing,
            .cooperative_matrix = self.experimental_cooperative_matrix,
            .ray_tracing_pipeline = self.experimental_ray_tracing_pipelines,
            .draw_index = self.shader_draw_index,
            .linear_interpolation = dl.linear_interpolation,
        };
    }

    pub fn formatMissing(self: FeatureSet, buf: []u8) []const u8 {
        var stream = std.Io.Writer.fixed(buf);
        var first = true;
        const info = @typeInfo(FeatureSet).@"struct";
        inline for (info.field_names, info.field_types) |name, FType| {
            if (FType == bool and @field(self, name)) {
                if (!first) stream.writeAll(", ") catch break;
                stream.writeAll(name) catch break;
                first = false;
            }
        }
        return stream.buffered();
    }
};

/// Granular device limits aligned with `wgpu_types::Limits`.
pub const GranularLimits = struct {
    max_texture_dimension_1d: u32 = 8192,
    max_texture_dimension_2d: u32 = 8192,
    max_texture_dimension_3d: u32 = 2048,
    max_texture_array_layers: u32 = 256,
    max_bind_groups: u32 = 4,
    max_bindings_per_bind_group: u32 = 1000,
    max_dynamic_uniform_buffers_per_pipeline_layout: u32 = 8,
    max_dynamic_storage_buffers_per_pipeline_layout: u32 = 4,
    max_sampled_textures_per_shader_stage: u32 = 16,
    max_samplers_per_shader_stage: u32 = 16,
    max_storage_buffers_per_shader_stage: u32 = 8,
    max_storage_textures_per_shader_stage: u32 = 4,
    max_uniform_buffers_per_shader_stage: u32 = 12,
    max_binding_array_elements_per_shader_stage: u32 = 0,
    max_uniform_buffer_binding_size: u32 = 65536,
    max_storage_buffer_binding_size: u32 = 128 << 20,
    max_vertex_buffers: u32 = 8,
    max_buffer_size: u64 = 256 << 20,
    max_vertex_attributes: u32 = 16,
    max_vertex_buffer_array_stride: u32 = 2048,
    max_inter_stage_shader_variables: u32 = 16,
    min_uniform_buffer_offset_alignment: u32 = 256,
    min_storage_buffer_offset_alignment: u32 = 256,
    max_color_attachments: u32 = 8,
    max_color_attachment_bytes_per_sample: u32 = 32,
    max_compute_workgroup_storage_size: u32 = 16384,
    max_compute_invocations_per_workgroup: u32 = 256,
    max_compute_workgroup_size_x: u32 = 256,
    max_compute_workgroup_size_y: u32 = 256,
    max_compute_workgroup_size_z: u32 = 64,
    max_compute_workgroups_per_dimension: u32 = 65535,
    max_immediate_size: u32 = 0,
    max_non_sampler_bindings: u32 = 1_000_000,
    min_subgroup_size: u32 = 0,
    max_subgroup_size: u32 = 0,
    max_task_workgroup_total_count: u32 = 0,
    max_mesh_output_vertices: u32 = 0,
    max_mesh_output_primitives: u32 = 0,

    pub fn defaultWebgpu() GranularLimits {
        return .{};
    }

    pub fn downlevelDefaults() GranularLimits {
        var l: GranularLimits = .{};
        l.max_texture_dimension_1d = 2048;
        l.max_texture_dimension_2d = 2048;
        l.max_texture_dimension_3d = 256;
        l.max_texture_array_layers = 256;
        l.max_storage_buffers_per_shader_stage = 4;
        l.max_storage_textures_per_shader_stage = 4;
        l.max_color_attachments = 4;
        l.max_compute_workgroup_storage_size = 16352;
        l.max_compute_invocations_per_workgroup = 256;
        return l;
    }

    pub fn downlevelWebgl2Defaults() GranularLimits {
        var l = downlevelDefaults();
        l.max_storage_buffers_per_shader_stage = 0;
        l.max_storage_textures_per_shader_stage = 0;
        l.max_dynamic_storage_buffers_per_pipeline_layout = 0;
        l.max_compute_workgroup_storage_size = 0;
        l.max_compute_invocations_per_workgroup = 0;
        l.max_compute_workgroup_size_x = 0;
        l.max_compute_workgroup_size_y = 0;
        l.max_compute_workgroup_size_z = 0;
        l.max_compute_workgroups_per_dimension = 0;
        return l;
    }

    pub const Violation = struct {
        field: []const u8,
        requested: u64,
        supported: u64,
    };

    /// Checks whether `self` (adapter supported limits) satisfies every limit in `required`.
    /// For `min_*` alignment limits, smaller requested alignment is stricter (`supported <= required`).
    /// For `max_*` limits, larger requested limit is stricter (`required <= supported`).
    pub fn checkSatisfies(self: GranularLimits, required: GranularLimits) ?Violation {
        inline for (@typeInfo(GranularLimits).@"struct".field_names) |name| {
            const sup: u64 = @intCast(@field(self, name));
            const req: u64 = @intCast(@field(required, name));
            if (comptime std.mem.startsWith(u8, name, "min_")) {
                if (req > 0 and sup > req) {
                    return .{ .field = name, .requested = req, .supported = sup };
                }
            } else {
                if (req > sup) {
                    return .{ .field = name, .requested = req, .supported = sup };
                }
            }
        }
        return null;
    }
};

/// Downlevel capability flags aligned with `wgpu_types::DownlevelFlags`.
pub const DownlevelFlags = packed struct(u32) {
    compute_shaders: bool = true,
    fragment_writable_storage: bool = true,
    indirect_execution: bool = true,
    base_vertex: bool = true,
    read_only_depth_stencil: bool = true,
    non_power_of_two_mipmapped_textures: bool = true,
    cube_array_textures: bool = true,
    comparison_samplers: bool = true,
    independent_blend: bool = true,
    vertex_storage: bool = true,
    anisotropic_filtering: bool = true,
    fragment_storage: bool = true,
    multisampled_shading: bool = true,
    depth_texture_and_buffer_copies: bool = true,
    webgpu_texture_format_support: bool = true,
    buffer_bindings_not_16_byte_aligned: bool = true,
    unrestricted_index_buffer: bool = true,
    full_draw_index_uint32: bool = true,
    depth_bias_clamp: bool = true,
    view_formats: bool = true,
    unrestricted_external_texture_copies: bool = true,
    surface_view_formats: bool = true,
    non_guaranteed_color_attachment_formats: bool = true,
    blend_operation_min_max: bool = true,
    linear_interpolation: bool = true,
    unrestricted_pointer_parameters: bool = true,
    _pad: u6 = 0,

    pub const webgpu_compliant: DownlevelFlags = .{};
    pub const webgl2: DownlevelFlags = .{
        .compute_shaders = false,
        .fragment_writable_storage = false,
        .indirect_execution = false,
        .base_vertex = false,
        .cube_array_textures = false,
        .independent_blend = false,
        .vertex_storage = false,
        .fragment_storage = false,
        .multisampled_shading = false,
        .unrestricted_index_buffer = false,
        .linear_interpolation = false,
    };
};

pub const DownlevelCapabilities = struct {
    flags: DownlevelFlags = .webgpu_compliant,
    shader_model: enum { sm2, sm4, sm5 } = .sm5,

    pub fn isWebgpuCompliant(self: DownlevelCapabilities) bool {
        const expected: u32 = @bitCast(DownlevelFlags.webgpu_compliant);
        const actual: u32 = @bitCast(self.flags);
        return (actual & expected) == expected and self.shader_model == .sm5;
    }
};

pub const DeviceType = enum {
    discrete_gpu,
    integrated_gpu,
    virtual_gpu,
    cpu,
    other,
};

pub const PowerPreference = enum {
    none,
    low_power,
    high_performance,
};

pub const QueueFamilyInfo = struct {
    index: u32,
    graphics: bool = false,
    compute: bool = false,
    transfer: bool = false,
    present: bool = false,
    queue_count: u32 = 1,
    timestamp_valid_bits: u32 = 0,
};

pub const AdapterInfo = struct {
    name: [256]u8 = @splat(0),
    driver: [128]u8 = @splat(0),
    driver_info: [256]u8 = @splat(0),
    vendor_id: u32 = 0,
    device_id: u32 = 0,
    device_type: DeviceType = .other,
    api_version: u32 = 0,
    timestamp_period_ns: f32 = 0,
    is_fallback: bool = false,

    pub fn nameSlice(self: *const AdapterInfo) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }

    pub fn driverSlice(self: *const AdapterInfo) []const u8 {
        return std.mem.sliceTo(&self.driver, 0);
    }

    pub fn driverInfoSlice(self: *const AdapterInfo) []const u8 {
        return std.mem.sliceTo(&self.driver_info, 0);
    }
};

test "FeatureSet negotiation and GranularLimits validation catch unsupported features and limits accurately" {
    const supported: FeatureSet = .{ .timestamp_query = true, .subgroup = true };
    const ok_req: FeatureSet = .{ .timestamp_query = true };
    const bad_req: FeatureSet = .{ .timestamp_query = true, .experimental_mesh_shader = true, .experimental_ray_query = true };

    try std.testing.expect(supported.contains(ok_req));
    try std.testing.expect(!supported.contains(bad_req));
    const miss = supported.missing(bad_req);
    try std.testing.expect(miss.experimental_mesh_shader and miss.experimental_ray_query and !miss.timestamp_query);

    var buf: [128]u8 = undefined;
    const text = miss.formatMissing(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "experimental_mesh_shader") != null);

    var sup_lim = GranularLimits.defaultWebgpu();
    sup_lim.min_uniform_buffer_offset_alignment = 256;
    var req_lim = GranularLimits.defaultWebgpu();
    req_lim.max_bind_groups = 8;
    const viol = sup_lim.checkSatisfies(req_lim) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("max_bind_groups", viol.field);

    req_lim = GranularLimits.defaultWebgpu();
    req_lim.min_uniform_buffer_offset_alignment = 64; // stricter than 256
    const viol_align = sup_lim.checkSatisfies(req_lim) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("min_uniform_buffer_offset_alignment", viol_align.field);
}
