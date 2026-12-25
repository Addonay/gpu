//! Pure-Zig SPIR-V 1.3 specification types, multi-section module builder,
//! structural validator, bytecode reflector, layout derivation, and disassembler.
pub const spec = @import("spec.zig");
pub const types = @import("types.zig");
pub const module = @import("module.zig");
pub const validator = @import("validator.zig");
pub const reflect = @import("reflect.zig");
pub const layout = @import("layout.zig");
pub const disasm = @import("disasm.zig");

pub const Op = spec.Op;
pub const Capability = spec.Capability;
pub const ExecutionModel = spec.ExecutionModel;
pub const ExecutionMode = spec.ExecutionMode;
pub const StorageClass = spec.StorageClass;
pub const Decoration = spec.Decoration;
pub const BuiltIn = spec.BuiltIn;
pub const GlslStd450 = spec.GlslStd450;
pub const ModuleBuilder = module.ModuleBuilder;
pub const ModuleReflection = types.ModuleReflection;
pub const ResourceKind = types.ResourceKind;
pub const StorageAccess = types.StorageAccess;
pub const SampleKind = types.SampleKind;
pub const DiagnosticKind = types.DiagnosticKind;
pub const Diagnostic = types.Diagnostic;
pub const DeriveError = layout.DeriveError;
pub const DeriveOptions = layout.DeriveOptions;
pub const DerivedBinding = layout.DerivedBinding;
pub const DerivedBindGroupLayout = layout.DerivedBindGroupLayout;
pub const ComputeInterface = layout.ComputeInterface;
pub const AbiCheckError = layout.AbiCheckError;
pub const deriveComputeInterface = layout.deriveComputeInterface;
pub const checkModuleUniformAbi = layout.checkModuleUniformAbi;
pub const checkModuleStorageAbi = layout.checkModuleStorageAbi;

test {
    @import("std").testing.refAllDecls(@This());
}
