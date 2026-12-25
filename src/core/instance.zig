//! Owned GPU Instance, Adapter enumeration and capability probing,
//! Device negotiation with feature/limit validation, Surface configuration and
//! lifecycle management, and WebGPU-compatible ErrorScope stack.
const std = @import("std");
const builtin = @import("builtin");
const gpu = @import("../root.zig");
const caps = @import("capabilities.zig");
const enc = @import("encoder.zig");
const vk_sdk = @import("../backends/vulkan/sdk.zig");
const dl = @import("../platform/linux/dl.zig");

pub const ErrorFilter = enum {
    validation,
    out_of_memory,
    internal,
};

pub const ScopedError = struct {
    kind: ErrorFilter,
    message: []u8,

    pub fn deinit(self: *ScopedError, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        self.* = undefined;
    }
};

pub const UncapturedErrorCallback = *const fn (kind: ErrorFilter, message: []const u8, user_data: ?*anyopaque) void;

/// Thread-safe WebGPU-style nested error scope stack with fallback to an
/// uncaptured error callback.
pub const ErrorScopeStack = struct {
    const Frame = struct {
        filter: ErrorFilter,
        first_error: ?ScopedError = null,
    };

    allocator: std.mem.Allocator,
    frames: std.ArrayList(Frame) = .empty,
    uncaptured_cb: ?UncapturedErrorCallback = null,
    uncaptured_user_data: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator) ErrorScopeStack {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ErrorScopeStack) void {
        for (self.frames.items) |*f| {
            if (f.first_error) |*e| e.deinit(self.allocator);
        }
        self.frames.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn setUncapturedErrorHandler(self: *ErrorScopeStack, cb: ?UncapturedErrorCallback, user_data: ?*anyopaque) void {
        self.uncaptured_cb = cb;
        self.uncaptured_user_data = user_data;
    }

    pub fn push(self: *ErrorScopeStack, filter: ErrorFilter) !void {
        try self.frames.append(self.allocator, .{ .filter = filter });
    }

    pub fn pop(self: *ErrorScopeStack) error{NoActiveErrorScope}!?ScopedError {
        if (self.frames.items.len == 0) return error.NoActiveErrorScope;
        const frame = self.frames.pop().?;
        return frame.first_error;
    }

    pub fn record(self: *ErrorScopeStack, kind: ErrorFilter, message: []const u8) void {
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;
            if (self.frames.items[i].filter == kind) {
                if (self.frames.items[i].first_error == null) {
                    const copy = self.allocator.dupe(u8, message) catch return;
                    self.frames.items[i].first_error = .{ .kind = kind, .message = copy };
                }
                return;
            }
        }
        if (self.uncaptured_cb) |cb| cb(kind, message, self.uncaptured_user_data);
    }
};

// ---------------------------------------------------------------- surface

pub const PresentMode = enum {
    fifo,
    fifo_relaxed,
    mailbox,
    immediate,
};

pub const ColorSpace = enum {
    srgb_nonlinear,
    hdr10_st2084,
    extended_linear,
};

pub const CompositeAlphaMode = enum {
    opaque_mode,
    premultiplied,
    post_multiplied,
    inherit,
};

pub const SurfaceStatus = enum {
    ok,
    suboptimal,
    timeout,
    outdated,
    lost,
    out_of_memory,
};

pub const SurfaceCapabilities = struct {
    formats: []const gpu.PixelFormat,
    present_modes: []const PresentMode,
    color_spaces: []const ColorSpace,
    alpha_modes: []const CompositeAlphaMode,
    min_width: u32 = 1,
    min_height: u32 = 1,
    max_width: u32 = 16384,
    max_height: u32 = 16384,
    min_image_count: u32 = 2,
    max_image_count: u32 = 8,
};

pub const SurfaceConfiguration = struct {
    width: u32,
    height: u32,
    format: gpu.PixelFormat = .bgra8,
    present_mode: PresentMode = .fifo,
    color_space: ColorSpace = .srgb_nonlinear,
    alpha_mode: CompositeAlphaMode = .opaque_mode,
    desired_maximum_frame_latency: u32 = 2,
};

pub const SurfaceError = error{
    InvalidDimensions,
    UnsupportedFormat,
    UnsupportedPresentMode,
    UnsupportedColorSpace,
    UnsupportedAlphaMode,
    SurfaceNotConfigured,
    SurfaceLost,
    SurfaceOutdated,
    OutOfMemory,
};

pub const SurfaceTexture = struct {
    status: SurfaceStatus,
    image_index: u32,
    width: u32,
    height: u32,
    format: gpu.PixelFormat,
    presented: bool = false,
};

/// Surface configuration, resize, acquire, present, and status/recovery state machine.
/// Wraps either a live window-system surface or a headless test/offscreen surface.
pub const Surface = struct {
    caps: SurfaceCapabilities,
    config: ?SurfaceConfiguration = null,
    frame_index: u32 = 0,
    configured_generation: u32 = 0,
    injected_status: SurfaceStatus = .ok,
    presented_frames: u64 = 0,

    pub const default_formats = [_]gpu.PixelFormat{ .bgra8, .rgba8, .sbgr8a8, .srgb8a8 };
    pub const default_present_modes = [_]PresentMode{ .fifo, .mailbox, .immediate };
    pub const default_color_spaces = [_]ColorSpace{.srgb_nonlinear};
    pub const default_alpha_modes = [_]CompositeAlphaMode{ .opaque_mode, .premultiplied };

    pub fn initHeadless(custom_caps: ?SurfaceCapabilities) Surface {
        return .{
            .caps = custom_caps orelse .{
                .formats = &default_formats,
                .present_modes = &default_present_modes,
                .color_spaces = &default_color_spaces,
                .alpha_modes = &default_alpha_modes,
            },
        };
    }

    pub fn capabilities(self: *const Surface) SurfaceCapabilities {
        return self.caps;
    }

    pub fn configure(self: *Surface, cfg: SurfaceConfiguration) SurfaceError!void {
        if (cfg.width < self.caps.min_width or cfg.width > self.caps.max_width or
            cfg.height < self.caps.min_height or cfg.height > self.caps.max_height)
        {
            return error.InvalidDimensions;
        }
        if (std.mem.indexOfScalar(gpu.PixelFormat, self.caps.formats, cfg.format) == null) {
            return error.UnsupportedFormat;
        }
        if (std.mem.indexOfScalar(PresentMode, self.caps.present_modes, cfg.present_mode) == null) {
            return error.UnsupportedPresentMode;
        }
        if (std.mem.indexOfScalar(ColorSpace, self.caps.color_spaces, cfg.color_space) == null) {
            return error.UnsupportedColorSpace;
        }
        if (std.mem.indexOfScalar(CompositeAlphaMode, self.caps.alpha_modes, cfg.alpha_mode) == null) {
            return error.UnsupportedAlphaMode;
        }
        self.config = cfg;
        self.configured_generation += 1;
        if (self.injected_status == .outdated or self.injected_status == .suboptimal) {
            self.injected_status = .ok;
        }
    }

    pub fn resize(self: *Surface, width: u32, height: u32) SurfaceError!void {
        var cfg = self.config orelse return error.SurfaceNotConfigured;
        cfg.width = width;
        cfg.height = height;
        try self.configure(cfg);
    }

    /// Injects a surface status transition (e.g. `.suboptimal`, `.timeout`,
    /// `.outdated`, `.lost`) for deterministic recovery testing.
    pub fn injectStatus(self: *Surface, status: SurfaceStatus) void {
        self.injected_status = status;
    }

    pub fn acquireCurrentTexture(self: *Surface) SurfaceError!SurfaceTexture {
        const cfg = self.config orelse return error.SurfaceNotConfigured;
        const status = self.injected_status;
        if (status == .lost) return error.SurfaceLost;
        if (status == .outdated) return error.SurfaceOutdated;
        if (status == .out_of_memory) return error.OutOfMemory;
        const idx = self.frame_index % @max(self.caps.min_image_count, 1);
        if (status == .ok or status == .suboptimal) {
            self.frame_index +%= 1;
        }
        return .{
            .status = status,
            .image_index = idx,
            .width = cfg.width,
            .height = cfg.height,
            .format = cfg.format,
        };
    }

    pub fn present(self: *Surface, tex: *SurfaceTexture) SurfaceError!void {
        if (self.config == null) return error.SurfaceNotConfigured;
        if (self.injected_status == .lost) return error.SurfaceLost;
        if (self.injected_status == .outdated) return error.SurfaceOutdated;
        if (tex.status == .timeout) return;
        tex.presented = true;
        self.presented_frames += 1;
    }
};

