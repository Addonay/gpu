//! Individually feature-gated experimental GPU capabilities:
//! - Mesh / Task shaders (`experimental_mesh_shader`)
//! - Acceleration structures (BLAS/TLAS build, update, compact) & Ray Query (`experimental_ray_query`)
//! - Ray tracing pipelines (`experimental_ray_tracing_pipelines`)
//! - Cooperative matrices (`experimental_cooperative_matrix`)
//!
//! Every entry point checks the negotiated `FeatureSet` on the owning device
//! and deterministically fails with `error.FeatureNotEnabled` on incapable devices.
const std = @import("std");
const gpu = @import("../root.zig");
const caps = @import("capabilities.zig");

pub const ExperimentalError = error{
    FeatureNotEnabled,
    InvalidDescriptor,
    BuildFlagMismatch,
    WrongDevice,
    OutOfMemory,
};

// ---------------------------------------------------------------- Mesh Shaders

pub const MeshPipelineDesc = struct {
    task_shader: ?gpu.Shader = null,
    mesh_shader: gpu.Shader,
    fragment_shader: ?gpu.Shader = null,
    multiview_mask: u32 = 0,
    point_topology: bool = false,
};

pub fn validateMeshPipeline(features: caps.FeatureSet, desc: MeshPipelineDesc) ExperimentalError!void {
    if (!features.experimental_mesh_shader) return error.FeatureNotEnabled;
    if (desc.multiview_mask != 0 and !features.experimental_mesh_shader_multiview) return error.FeatureNotEnabled;
    if (desc.point_topology and !features.experimental_mesh_shader_points) return error.FeatureNotEnabled;
    if (desc.mesh_shader == .invalid) return error.InvalidDescriptor;
}

pub fn validateDrawMeshTasks(features: caps.FeatureSet, limits: caps.GranularLimits, x: u32, y: u32, z: u32) ExperimentalError!void {
    if (!features.experimental_mesh_shader) return error.FeatureNotEnabled;
    const total = @as(u64, x) * @as(u64, y) * @as(u64, z);
    if (limits.max_task_workgroup_total_count > 0 and total > limits.max_task_workgroup_total_count) {
        return error.InvalidDescriptor;
    }
}

// ---------------------------------------------------------------- Acceleration Structures & Ray Tracing

pub const AccelBuildFlags = packed struct(u8) {
    allow_update: bool = false,
    allow_compaction: bool = false,
    prefer_fast_trace: bool = false,
    prefer_fast_build: bool = false,
    low_memory: bool = false,
    allow_ray_hit_vertex_return: bool = false,
    _pad: u2 = 0,
};

pub const BlasTriangleGeometryDesc = struct {
    vertex_format: gpu.VertexFormat = .float3,
    vertex_count: u32,
    index_format: ?gpu.IndexType = null,
    index_count: u32 = 0,
};

pub const BlasDescriptor = struct {
    label: ?[]const u8 = null,
    flags: AccelBuildFlags = .{},
    geometries: []const BlasTriangleGeometryDesc,
};

pub const Blas = struct {
    id: u64,
    device_identity: u32,
    flags: AccelBuildFlags,
    geometry_count: u32,
    built: bool = false,
    compacted: bool = false,

    var next_id: std.atomic.Value(u32) = .init(1);

    pub fn init(device_identity: u32, features: caps.FeatureSet, desc: BlasDescriptor) ExperimentalError!Blas {
        if (!features.experimental_ray_query and !features.experimental_ray_tracing_pipelines) {
            return error.FeatureNotEnabled;
        }
        if (desc.flags.allow_ray_hit_vertex_return and !features.experimental_ray_hit_vertex_return) {
            return error.FeatureNotEnabled;
        }
        if (desc.geometries.len == 0) return error.InvalidDescriptor;
        for (desc.geometries) |g| {
            if (g.vertex_count == 0) return error.InvalidDescriptor;
            if (g.index_format != null and g.index_count == 0) return error.InvalidDescriptor;
        }
        return .{
            .id = next_id.fetchAdd(1, .monotonic),
            .device_identity = device_identity,
            .flags = desc.flags,
            .geometry_count = @intCast(desc.geometries.len),
        };
    }

    pub fn markBuilt(self: *Blas) void {
        self.built = true;
    }

    pub fn validateUpdate(self: *const Blas) ExperimentalError!void {
        if (!self.built or !self.flags.allow_update) return error.BuildFlagMismatch;
    }

    pub fn compact(self: *Blas) ExperimentalError!void {
        if (!self.built or !self.flags.allow_compaction) return error.BuildFlagMismatch;
        self.compacted = true;
    }
};

pub const TlasInstance = struct {
    blas_id: u64,
    transform: [12]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 },
    custom_data: u24 = 0,
    mask: u8 = 0xFF,
};

pub const TlasDescriptor = struct {
    label: ?[]const u8 = null,
    max_instances: u32,
    flags: AccelBuildFlags = .{},
};