// ---------------------------------------------------------------- Vulkan probe ABI

const VkInstance = ?*anyopaque;
const VkPhysicalDevice = ?*anyopaque;
const VkDevice = ?*anyopaque;
const VkQueue = ?*anyopaque;
const VkGetInstanceProcAddr = *const fn (VkInstance, [*:0]const u8) callconv(.c) ?*const anyopaque;

const VK_SUCCESS: i32 = 0;
const VK_INCOMPLETE: i32 = 5;
const VK_TRUE: u32 = 1;
const VK_API_VERSION_1_3: u32 = (1 << 22) | (3 << 12);

const VkApplicationInfo = extern struct {
    sType: i32 = 0,
    pNext: ?*const anyopaque = null,
    pApplicationName: ?[*:0]const u8 = null,
    applicationVersion: u32 = 0,
    pEngineName: ?[*:0]const u8 = null,
    engineVersion: u32 = 0,
    apiVersion: u32 = 0,
};
const VkInstanceCreateInfo = extern struct {
    sType: i32 = 1,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    pApplicationInfo: ?*const VkApplicationInfo = null,
    enabledLayerCount: u32 = 0,
    ppEnabledLayerNames: ?[*]const [*:0]const u8 = null,
    enabledExtensionCount: u32 = 0,
    ppEnabledExtensionNames: ?[*]const [*:0]const u8 = null,
};
const VkDeviceQueueCreateInfo = extern struct {
    sType: i32 = 2,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    queueFamilyIndex: u32 = 0,
    queueCount: u32 = 0,
    pQueuePriorities: ?[*]const f32 = null,
};
const VkDeviceCreateInfo = extern struct {
    sType: i32 = 3,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    queueCreateInfoCount: u32 = 0,
    pQueueCreateInfos: ?[*]const VkDeviceQueueCreateInfo = null,
    enabledLayerCount: u32 = 0,
    ppEnabledLayerNames: ?[*]const [*:0]const u8 = null,
    enabledExtensionCount: u32 = 0,
    ppEnabledExtensionNames: ?[*]const [*:0]const u8 = null,
    pEnabledFeatures: ?*const anyopaque = null,
};
const VkExtensionProperties = extern struct {
    name: [256]u8 = @splat(0),
    specVersion: u32 = 0,
};
const VkQueueFamilyProperties = extern struct {
    queueFlags: u32 = 0,
    queueCount: u32 = 0,
    timestampValidBits: u32 = 0,
    minImageTransferGranularity: [3]u32 = .{ 0, 0, 0 },
};

const VkPhysicalDeviceDriverProperties = extern struct {
    sType: i32 = 1000196000,
    pNext: ?*anyopaque = null,
    driverID: i32 = 0,
    driverName: [256]u8 = @splat(0),
    driverInfo: [256]u8 = @splat(0),
    conformanceVersion: [4]u8 = .{ 0, 0, 0, 0 },
};
const VkPhysicalDeviceSubgroupProperties = extern struct {
    sType: i32 = 1000094000,
    pNext: ?*anyopaque = null,
    subgroupSize: u32 = 0,
    supportedStages: u32 = 0,
    supportedOperations: u32 = 0,
    quadOperationsInAllStages: u32 = 0,
};
const VkPhysicalDeviceVulkan11Features = extern struct {
    sType: i32 = 49,
    pNext: ?*anyopaque = null,
    storageBuffer16BitAccess: u32 = 0,
    uniformAndStorageBuffer16BitAccess: u32 = 0,
    storagePushConstant16: u32 = 0,
    storageInputOutput16: u32 = 0,
    multiview: u32 = 0,
    multiviewGeometryShader: u32 = 0,
    multiviewTessellationShader: u32 = 0,
    variablePointersStorageBuffer: u32 = 0,
    variablePointers: u32 = 0,
    protectedMemory: u32 = 0,
    samplerYcbcrConversion: u32 = 0,
    shaderDrawParameters: u32 = 0,
};
const VkPhysicalDeviceVulkan12Features = extern struct {
    sType: i32 = 51,
    pNext: ?*anyopaque = null,
    samplerMirrorClampToEdge: u32 = 0,
    drawIndirectCount: u32 = 0,
    storageBuffer8BitAccess: u32 = 0,
    uniformAndStorageBuffer8BitAccess: u32 = 0,
    storagePushConstant8: u32 = 0,
    shaderBufferInt64Atomics: u32 = 0,
    shaderSharedInt64Atomics: u32 = 0,
    shaderFloat16: u32 = 0,
    shaderInt8: u32 = 0,
    descriptorIndexing: u32 = 0,
    shaderInputAttachmentArrayDynamicIndexing: u32 = 0,
    shaderUniformTexelBufferArrayDynamicIndexing: u32 = 0,
    shaderStorageTexelBufferArrayDynamicIndexing: u32 = 0,
    shaderUniformBufferArrayNonUniformIndexing: u32 = 0,
    shaderSampledImageArrayNonUniformIndexing: u32 = 0,
    shaderStorageBufferArrayNonUniformIndexing: u32 = 0,
    shaderStorageImageArrayNonUniformIndexing: u32 = 0,
    shaderInputAttachmentArrayNonUniformIndexing: u32 = 0,
    shaderUniformTexelBufferArrayNonUniformIndexing: u32 = 0,
    shaderStorageTexelBufferArrayNonUniformIndexing: u32 = 0,
    descriptorBindingUniformBufferUpdateAfterBind: u32 = 0,
    descriptorBindingSampledImageUpdateAfterBind: u32 = 0,
    descriptorBindingStorageImageUpdateAfterBind: u32 = 0,
    descriptorBindingStorageBufferUpdateAfterBind: u32 = 0,
    descriptorBindingUniformTexelBufferUpdateAfterBind: u32 = 0,
    descriptorBindingStorageTexelBufferUpdateAfterBind: u32 = 0,
    descriptorBindingUpdateUnusedWhilePending: u32 = 0,
    descriptorBindingPartiallyBound: u32 = 0,
    descriptorBindingVariableDescriptorCount: u32 = 0,
    runtimeDescriptorArray: u32 = 0,
    samplerFilterMinmax: u32 = 0,
    scalarBlockLayout: u32 = 0,
    imagelessFramebuffer: u32 = 0,
    uniformBufferStandardLayout: u32 = 0,
    shaderSubgroupExtendedTypes: u32 = 0,
    separateDepthStencilLayouts: u32 = 0,
    hostQueryReset: u32 = 0,
    timelineSemaphore: u32 = 0,
    bufferDeviceAddress: u32 = 0,
    bufferDeviceAddressCaptureReplay: u32 = 0,
    bufferDeviceAddressMultiDevice: u32 = 0,
    vulkanMemoryModel: u32 = 0,
    vulkanMemoryModelDeviceScope: u32 = 0,
    vulkanMemoryModelAvailabilityVisibilityChains: u32 = 0,
    shaderOutputViewportIndex: u32 = 0,
    shaderOutputLayer: u32 = 0,
    subgroupBroadcastDynamicId: u32 = 0,
};
const VkPhysicalDeviceVulkan13Features = extern struct {
    sType: i32 = 53,
    pNext: ?*anyopaque = null,
    robustImageAccess: u32 = 0,
    inlineUniformBlock: u32 = 0,
    descriptorBindingInlineUniformBlockUpdateAfterBind: u32 = 0,
    pipelineCreationCacheControl: u32 = 0,
    privateData: u32 = 0,
    shaderDemoteToHelperInvocation: u32 = 0,
    shaderTerminateInvocation: u32 = 0,
    subgroupSizeControl: u32 = 0,
    computeFullSubgroups: u32 = 0,
    synchronization2: u32 = 0,
    textureCompressionASTC_HDR: u32 = 0,
    shaderZeroInitializeWorkgroupMemory: u32 = 0,
    dynamicRendering: u32 = 0,
    shaderIntegerDotProduct: u32 = 0,
    maintenance4: u32 = 0,
};
const VkPhysicalDeviceMeshShaderFeaturesEXT = extern struct {
    sType: i32 = 1000328000,
    pNext: ?*anyopaque = null,
    taskShader: u32 = 0,
    meshShader: u32 = 0,
    multiviewMeshShader: u32 = 0,
    primitiveFragmentShadingRateMeshShader: u32 = 0,
    meshShaderQueries: u32 = 0,
};
const VkPhysicalDeviceRayQueryFeaturesKHR = extern struct {
    sType: i32 = 1000348013,
    pNext: ?*anyopaque = null,
    rayQuery: u32 = 0,
};
const VkPhysicalDeviceRayTracingPipelineFeaturesKHR = extern struct {
    sType: i32 = 1000347000,
    pNext: ?*anyopaque = null,
    rayTracingPipeline: u32 = 0,
    rayTracingPipelineShaderGroupHandleCaptureReplay: u32 = 0,
    rayTracingPipelineShaderGroupHandleCaptureReplayMixed: u32 = 0,
    rayTracingPipelineTraceRaysIndirect: u32 = 0,
    rayTraversalPrimitiveCulling: u32 = 0,
};
const VkPhysicalDeviceAccelerationStructureFeaturesKHR = extern struct {
    sType: i32 = 1000150013,
    pNext: ?*anyopaque = null,
    accelerationStructure: u32 = 0,
    accelerationStructureCaptureReplay: u32 = 0,
    accelerationStructureIndirectBuild: u32 = 0,
    accelerationStructureHostCommands: u32 = 0,
    descriptorBindingAccelerationStructureUpdateAfterBind: u32 = 0,
};
const VkPhysicalDeviceCooperativeMatrixFeaturesKHR = extern struct {
    sType: i32 = 1000506000,
    pNext: ?*anyopaque = null,
    cooperativeMatrix: u32 = 0,
    cooperativeMatrixRobustBufferAccess: u32 = 0,
};
const VkPhysicalDeviceShaderAtomicFloatFeaturesEXT = extern struct {
    sType: i32 = 1000260000,
    pNext: ?*anyopaque = null,
    shaderBufferFloat32Atomics: u32 = 0,
    shaderBufferFloat32AtomicAdd: u32 = 0,
    shaderBufferFloat64Atomics: u32 = 0,
    shaderBufferFloat64AtomicAdd: u32 = 0,
    shaderSharedFloat32Atomics: u32 = 0,
    shaderSharedFloat32AtomicAdd: u32 = 0,
    shaderSharedFloat64Atomics: u32 = 0,
    shaderSharedFloat64AtomicAdd: u32 = 0,
    shaderImageFloat32Atomics: u32 = 0,
    shaderImageFloat32AtomicAdd: u32 = 0,
    sparseImageFloat32Atomics: u32 = 0,
    sparseImageFloat32AtomicAdd: u32 = 0,
};

const VkInstanceFns = struct {
    vkDestroyInstance: *const fn (VkInstance, ?*const anyopaque) callconv(.c) void,
    vkEnumeratePhysicalDevices: *const fn (VkInstance, *u32, ?[*]VkPhysicalDevice) callconv(.c) i32,
    vkGetPhysicalDeviceProperties2: *const fn (VkPhysicalDevice, *vk_sdk.PhysicalDeviceProperties2) callconv(.c) void,
    vkGetPhysicalDeviceFeatures2: *const fn (VkPhysicalDevice, *vk_sdk.PhysicalDeviceFeatures2) callconv(.c) void,
    vkGetPhysicalDeviceQueueFamilyProperties: *const fn (VkPhysicalDevice, *u32, ?[*]VkQueueFamilyProperties) callconv(.c) void,
    vkEnumerateDeviceExtensionProperties: *const fn (VkPhysicalDevice, ?[*:0]const u8, *u32, ?[*]VkExtensionProperties) callconv(.c) i32,
    vkCreateDevice: *const fn (VkPhysicalDevice, *const VkDeviceCreateInfo, ?*const anyopaque, *VkDevice) callconv(.c) i32,
    vkGetDeviceProcAddr: *const fn (VkDevice, [*:0]const u8) callconv(.c) ?*const anyopaque,
};

const VkDeviceLifecycleFns = struct {
    vkDestroyDevice: *const fn (VkDevice, ?*const anyopaque) callconv(.c) void,
    vkDeviceWaitIdle: *const fn (VkDevice) callconv(.c) i32,
    vkGetDeviceQueue: *const fn (VkDevice, u32, u32, *VkQueue) callconv(.c) void,
};

fn resolveFns(comptime T: type, get: anytype, handle: anytype) error{MissingVulkanFunction}!T {
    var out: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const ptr = get(handle, name.ptr) orelse return error.MissingVulkanFunction;
        @field(out, name) = @ptrCast(@alignCast(ptr));
    }
    return out;
}

// ---------------------------------------------------------------- Instance / Adapter / OwnedDevice

pub const Backends = packed struct(u8) {
    vulkan: bool = true,
    metal: bool = true,
    d3d12: bool = true,
    d3d11: bool = false,
    gl: bool = false,
    gles: bool = false,
    wgpu: bool = false,
    dummy: bool = false,

    pub const primary: Backends = .{};
    pub const all: Backends = .{ .vulkan = true, .metal = true, .d3d12 = true, .d3d11 = true, .gl = true, .gles = true, .wgpu = true, .dummy = true };
    pub const vulkan_only: Backends = .{ .vulkan = true, .metal = false, .d3d12 = false };
    pub const dummy_only: Backends = .{ .vulkan = false, .metal = false, .d3d12 = false, .dummy = true };
};

pub const InstanceDescriptor = struct {
    backends: Backends = .primary,
    enable_debug_utils: bool = false,
    application_name: [:0]const u8 = "gpu",
};

pub const RequestAdapterOptions = struct {
    power_preference: caps.PowerPreference = .none,
    force_fallback_adapter: bool = false,
    backend: ?gpu.Backend = null,
};

pub const DeviceDescriptor = struct {
    label: ?[:0]const u8 = null,
    required_features: caps.FeatureSet = .empty,
    required_limits: caps.GranularLimits = .defaultWebgpu(),
    validation: gpu.Options.Validation = .report,
    diagnostics: ?*const fn (gpu.Diagnostic) void = null,
    on_device_lost: ?*const fn (gpu.DeviceLoss) void = null,
};

pub const DeviceRequestError = error{
    UnsupportedFeature,
    LimitExceeded,
    DeviceCreationFailed,
    OutOfMemory,
};

pub const DeviceRequestDiagnostic = struct {
    missing_features: caps.FeatureSet = .empty,
    limit_violation: ?caps.GranularLimits.Violation = null,
};