pub const Tlas = struct {
    id: u64,
    device_identity: u32,
    max_instances: u32,
    flags: AccelBuildFlags,
    instances: std.ArrayList(TlasInstance) = .empty,
    built: bool = false,

    var next_id: std.atomic.Value(u32) = .init(1);

    pub fn init(device_identity: u32, features: caps.FeatureSet, desc: TlasDescriptor) ExperimentalError!Tlas {
        if (!features.experimental_ray_query and !features.experimental_ray_tracing_pipelines) {
            return error.FeatureNotEnabled;
        }
        if (desc.max_instances == 0) return error.InvalidDescriptor;
        return .{
            .id = next_id.fetchAdd(1, .monotonic),
            .device_identity = device_identity,
            .max_instances = desc.max_instances,
            .flags = desc.flags,
        };
    }

    pub fn deinit(self: *Tlas, allocator: std.mem.Allocator) void {
        self.instances.deinit(allocator);
        self.* = undefined;
    }

    pub fn setInstances(self: *Tlas, allocator: std.mem.Allocator, list: []const TlasInstance) ExperimentalError!void {
        if (list.len > self.max_instances) return error.InvalidDescriptor;
        self.instances.clearRetainingCapacity();
        try self.instances.appendSlice(allocator, list);
    }
};

pub const RayTracingPipelineDesc = struct {
    raygen_shader: gpu.Shader,
    miss_shaders: []const gpu.Shader = &.{},
    closest_hit_shaders: []const gpu.Shader = &.{},
    max_recursion_depth: u32 = 1,
};

pub fn validateRayTracingPipeline(features: caps.FeatureSet, desc: RayTracingPipelineDesc) ExperimentalError!void {
    if (!features.experimental_ray_tracing_pipelines) return error.FeatureNotEnabled;
    if (desc.raygen_shader == .invalid or desc.max_recursion_depth == 0) return error.InvalidDescriptor;
}

// ---------------------------------------------------------------- Cooperative Matrix

pub const CooperativeScalarType = enum { f16, f32, i8, u8, i32, u32 };

pub const CooperativeMatrixProperties = struct {
    m_size: u32,
    n_size: u32,
    k_size: u32,
    a_type: CooperativeScalarType,
    b_type: CooperativeScalarType,
    c_type: CooperativeScalarType,
    result_type: CooperativeScalarType,
    saturating_accumulation: bool = false,
};

pub fn validateCooperativeMatrix(features: caps.FeatureSet, props: CooperativeMatrixProperties) ExperimentalError!void {
    if (!features.experimental_cooperative_matrix) return error.FeatureNotEnabled;
    if (props.m_size == 0 or props.n_size == 0 or props.k_size == 0) return error.InvalidDescriptor;
}

// ---------------------------------------------------------------- tests

test "experimental features reject deterministically when disabled and validate contracts when enabled" {
    const alloc = std.testing.allocator;

    // 1. Disabled feature gates must all fail with error.FeatureNotEnabled.
    try std.testing.expectError(error.FeatureNotEnabled, validateDrawMeshTasks(.empty, .defaultWebgpu(), 1, 1, 1));
    try std.testing.expectError(error.FeatureNotEnabled, Blas.init(1, .empty, .{ .geometries = &.{.{ .vertex_count = 3 }} }));
    try std.testing.expectError(error.FeatureNotEnabled, Tlas.init(1, .empty, .{ .max_instances = 4 }));
    try std.testing.expectError(error.FeatureNotEnabled, validateRayTracingPipeline(.empty, .{ .raygen_shader = @enumFromInt(1) }));
    try std.testing.expectError(error.FeatureNotEnabled, validateCooperativeMatrix(.empty, .{
        .m_size = 16,
        .n_size = 16,
        .k_size = 16,
        .a_type = .f16,
        .b_type = .f16,
        .c_type = .f32,
        .result_type = .f32,
    }));

    // 2. Enabled features validate build/update/compaction & descriptor rules.
    const rt_features: caps.FeatureSet = .{
        .experimental_mesh_shader = true,
        .experimental_ray_query = true,
        .experimental_ray_tracing_pipelines = true,
        .experimental_cooperative_matrix = true,
    };
    try validateDrawMeshTasks(rt_features, .defaultWebgpu(), 4, 1, 1);

    var blas = try Blas.init(1, rt_features, .{
        .flags = .{ .allow_compaction = true, .allow_update = false },
        .geometries = &.{.{ .vertex_count = 36 }},
    });
    try std.testing.expectError(error.BuildFlagMismatch, blas.compact()); // not built yet
    blas.markBuilt();
    try std.testing.expectError(error.BuildFlagMismatch, blas.validateUpdate()); // allow_update == false
    try blas.compact();
    try std.testing.expect(blas.compacted);

    var tlas = try Tlas.init(1, rt_features, .{ .max_instances = 2 });
    defer tlas.deinit(alloc);
    try tlas.setInstances(alloc, &.{.{ .blas_id = blas.id }});
    try std.testing.expectEqual(@as(usize, 1), tlas.instances.items.len);

    try validateCooperativeMatrix(rt_features, .{
        .m_size = 16,
        .n_size = 16,
        .k_size = 16,
        .a_type = .f16,
        .b_type = .f16,
        .c_type = .f32,
        .result_type = .f32,
    });
}