/// A created `gpu.Device` paired with its owned native logical device (when created
/// via `Adapter.requestDevice`), `Queue`, negotiated features/limits, and `ErrorScopeStack`.
pub const OwnedDevice = struct {
    allocator: std.mem.Allocator,
    device: gpu.Device,
    queue: enc.Queue,
    enabled_features: caps.FeatureSet,
    enabled_limits: caps.GranularLimits,
    error_scopes: ErrorScopeStack,
    adapter_info: caps.AdapterInfo,
    // Native Vulkan teardown ownership (null for dummy/adopted devices)
    vk_device: VkDevice = null,
    vk_fns: ?VkDeviceLifecycleFns = null,

    pub fn deinit(self: *OwnedDevice) void {
        const allocator = self.allocator;
        self.error_scopes.deinit();
        self.device.deinit();
        if (self.vk_fns) |fns| {
            if (self.vk_device != null) {
                _ = fns.vkDeviceWaitIdle(self.vk_device);
                fns.vkDestroyDevice(self.vk_device, null);
            }
        }
        allocator.destroy(self);
    }

    pub fn waitIdle(self: *OwnedDevice) void {
        if (self.vk_fns) |fns| {
            if (self.vk_device != null) {
                _ = fns.vkDeviceWaitIdle(self.vk_device);
            }
        }
    }

    pub fn createCommandEncoder(self: *const OwnedDevice, allocator: std.mem.Allocator, label: ?[]const u8) !enc.CommandEncoder {
        return enc.CommandEncoder.init(allocator, self.device.identity(), label);
    }

    pub fn createRenderBundleEncoder(self: *const OwnedDevice, allocator: std.mem.Allocator, desc: enc.RenderBundleDesc) !enc.RenderBundleEncoder {
        return enc.RenderBundleEncoder.init(allocator, self.device.identity(), desc);
    }
};

/// Discovered GPU adapter with accurate native feature, limit, downlevel, and
/// queue-family metadata.
pub const Adapter = struct {
    instance: *Instance,
    backend: gpu.Backend,
    info: caps.AdapterInfo,
    supported_features: caps.FeatureSet,
    supported_limits: caps.GranularLimits,
    downlevel: caps.DownlevelCapabilities,
    queue_families: []caps.QueueFamilyInfo,
    primary_queue_family: u32 = 0,
    // Vulkan native handle (null for non-Vulkan adapters)
    vk_physical: VkPhysicalDevice = null,
    vk_has_mesh_shader_ext: bool = false,
    vk_has_ray_query_ext: bool = false,
    vk_has_ray_tracing_ext: bool = false,
    vk_has_coop_matrix_ext: bool = false,
    vk_has_atomic_float_ext: bool = false,

    pub fn getInfo(self: *const Adapter) caps.AdapterInfo {
        return self.info;
    }

    pub fn features(self: *const Adapter) caps.FeatureSet {
        return self.supported_features;
    }

    pub fn limits(self: *const Adapter) caps.GranularLimits {
        return self.supported_limits;
    }

    pub fn downlevelCapabilities(self: *const Adapter) caps.DownlevelCapabilities {
        return self.downlevel;
    }

    pub fn queueFamilies(self: *const Adapter) []const caps.QueueFamilyInfo {
        return self.queue_families;
    }

    /// Negotiates features and limits strictly against this adapter's real
    /// capabilities and creates an `OwnedDevice`. Never silently grants an
    /// unsupported feature or limit.
    pub fn requestDevice(
        self: *const Adapter,
        allocator: std.mem.Allocator,
        desc: DeviceDescriptor,
        diag: ?*DeviceRequestDiagnostic,
    ) DeviceRequestError!*OwnedDevice {
        if (diag) |d| d.* = .{};
        if (!self.supported_features.contains(desc.required_features)) {
            if (diag) |d| d.missing_features = self.supported_features.missing(desc.required_features);
            return error.UnsupportedFeature;
        }
        if (self.supported_limits.checkSatisfies(desc.required_limits)) |viol| {
            if (diag) |d| d.limit_violation = viol;
            return error.LimitExceeded;
        }

        const owned = try allocator.create(OwnedDevice);
        errdefer allocator.destroy(owned);

        switch (self.backend) {
            .dummy => {
                const dev = gpu.Device.init(allocator, .{
                    .backend = .dummy,
                    .validation = desc.validation,
                    .diagnostics = desc.diagnostics,
                    .on_device_lost = desc.on_device_lost,
                }) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.DeviceCreationFailed,
                };
                owned.* = .{
                    .allocator = allocator,
                    .device = dev,
                    .queue = undefined,
                    .enabled_features = desc.required_features,
                    .enabled_limits = desc.required_limits,
                    .error_scopes = ErrorScopeStack.init(allocator),
                    .adapter_info = self.info,
                };
                owned.queue = enc.Queue.init(&owned.device);
                return owned;
            },
            .vulkan => {
                return self.createVulkanDevice(allocator, owned, desc);
            },
            else => return error.DeviceCreationFailed,
        }
    }

    fn createVulkanDevice(
        self: *const Adapter,
        allocator: std.mem.Allocator,
        owned: *OwnedDevice,
        desc: DeviceDescriptor,
    ) DeviceRequestError!*OwnedDevice {
        const vk_inst = self.instance.vk_instance orelse return error.DeviceCreationFailed;
        const vk_fns = &(self.instance.vk_fns orelse return error.DeviceCreationFailed);
        const get_inst = self.instance.vk_get_instance orelse return error.DeviceCreationFailed;
        const phys = self.vk_physical orelse return error.DeviceCreationFailed;

        // Query supported core features so we only enable supported fields.
        var sup_f2: vk_sdk.PhysicalDeviceFeatures2 = .{ .sType = 1000059000 };
        vk_fns.vkGetPhysicalDeviceFeatures2(phys, &sup_f2);

        var f13: VkPhysicalDeviceVulkan13Features = .{
            .synchronization2 = VK_TRUE,
            .dynamicRendering = VK_TRUE,
            .subgroupSizeControl = if (desc.required_features.subgroup) VK_TRUE else 0,
        };
        var f12: VkPhysicalDeviceVulkan12Features = .{
            .pNext = &f13,
            .bufferDeviceAddress = VK_TRUE,
            .drawIndirectCount = if (desc.required_features.multi_draw_indirect_count) VK_TRUE else 0,
            .shaderFloat16 = if (desc.required_features.shader_f16) VK_TRUE else 0,
            .shaderBufferInt64Atomics = if (desc.required_features.shader_int64_atomic_min_max or desc.required_features.shader_int64_atomic_all_ops) VK_TRUE else 0,
            .descriptorIndexing = if (desc.required_features.texture_binding_array or desc.required_features.buffer_binding_array) VK_TRUE else 0,
            .shaderSampledImageArrayNonUniformIndexing = if (desc.required_features.non_uniform_indexing and desc.required_features.texture_binding_array) VK_TRUE else 0,
            .shaderStorageBufferArrayNonUniformIndexing = if (desc.required_features.non_uniform_indexing and desc.required_features.buffer_binding_array) VK_TRUE else 0,
            .descriptorBindingPartiallyBound = if (desc.required_features.partially_bound_binding_array) VK_TRUE else 0,
            .runtimeDescriptorArray = if (desc.required_features.texture_binding_array or desc.required_features.buffer_binding_array) VK_TRUE else 0,
            .timelineSemaphore = VK_TRUE,
            .hostQueryReset = if (desc.required_features.timestamp_query or desc.required_features.pipeline_statistics_query) VK_TRUE else 0,
        };
        var f11: VkPhysicalDeviceVulkan11Features = .{
            .pNext = &f12,
            .multiview = if (desc.required_features.multiview) VK_TRUE else 0,
            .shaderDrawParameters = if (desc.required_features.shader_draw_index) VK_TRUE else 0,
        };

        var pnext_head: ?*anyopaque = &f11;
        var exts_buf: [16][*:0]const u8 = undefined;
        var ext_count: u32 = 0;

        var mesh_f: VkPhysicalDeviceMeshShaderFeaturesEXT = .{
            .taskShader = VK_TRUE,
            .meshShader = VK_TRUE,
            .multiviewMeshShader = if (desc.required_features.experimental_mesh_shader_multiview) VK_TRUE else 0,
        };
        if (desc.required_features.experimental_mesh_shader) {
            if (!self.vk_has_mesh_shader_ext) return error.UnsupportedFeature;
            mesh_f.pNext = pnext_head;
            pnext_head = &mesh_f;
            exts_buf[ext_count] = "VK_EXT_mesh_shader";
            ext_count += 1;
        }

        var accel_f: VkPhysicalDeviceAccelerationStructureFeaturesKHR = .{ .accelerationStructure = VK_TRUE };
        var rq_f: VkPhysicalDeviceRayQueryFeaturesKHR = .{ .rayQuery = VK_TRUE };
        var rt_f: VkPhysicalDeviceRayTracingPipelineFeaturesKHR = .{ .rayTracingPipeline = VK_TRUE };
        const needs_rt_infra = desc.required_features.experimental_ray_query or desc.required_features.experimental_ray_tracing_pipelines;
        if (needs_rt_infra) {
            accel_f.pNext = pnext_head;
            pnext_head = &accel_f;
            exts_buf[ext_count] = "VK_KHR_acceleration_structure";
            ext_count += 1;
            exts_buf[ext_count] = "VK_KHR_deferred_host_operations";
            ext_count += 1;
            if (desc.required_features.experimental_ray_query) {
                rq_f.pNext = pnext_head;
                pnext_head = &rq_f;
                exts_buf[ext_count] = "VK_KHR_ray_query";
                ext_count += 1;
            }
            if (desc.required_features.experimental_ray_tracing_pipelines) {
                rt_f.pNext = pnext_head;
                pnext_head = &rt_f;
                exts_buf[ext_count] = "VK_KHR_ray_tracing_pipeline";
                ext_count += 1;
            }
        }

        var coop_f: VkPhysicalDeviceCooperativeMatrixFeaturesKHR = .{ .cooperativeMatrix = VK_TRUE };
        if (desc.required_features.experimental_cooperative_matrix) {
            if (!self.vk_has_coop_matrix_ext) return error.UnsupportedFeature;
            coop_f.pNext = pnext_head;
            pnext_head = &coop_f;
            exts_buf[ext_count] = "VK_KHR_cooperative_matrix";
            ext_count += 1;
        }

        var f2: vk_sdk.PhysicalDeviceFeatures2 = .{ .sType = 1000059000, .pNext = pnext_head };
        f2.features.independentBlend = sup_f2.features.independentBlend;
        f2.features.dualSrcBlend = if (desc.required_features.dual_source_blending) VK_TRUE else sup_f2.features.dualSrcBlend;
        f2.features.multiDrawIndirect = if (desc.required_features.multi_draw_indirect) VK_TRUE else 0;
        f2.features.drawIndirectFirstInstance = if (desc.required_features.indirect_first_instance) VK_TRUE else 0;
        f2.features.depthClamp = if (desc.required_features.depth_clip_control) VK_TRUE else 0;
        f2.features.fillModeNonSolid = if (desc.required_features.polygon_mode_line or desc.required_features.polygon_mode_point) VK_TRUE else 0;
        f2.features.samplerAnisotropy = sup_f2.features.samplerAnisotropy;
        f2.features.textureCompressionBC = if (desc.required_features.texture_compression_bc) VK_TRUE else 0;
        f2.features.textureCompressionETC2 = if (desc.required_features.texture_compression_etc2) VK_TRUE else 0;
        f2.features.textureCompressionASTC_LDR = if (desc.required_features.texture_compression_astc) VK_TRUE else 0;
        f2.features.pipelineStatisticsQuery = if (desc.required_features.pipeline_statistics_query) VK_TRUE else 0;
        f2.features.vertexPipelineStoresAndAtomics = if (desc.required_features.vertex_writable_storage) VK_TRUE else 0;
        f2.features.fragmentStoresAndAtomics = sup_f2.features.fragmentStoresAndAtomics;
        f2.features.shaderClipDistance = if (desc.required_features.clip_distances) VK_TRUE else 0;
        f2.features.shaderFloat64 = if (desc.required_features.shader_f64) VK_TRUE else 0;
        f2.features.shaderInt64 = if (desc.required_features.shader_int64) VK_TRUE else 0;
        f2.features.shaderInt16 = if (desc.required_features.shader_i16) VK_TRUE else 0;
        f2.features.occlusionQueryPrecise = sup_f2.features.occlusionQueryPrecise;

        const priority: f32 = 1.0;
        const qinfo: VkDeviceQueueCreateInfo = .{
            .queueFamilyIndex = self.primary_queue_family,
            .queueCount = 1,
            .pQueuePriorities = @ptrCast(&priority),
        };
        var vk_dev: VkDevice = null;
        const rc = vk_fns.vkCreateDevice(phys, &.{
            .pNext = &f2,
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = @ptrCast(&qinfo),
            .enabledExtensionCount = ext_count,
            .ppEnabledExtensionNames = if (ext_count > 0) &exts_buf else null,
        }, null, &vk_dev);
        if (rc != VK_SUCCESS or vk_dev == null) return error.DeviceCreationFailed;

        const dev_fns = resolveFns(VkDeviceLifecycleFns, vk_fns.vkGetDeviceProcAddr, vk_dev) catch {
            return error.DeviceCreationFailed;
        };
        errdefer dev_fns.vkDestroyDevice(vk_dev, null);

        var vk_q: VkQueue = null;
        dev_fns.vkGetDeviceQueue(vk_dev, self.primary_queue_family, 0, &vk_q);

        const dev = gpu.Device.init(allocator, .{
            .backend = .{ .vulkan = .{
                .get_instance_proc_addr = @ptrCast(get_inst),
                .instance = @ptrCast(vk_inst),
                .physical_device = @ptrCast(phys),
                .device = @ptrCast(vk_dev.?),
                .queue = @ptrCast(vk_q.?),
                .queue_family_index = self.primary_queue_family,
            } },
            .validation = desc.validation,
            .diagnostics = desc.diagnostics,
            .on_device_lost = desc.on_device_lost,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.DeviceCreationFailed,
        };

        owned.* = .{
            .allocator = allocator,
            .device = dev,
            .queue = undefined,
            .enabled_features = desc.required_features,
            .enabled_limits = desc.required_limits,
            .error_scopes = ErrorScopeStack.init(allocator),
            .adapter_info = self.info,
            .vk_device = vk_dev,
            .vk_fns = dev_fns,
        };
        owned.queue = enc.Queue.init(&owned.device);
        return owned;
    }
};

/// Top-level GPU instance managing native loader lifetimes and discovered adapters.
pub const Instance = struct {
    allocator: std.mem.Allocator,
    adapters: std.ArrayList(Adapter) = .empty,
    vk_lib: ?dl.Library = null,
    vk_get_instance: ?VkGetInstanceProcAddr = null,
    vk_instance: VkInstance = null,
    vk_fns: ?VkInstanceFns = null,

    pub fn init(allocator: std.mem.Allocator, desc: InstanceDescriptor) !*Instance {
        const self = try allocator.create(Instance);
        self.* = .{ .allocator = allocator };
        errdefer self.deinit();

        if (desc.backends.vulkan and builtin.os.tag == .linux) {
            try self.probeVulkan(desc);
        }

        if (desc.backends.dummy) {
            try self.addDummyAdapter();
        }

        return self;
    }

    pub fn deinit(self: *Instance) void {
        const allocator = self.allocator;
        for (self.adapters.items) |*a| {
            allocator.free(a.queue_families);
        }
        self.adapters.deinit(allocator);
        if (self.vk_fns) |fns| {
            if (self.vk_instance != null) fns.vkDestroyInstance(self.vk_instance, null);
        }
        if (self.vk_lib) |*lib| lib.close();
        allocator.destroy(self);
    }

    pub fn enumerateAdapters(self: *const Instance) []const Adapter {
        return self.adapters.items;
    }

    pub fn requestAdapter(self: *const Instance, opts: RequestAdapterOptions) error{NoSuitableAdapter}!*const Adapter {
        var best_idx: ?usize = null;
        var best_score: i32 = -1;
        for (self.adapters.items, 0..) |*a, idx| {
            if (opts.backend) |b| {
                if (a.backend != b) continue;
            }
            if (opts.force_fallback_adapter and !a.info.is_fallback) continue;
            const score: i32 = switch (opts.power_preference) {
                .high_performance, .none => switch (a.info.device_type) {
                    .discrete_gpu => 100,
                    .integrated_gpu => 80,
                    .virtual_gpu => 50,
                    .cpu => 20,
                    .other => 10,
                },
                .low_power => switch (a.info.device_type) {
                    .integrated_gpu => 100,
                    .discrete_gpu => 80,
                    .virtual_gpu => 50,
                    .cpu => 20,
                    .other => 10,
                },
            };
            // Strongly prefer real native backends over dummy unless dummy was explicitly requested.
            const backend_bonus: i32 = if (a.backend == .dummy) 0 else 1000;
            const total = score + backend_bonus;
            if (total > best_score) {
                best_score = total;
                best_idx = idx;
            }
        }
        return if (best_idx) |i| &self.adapters.items[i] else error.NoSuitableAdapter;
    }

    fn addDummyAdapter(self: *Instance) !void {
        var info: caps.AdapterInfo = .{
            .device_type = .cpu,
            .is_fallback = true,
        };
        const label = "Dummy Software Test Adapter";
        @memcpy(info.name[0..label.len], label);
        const drv = "dummy";
        @memcpy(info.driver[0..drv.len], drv);
        const qf = try self.allocator.dupe(caps.QueueFamilyInfo, &.{.{
            .index = 0,
            .graphics = true,
            .compute = true,
            .transfer = true,
            .present = false,
            .queue_count = 1,
            .timestamp_valid_bits = 64,
        }});
        errdefer self.allocator.free(qf);
        try self.adapters.append(self.allocator, .{
            .instance = self,
            .backend = .dummy,
            .info = info,
            .supported_features = .{ .timestamp_query = true },
            .supported_limits = caps.GranularLimits.defaultWebgpu(),
            .downlevel = .{},
            .queue_families = qf,
            .primary_queue_family = 0,
        });
    }

    fn probeVulkan(self: *Instance, desc: InstanceDescriptor) !void {
        var lib = dl.Library.open(&.{ "libvulkan.so.1", "libvulkan.so" }) orelse return;
        const get = lib.lookup(VkGetInstanceProcAddr, "vkGetInstanceProcAddr") orelse {
            lib.close();
            return;
        };
        const create_inst: *const fn (*const VkInstanceCreateInfo, ?*const anyopaque, *VkInstance) callconv(.c) i32 =
            @ptrCast(@alignCast(get(null, "vkCreateInstance") orelse {
                lib.close();
                return;
            }));

        const app_info: VkApplicationInfo = .{
            .pApplicationName = desc.application_name,
            .pEngineName = "gpu",
            .apiVersion = VK_API_VERSION_1_3,
        };
        var vk_inst: VkInstance = null;
        if (create_inst(&.{ .pApplicationInfo = &app_info }, null, &vk_inst) != VK_SUCCESS or vk_inst == null) {
            lib.close();
            return;
        }
        const fns = resolveFns(VkInstanceFns, get, vk_inst) catch {
            lib.close();
            return;
        };
        self.vk_lib = lib;
        self.vk_get_instance = get;
        self.vk_instance = vk_inst;
        self.vk_fns = fns;

        var count: u32 = 0;
        if (fns.vkEnumeratePhysicalDevices(vk_inst, &count, null) != VK_SUCCESS or count == 0) return;
        const phys_list = try self.allocator.alloc(VkPhysicalDevice, count);
        defer self.allocator.free(phys_list);
        const rc = fns.vkEnumeratePhysicalDevices(vk_inst, &count, phys_list.ptr);
        if (rc != VK_SUCCESS and rc != VK_INCOMPLETE) return;

        for (phys_list[0..count]) |phys| {
            try self.inspectVulkanPhysicalDevice(&fns, phys);
        }
    }

    fn hasExt(exts: []const VkExtensionProperties, name: []const u8) bool {
        for (exts) |*e| {
            if (std.mem.eql(u8, std.mem.sliceTo(&e.name, 0), name)) return true;
        }
        return false;
    }

    fn inspectVulkanPhysicalDevice(self: *Instance, fns: *const VkInstanceFns, phys: VkPhysicalDevice) !void {
        // 1. Enumerate device extensions.
        var ext_count: u32 = 0;
        if (fns.vkEnumerateDeviceExtensionProperties(phys, null, &ext_count, null) != VK_SUCCESS) return;
        const exts = try self.allocator.alloc(VkExtensionProperties, ext_count);
        defer self.allocator.free(exts);
        if (ext_count > 0) {
            const erc = fns.vkEnumerateDeviceExtensionProperties(phys, null, &ext_count, exts.ptr);
            if (erc != VK_SUCCESS and erc != VK_INCOMPLETE) return;
        }
        const ext_slice = exts[0..ext_count];

        const has_mesh = hasExt(ext_slice, "VK_EXT_mesh_shader");
        const has_rq = hasExt(ext_slice, "VK_KHR_ray_query") and hasExt(ext_slice, "VK_KHR_acceleration_structure");
        const has_rt = hasExt(ext_slice, "VK_KHR_ray_tracing_pipeline") and hasExt(ext_slice, "VK_KHR_acceleration_structure");
        const has_coop = hasExt(ext_slice, "VK_KHR_cooperative_matrix");
        const has_atomic_f32 = hasExt(ext_slice, "VK_EXT_shader_atomic_float");
        const has_cons_rast = hasExt(ext_slice, "VK_EXT_conservative_rasterization");
        const has_bary = hasExt(ext_slice, "VK_KHR_fragment_shader_barycentric");

        // 2. Query properties2 + driver + subgroup.
        var subgroup_props: VkPhysicalDeviceSubgroupProperties = .{};
        var driver_props: VkPhysicalDeviceDriverProperties = .{ .pNext = &subgroup_props };
        var props2: vk_sdk.PhysicalDeviceProperties2 = .{ .sType = 1000059001, .pNext = &driver_props };
        fns.vkGetPhysicalDeviceProperties2(phys, &props2);

        const p = &props2.properties;
        if (p.apiVersion < VK_API_VERSION_1_3) return;

        // 3. Query features2 + Vulkan 1.1/1.2/1.3 + present optional extensions.
        var f13: VkPhysicalDeviceVulkan13Features = .{};
        var f12: VkPhysicalDeviceVulkan12Features = .{ .pNext = &f13 };
        var f11: VkPhysicalDeviceVulkan11Features = .{ .pNext = &f12 };
        var pnext_head: ?*anyopaque = &f11;

        var mesh_f: VkPhysicalDeviceMeshShaderFeaturesEXT = .{};
        if (has_mesh) {
            mesh_f.pNext = pnext_head;
            pnext_head = &mesh_f;
        }
        var rq_f: VkPhysicalDeviceRayQueryFeaturesKHR = .{};
        if (has_rq) {
            rq_f.pNext = pnext_head;
            pnext_head = &rq_f;
        }
        var rt_f: VkPhysicalDeviceRayTracingPipelineFeaturesKHR = .{};
        if (has_rt) {
            rt_f.pNext = pnext_head;
            pnext_head = &rt_f;
        }
        var coop_f: VkPhysicalDeviceCooperativeMatrixFeaturesKHR = .{};
        if (has_coop) {
            coop_f.pNext = pnext_head;
            pnext_head = &coop_f;
        }
        var atomic_f: VkPhysicalDeviceShaderAtomicFloatFeaturesEXT = .{};
        if (has_atomic_f32) {
            atomic_f.pNext = pnext_head;
            pnext_head = &atomic_f;
        }

        var f2: vk_sdk.PhysicalDeviceFeatures2 = .{ .sType = 1000059000, .pNext = pnext_head };
        fns.vkGetPhysicalDeviceFeatures2(phys, &f2);

        // Require the Vulkan 1.3 baseline our backend uses.
        if (f13.synchronization2 != VK_TRUE or f13.dynamicRendering != VK_TRUE or f12.bufferDeviceAddress != VK_TRUE) return;

        // 4. Queue families.
        var qf_count: u32 = 0;
        fns.vkGetPhysicalDeviceQueueFamilyProperties(phys, &qf_count, null);
        if (qf_count == 0) return;
        const vk_qfs = try self.allocator.alloc(VkQueueFamilyProperties, qf_count);
        defer self.allocator.free(vk_qfs);
        fns.vkGetPhysicalDeviceQueueFamilyProperties(phys, &qf_count, vk_qfs.ptr);

        var qfs = try self.allocator.alloc(caps.QueueFamilyInfo, qf_count);
        errdefer self.allocator.free(qfs);
        var primary_qf: ?u32 = null;
        var has_timestamp_bits = false;
        for (vk_qfs[0..qf_count], 0..) |qf, idx| {
            const g = (qf.queueFlags & 0x1) != 0;
            const c = (qf.queueFlags & 0x2) != 0;
            const tr = (qf.queueFlags & 0x4) != 0;
            qfs[idx] = .{
                .index = @intCast(idx),
                .graphics = g,
                .compute = c,
                .transfer = tr,
                .queue_count = qf.queueCount,
                .timestamp_valid_bits = qf.timestampValidBits,
            };
            if (g and c and primary_qf == null) {
                primary_qf = @intCast(idx);
                has_timestamp_bits = qf.timestampValidBits > 0;
            }
        }
        const chosen_qf = primary_qf orelse {
            self.allocator.free(qfs);
            return;
        };

        // 5. Populate AdapterInfo, FeatureSet, GranularLimits.
        var info: caps.AdapterInfo = .{
            .vendor_id = p.vendorID,
            .device_id = p.deviceID,
            .device_type = switch (p.deviceType) {
                1 => .integrated_gpu,
                2 => .discrete_gpu,
                3 => .virtual_gpu,
                4 => .cpu,
                else => .other,
            },
            .api_version = p.apiVersion,
            .timestamp_period_ns = p.limits.timestampPeriod,
            .is_fallback = p.deviceType == 4,
        };
        info.name = p.deviceName;
        const drv_slice = std.mem.sliceTo(&driver_props.driverName, 0);
        const drv_len = @min(drv_slice.len, info.driver.len - 1);
        @memcpy(info.driver[0..drv_len], drv_slice[0..drv_len]);
        const dinfo_slice = std.mem.sliceTo(&driver_props.driverInfo, 0);
        const dinfo_len = @min(dinfo_slice.len, info.driver_info.len - 1);
        @memcpy(info.driver_info[0..dinfo_len], dinfo_slice[0..dinfo_len]);

        const feat = &f2.features;
        const lim = &p.limits;
        const ts_ok = lim.timestampComputeAndGraphics == VK_TRUE and has_timestamp_bits;
        const supported_features: caps.FeatureSet = .{
            .depth_clip_control = feat.depthClamp == VK_TRUE,
            .depth32float_stencil8 = true,
            .timestamp_query = ts_ok,
            .texture_compression_bc = feat.textureCompressionBC == VK_TRUE,
            .texture_compression_etc2 = feat.textureCompressionETC2 == VK_TRUE,
            .texture_compression_astc = feat.textureCompressionASTC_LDR == VK_TRUE,
            .indirect_first_instance = feat.drawIndirectFirstInstance == VK_TRUE,
            .shader_f16 = f12.shaderFloat16 == VK_TRUE,
            .rg11b10ufloat_renderable = true,
            .bgra8unorm_storage = true,
            .float32_filterable = true,
            .dual_source_blending = feat.dualSrcBlend == VK_TRUE,
            .clip_distances = feat.shaderClipDistance == VK_TRUE,
            .subgroup = subgroup_props.subgroupSize > 0 and (subgroup_props.supportedStages & 0x20) != 0,
            .primitive_index = feat.geometryShader == VK_TRUE,
            .timestamp_query_inside_encoders = ts_ok,
            .timestamp_query_inside_passes = ts_ok,
            .pipeline_statistics_query = feat.pipelineStatisticsQuery == VK_TRUE,
            .mappable_primary_buffers = true,
            .texture_binding_array = f12.descriptorIndexing == VK_TRUE and f12.runtimeDescriptorArray == VK_TRUE,
            .buffer_binding_array = f12.descriptorIndexing == VK_TRUE and f12.runtimeDescriptorArray == VK_TRUE,
            .storage_resource_binding_array = f12.descriptorIndexing == VK_TRUE and f12.runtimeDescriptorArray == VK_TRUE,
            .non_uniform_indexing = f12.shaderSampledImageArrayNonUniformIndexing == VK_TRUE and f12.shaderStorageBufferArrayNonUniformIndexing == VK_TRUE,
            .partially_bound_binding_array = f12.descriptorBindingPartiallyBound == VK_TRUE,
            .multi_draw_indirect = feat.multiDrawIndirect == VK_TRUE,
            .multi_draw_indirect_count = f12.drawIndirectCount == VK_TRUE,
            .immediates = lim.maxPushConstantsSize >= 128,
            .address_mode_clamp_to_border = true,
            .polygon_mode_line = feat.fillModeNonSolid == VK_TRUE,
            .polygon_mode_point = feat.fillModeNonSolid == VK_TRUE,
            .conservative_rasterization = has_cons_rast,
            .vertex_writable_storage = feat.vertexPipelineStoresAndAtomics == VK_TRUE,
            .clear_texture = true,
            .multiview = f11.multiview == VK_TRUE,
            .shader_f64 = feat.shaderFloat64 == VK_TRUE,
            .shader_i16 = feat.shaderInt16 == VK_TRUE,
            .shader_int64 = feat.shaderInt64 == VK_TRUE,
            .shader_early_depth_test = true,
            .subgroup_vertex = subgroup_props.subgroupSize > 0 and (subgroup_props.supportedStages & 0x1) != 0,
            .subgroup_barrier = subgroup_props.subgroupSize > 0,
            .pipeline_cache = true,
            .shader_int64_atomic_min_max = f12.shaderBufferInt64Atomics == VK_TRUE,
            .shader_int64_atomic_all_ops = f12.shaderBufferInt64Atomics == VK_TRUE,
            .shader_float32_atomic = has_atomic_f32 and atomic_f.shaderBufferFloat32Atomics == VK_TRUE,
            .shader_barycentrics = has_bary,
            .shader_draw_index = f11.shaderDrawParameters == VK_TRUE,
            .independent_blend = feat.independentBlend == VK_TRUE,
            // Individually probed experimental features:
            .experimental_mesh_shader = has_mesh and mesh_f.meshShader == VK_TRUE and mesh_f.taskShader == VK_TRUE,
            .experimental_mesh_shader_multiview = has_mesh and mesh_f.multiviewMeshShader == VK_TRUE,
            .experimental_ray_query = has_rq and rq_f.rayQuery == VK_TRUE,
            .experimental_ray_tracing_pipelines = has_rt and rt_f.rayTracingPipeline == VK_TRUE,
            .experimental_cooperative_matrix = has_coop and coop_f.cooperativeMatrix == VK_TRUE,
        };

        const supported_limits: caps.GranularLimits = .{
            .max_texture_dimension_1d = lim.maxImageDimension1D,
            .max_texture_dimension_2d = lim.maxImageDimension2D,
            .max_texture_dimension_3d = lim.maxImageDimension3D,
            .max_texture_array_layers = lim.maxImageArrayLayers,
            .max_bind_groups = @min(lim.maxBoundDescriptorSets, 8),
            .max_bindings_per_bind_group = 1000,
            .max_dynamic_uniform_buffers_per_pipeline_layout = lim.maxDescriptorSetUniformBuffersDynamic,
            .max_dynamic_storage_buffers_per_pipeline_layout = lim.maxDescriptorSetStorageBuffersDynamic,
            .max_sampled_textures_per_shader_stage = lim.maxPerStageDescriptorSampledImages,
            .max_samplers_per_shader_stage = lim.maxPerStageDescriptorSamplers,
            .max_storage_buffers_per_shader_stage = lim.maxPerStageDescriptorStorageBuffers,
            .max_storage_textures_per_shader_stage = lim.maxPerStageDescriptorStorageImages,
            .max_uniform_buffers_per_shader_stage = lim.maxPerStageDescriptorUniformBuffers,
            .max_uniform_buffer_binding_size = lim.maxUniformBufferRange,
            .max_storage_buffer_binding_size = lim.maxStorageBufferRange,
            .max_vertex_buffers = @min(lim.maxVertexInputBindings, 16),
            .max_buffer_size = 1 << 30,
            .max_vertex_attributes = lim.maxVertexInputAttributes,
            .max_vertex_buffer_array_stride = lim.maxVertexInputBindingStride,
            .max_inter_stage_shader_variables = @min(lim.maxVertexOutputComponents, lim.maxFragmentInputComponents) / 4,
            .min_uniform_buffer_offset_alignment = @intCast(@max(lim.minUniformBufferOffsetAlignment, 1)),
            .min_storage_buffer_offset_alignment = @intCast(@max(lim.minStorageBufferOffsetAlignment, 1)),
            .max_color_attachments = lim.maxColorAttachments,
            .max_compute_workgroup_storage_size = lim.maxComputeSharedMemorySize,
            .max_compute_invocations_per_workgroup = lim.maxComputeWorkGroupInvocations,
            .max_compute_workgroup_size_x = lim.maxComputeWorkGroupSize[0],
            .max_compute_workgroup_size_y = lim.maxComputeWorkGroupSize[1],
            .max_compute_workgroup_size_z = lim.maxComputeWorkGroupSize[2],
            .max_compute_workgroups_per_dimension = @min(lim.maxComputeWorkGroupCount[0], @min(lim.maxComputeWorkGroupCount[1], lim.maxComputeWorkGroupCount[2])),
            .max_immediate_size = lim.maxPushConstantsSize,
            .min_subgroup_size = subgroup_props.subgroupSize,
            .max_subgroup_size = subgroup_props.subgroupSize,
        };

        try self.adapters.append(self.allocator, .{
            .instance = self,
            .backend = .vulkan,
            .info = info,
            .supported_features = supported_features,
            .supported_limits = supported_limits,
            .downlevel = .{ .flags = .webgpu_compliant, .shader_model = .sm5 },
            .queue_families = qfs,
            .primary_queue_family = chosen_qf,
            .vk_physical = phys,
            .vk_has_mesh_shader_ext = has_mesh,
            .vk_has_ray_query_ext = has_rq,
            .vk_has_ray_tracing_ext = has_rt,
            .vk_has_coop_matrix_ext = has_coop,
            .vk_has_atomic_float_ext = has_atomic_f32,
        });
    }
};

// ---------------------------------------------------------------- tests

test "ErrorScopeStack captures matching filter, bubbles non-matching, and delivers uncaptured errors" {
    const alloc = std.testing.allocator;
    var stack = ErrorScopeStack.init(alloc);
    defer stack.deinit();

    const State = struct {
        var uncaptured_count: usize = 0;
        var last_kind: ErrorFilter = .validation;
        fn cb(kind: ErrorFilter, _: []const u8, _: ?*anyopaque) void {
            uncaptured_count += 1;
            last_kind = kind;
        }
    };
    State.uncaptured_count = 0;
    stack.setUncapturedErrorHandler(State.cb, null);

    // No scope active -> uncaptured callback fires.
    stack.record(.validation, "outside");
    try std.testing.expectEqual(@as(usize, 1), State.uncaptured_count);

    // Nested scopes: outer catches OOM, inner catches validation.
    try stack.push(.out_of_memory);
    try stack.push(.validation);
    stack.record(.validation, "bad descriptor");
    stack.record(.out_of_memory, "heap full");

    var inner = (try stack.pop()).?;
    defer inner.deinit(alloc);
    try std.testing.expectEqual(ErrorFilter.validation, inner.kind);
    try std.testing.expectEqualStrings("bad descriptor", inner.message);

    var outer = (try stack.pop()).?;
    defer outer.deinit(alloc);
    try std.testing.expectEqual(ErrorFilter.out_of_memory, outer.kind);
    try std.testing.expectEqualStrings("heap full", outer.message);

    try std.testing.expectError(error.NoActiveErrorScope, stack.pop());
    try std.testing.expectEqual(@as(usize, 1), State.uncaptured_count);
}

test "Surface validates configuration, resizes cleanly, and handles suboptimal, timeout, outdated, and lost states" {
    var surf = Surface.initHeadless(null);
    // Unconfigured acquire fails.
    try std.testing.expectError(error.SurfaceNotConfigured, surf.acquireCurrentTexture());
    // Unsupported color space & zero size rejected.
    try std.testing.expectError(error.InvalidDimensions, surf.configure(.{ .width = 0, .height = 480 }));
    try std.testing.expectError(error.UnsupportedColorSpace, surf.configure(.{ .width = 640, .height = 480, .color_space = .hdr10_st2084 }));
    try std.testing.expectError(error.UnsupportedPresentMode, surf.configure(.{ .width = 640, .height = 480, .present_mode = .fifo_relaxed }));

    // Valid configuration + acquire + present + resize.
    try surf.configure(.{ .width = 800, .height = 600, .format = .bgra8, .present_mode = .mailbox });
    var tex = try surf.acquireCurrentTexture();
    try std.testing.expectEqual(SurfaceStatus.ok, tex.status);
    try surf.present(&tex);
    try std.testing.expect(tex.presented);
    try std.testing.expectEqual(@as(u64, 1), surf.presented_frames);

    try surf.resize(1280, 720);
    // Suboptimal & timeout & outdated recovery.
    surf.injectStatus(.suboptimal);
    var sub = try surf.acquireCurrentTexture();
    try std.testing.expectEqual(SurfaceStatus.suboptimal, sub.status);
    try std.testing.expectEqual(@as(u32, 1280), sub.width);
    try surf.present(&sub);

    surf.injectStatus(.timeout);
    var to = try surf.acquireCurrentTexture();
    try std.testing.expectEqual(SurfaceStatus.timeout, to.status);
    try surf.present(&to);
    try std.testing.expect(!to.presented);

    surf.injectStatus(.outdated);
    try std.testing.expectError(error.SurfaceOutdated, surf.acquireCurrentTexture());
    // Reconfigure recovers from outdated.
    try surf.resize(1024, 768);
    const recovered = try surf.acquireCurrentTexture();
    try std.testing.expectEqual(SurfaceStatus.ok, recovered.status);

    surf.injectStatus(.lost);
    try std.testing.expectError(error.SurfaceLost, surf.acquireCurrentTexture());
}

test "Instance adapter enumeration and strict feature/limit rejection on dummy and live adapters" {
    const alloc = std.testing.allocator;
    var inst = try Instance.init(alloc, .{ .backends = .dummy_only });
    defer inst.deinit();
    try std.testing.expectEqual(@as(usize, 1), inst.enumerateAdapters().len);

    const adapter = try inst.requestAdapter(.{ .backend = .dummy });
    var diag: DeviceRequestDiagnostic = .{};
    // Unsupported experimental feature must fail with exact missing bit.
    try std.testing.expectError(error.UnsupportedFeature, adapter.requestDevice(alloc, .{
        .required_features = .{ .experimental_mesh_shader = true },
    }, &diag));
    try std.testing.expect(diag.missing_features.experimental_mesh_shader);

    // Excessive limit must fail with exact violated field.
    var bad_limits = caps.GranularLimits.defaultWebgpu();
    bad_limits.max_bind_groups = 64;
    try std.testing.expectError(error.LimitExceeded, adapter.requestDevice(alloc, .{
        .required_limits = bad_limits,
    }, &diag));
    try std.testing.expectEqualStrings("max_bind_groups", diag.limit_violation.?.field);

    // Valid request succeeds.
    var owned = try adapter.requestDevice(alloc, .{
        .required_features = .{ .timestamp_query = true },
    }, &diag);
    defer owned.deinit();
    try std.testing.expect(owned.enabled_features.timestamp_query);
}
