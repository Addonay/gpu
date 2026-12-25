//! Extended native Vulkan 1.3 command & query operations executed directly on
//! `gpu.Device`'s live Vulkan backend:
//! - Indirect compute dispatch (`vkCmdDispatchIndirect`)
//! - Indirect / multi-draw / count-indirect graphics draws
//! - Dynamic blend constants (`vkCmdSetBlendConstants`) and stencil reference (`vkCmdSetStencilReference`)
//! - Query pools (`vkCreateQueryPool`, `vkDestroyQueryPool`, `vkCmdResetQueryPool`,
//!   `vkCmdWriteTimestamp`, `vkCmdBeginQuery`, `vkCmdEndQuery`, `vkCmdCopyQueryPoolResults`)
//! - All copy directions & clears (`vkCmdCopyImage`, `vkCmdCopyImageToBuffer`,
//!   `vkCmdFillBuffer`, `vkCmdClearColorImage`)
//! - Debug markers (`vkCmdInsertDebugUtilsLabelEXT`)
const std = @import("std");
const sdk = @import("sdk.zig");
const barrier = @import("barrier.zig");
const core = @import("../../core/core.zig");
const Backend = @import("backend.zig").Backend;
const observe = @import("result.zig").observe;

pub fn createQueryPool(self: *Backend, query_type: i32, count: u32, pipeline_statistics: u32) !sdk.QueryPool {
    const info: sdk.QueryPoolCreateInfo = .{
        .queryType = query_type,
        .queryCount = count,
        .pipelineStatistics = pipeline_statistics,
    };
    var pool: sdk.QueryPool = 0;
    if (observe(self.fns.device.vkCreateQueryPool(self.dev, &info, null, &pool)) != sdk.SUCCESS) {
        return error.CreationFailed;
    }
    return pool;
}

pub fn destroyQueryPool(self: *Backend, pool: sdk.QueryPool) void {
    if (pool == 0) return;
    _ = observe(self.fns.device.vkDeviceWaitIdle(self.dev));
    self.fns.device.vkDestroyQueryPool(self.dev, pool, null);
}

pub fn resetQueryPool(self: *Backend, pool: sdk.QueryPool, first_query: u32, query_count: u32) void {
    const cmd = self.ensureCmdBuf();
    self.fns.device.vkCmdResetQueryPool(cmd, pool, first_query, query_count);
}

pub fn writeTimestamp(self: *Backend, pool: sdk.QueryPool, query_index: u32, bottom_of_pipe: bool) void {
    const cmd = self.ensureCmdBuf();
    const stage: u32 = if (bottom_of_pipe) sdk.PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT else sdk.PIPELINE_STAGE_TOP_OF_PIPE_BIT;
    self.fns.device.vkCmdWriteTimestamp(cmd, stage, pool, query_index);
}

pub fn beginOcclusionQuery(self: *Backend, pool: sdk.QueryPool, query_index: u32) void {
    const cmd = self.frame.cmd_buf orelse return;
    self.fns.device.vkCmdBeginQuery(cmd, pool, query_index, 0);
}

pub fn endOcclusionQuery(self: *Backend, pool: sdk.QueryPool, query_index: u32) void {
    const cmd = self.frame.cmd_buf orelse return;
    self.fns.device.vkCmdEndQuery(cmd, pool, query_index);
}

pub fn resolveQuerySet(self: *Backend, pool: sdk.QueryPool, first_query: u32, query_count: u32, dst: *core.Buffer, dst_offset: u64, stride: u64) void {
    const cmd = self.ensureCmdBuf();
    const d = &self.fns.device;
    // Ensure previous timestamp/occlusion writes are visible before copy.
    const mem_bar: sdk.MemoryBarrier2 = .{
        .sType = sdk.STRUCTURE_TYPE_MEMORY_BARRIER_2,
        .srcStageMask = sdk.PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
        .srcAccessMask = sdk.ACCESS_2_MEMORY_WRITE_BIT,
        .dstStageMask = sdk.PIPELINE_STAGE_2_COPY_BIT,
        .dstAccessMask = sdk.ACCESS_2_TRANSFER_WRITE_BIT,
    };
    const dep: sdk.DependencyInfo = .{
        .sType = sdk.STRUCTURE_TYPE_DEPENDENCY_INFO,
        .memoryBarrierCount = 1,
        .pMemoryBarriers = &mem_bar,
    };
    d.vkCmdPipelineBarrier2(cmd, &dep);
    barrier.bufferBarrier(d, cmd, dst, barrier.copy_dst);
    d.vkCmdCopyQueryPoolResults(
        cmd,
        pool,
        first_query,
        query_count,
        dst.native.vulkan.buf,
        dst_offset,
        stride,
        sdk.QUERY_RESULT_64_BIT | sdk.QUERY_RESULT_WAIT_BIT,
    );
    barrier.bufferBarrier(d, cmd, dst, barrier.defaultBufferAccessMask(dst.cmn.usage));
}

pub fn dispatchIndirect(self: *Backend, indirect_buf: *core.Buffer, offset: u64) void {
    const cmd = self.frame.cmd_buf orelse return;
    if (!self.bindUniformsIfDirty()) return;
    // Ensure prior compute/copy writes to the indirect buffer are visible to DRAW_INDIRECT.
    const d = &self.fns.device;
    const bbar: sdk.BufferMemoryBarrier2 = .{
        .sType = sdk.STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER_2,
        .srcStageMask = sdk.PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
        .srcAccessMask = sdk.ACCESS_2_MEMORY_WRITE_BIT,
        .dstStageMask = sdk.PIPELINE_STAGE_2_DRAW_INDIRECT_BIT,
        .dstAccessMask = sdk.ACCESS_2_INDIRECT_COMMAND_READ_BIT,
        .srcQueueFamilyIndex = sdk.QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = sdk.QUEUE_FAMILY_IGNORED,
        .buffer = indirect_buf.native.vulkan.buf,
        .offset = offset,
        .size = 12,
    };
    const dep: sdk.DependencyInfo = .{
        .sType = sdk.STRUCTURE_TYPE_DEPENDENCY_INFO,
        .bufferMemoryBarrierCount = 1,
        .pBufferMemoryBarriers = &bbar,
    };
    d.vkCmdPipelineBarrier2(cmd, &dep);
    d.vkCmdDispatchIndirect(cmd, indirect_buf.native.vulkan.buf, offset);
}

pub fn drawIndirect(self: *Backend, indirect_buf: *core.Buffer, offset: u64, indexed: bool, count_buf: ?*core.Buffer, count_offset: u64, max_count: u32) void {
    const cmd = self.frame.cmd_buf orelse return;
    if (!self.bindUniformsIfDirty()) return;
    const d = &self.fns.device;
    const stride: u32 = if (indexed) 20 else 16;
    if (count_buf) |cb| {
        if (indexed) {
            if (d.vkCmdDrawIndexedIndirectCount) |fn_ptr| {
                fn_ptr(cmd, indirect_buf.native.vulkan.buf, offset, cb.native.vulkan.buf, count_offset, max_count, stride);
            }
        } else {
            if (d.vkCmdDrawIndirectCount) |fn_ptr| {
                fn_ptr(cmd, indirect_buf.native.vulkan.buf, offset, cb.native.vulkan.buf, count_offset, max_count, stride);
            }
        }
    } else if (indexed) {
        d.vkCmdDrawIndexedIndirect(cmd, indirect_buf.native.vulkan.buf, offset, max_count, stride);
    } else {
        d.vkCmdDrawIndirect(cmd, indirect_buf.native.vulkan.buf, offset, max_count, stride);
    }
}

pub fn setBlendConstant(self: *Backend, color: [4]f32) void {
    const cmd = self.frame.cmd_buf orelse return;
    self.fns.device.vkCmdSetBlendConstants(cmd, &color);
}

pub fn setStencilReference(self: *Backend, reference: u32) void {
    const cmd = self.frame.cmd_buf orelse return;
    self.fns.device.vkCmdSetStencilReference(cmd, sdk.STENCIL_FACE_FRONT_AND_BACK, reference);
}

pub fn clearBuffer(self: *Backend, buf: *core.Buffer, offset: u64, size: u64) void {
    const cmd = self.ensureCmdBuf();
    const d = &self.fns.device;
    barrier.bufferBarrier(d, cmd, buf, barrier.copy_dst);
    d.vkCmdFillBuffer(cmd, buf.native.vulkan.buf, offset, size, 0);
    barrier.bufferBarrier(d, cmd, buf, barrier.defaultBufferAccessMask(buf.cmn.usage));
}

pub fn clearColorImage(self: *Backend, img: *core.Image, base_mip: u32, mip_count: u32, base_layer: u32, layer_count: u32, rgba: [4]f32) void {
    const cmd = self.ensureCmdBuf();
    const d = &self.fns.device;
    barrier.imageBarrier(d, cmd, img, barrier.copy_dst);
    const val: sdk.ClearColorValue = .{ .float32 = rgba };
    const range: sdk.ImageSubresourceRange = .{
        .aspectMask = sdk.IMAGE_ASPECT_COLOR_BIT,
        .baseMipLevel = base_mip,
        .levelCount = mip_count,
        .baseArrayLayer = base_layer,
        .layerCount = layer_count,
    };
    d.vkCmdClearColorImage(cmd, img.native.vulkan.img, sdk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &val, 1, @ptrCast(&range));
    barrier.imageBarrier(d, cmd, img, barrier.defaultImageAccessMask());
}

pub fn copyImageToBuffer(
    self: *Backend,
    img: *core.Image,
    mip_level: u32,
    origin: [3]u32,
    extent: [3]u32,
    dst: *core.Buffer,
    dst_offset: u64,
    row_pixels: u32,
    rows_per_image: u32,
) void {
    const cmd = self.ensureCmdBuf();
    const d = &self.fns.device;
    const is3d = img.cmn.type == .@"3d";
    barrier.imageBarrier(d, cmd, img, barrier.copy_src);
    barrier.bufferBarrier(d, cmd, dst, barrier.copy_dst);
    const region: sdk.BufferImageCopy = .{
        .bufferOffset = dst_offset,
        .bufferRowLength = row_pixels,
        .bufferImageHeight = rows_per_image,
        .imageSubresource = .{
            .aspectMask = sdk.IMAGE_ASPECT_COLOR_BIT,
            .mipLevel = mip_level,
            .baseArrayLayer = if (is3d) 0 else origin[2],
            .layerCount = if (is3d) 1 else extent[2],
        },
        .imageOffset = .{ .x = @intCast(origin[0]), .y = @intCast(origin[1]), .z = if (is3d) @intCast(origin[2]) else 0 },
        .imageExtent = .{ .width = extent[0], .height = extent[1], .depth = if (is3d) extent[2] else 1 },
    };
    d.vkCmdCopyImageToBuffer(cmd, img.native.vulkan.img, sdk.IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, dst.native.vulkan.buf, 1, @ptrCast(&region));
    barrier.imageBarrier(d, cmd, img, barrier.defaultImageAccessMask());
    barrier.bufferBarrier(d, cmd, dst, barrier.defaultBufferAccessMask(dst.cmn.usage));
}

pub fn copyImageToImage(
    self: *Backend,
    src: *core.Image,
    src_mip: u32,
    src_origin: [3]u32,
    dst: *core.Image,
    dst_mip: u32,
    dst_origin: [3]u32,
    extent: [3]u32,
) void {
    const cmd = self.ensureCmdBuf();
    const d = &self.fns.device;
    const src_3d = src.cmn.type == .@"3d";
    const dst_3d = dst.cmn.type == .@"3d";
    barrier.imageBarrier(d, cmd, src, barrier.copy_src);
    barrier.imageBarrier(d, cmd, dst, barrier.copy_dst);
    const region: sdk.ImageCopy = .{
        .srcSubresource = .{
            .aspectMask = sdk.IMAGE_ASPECT_COLOR_BIT,
            .mipLevel = src_mip,
            .baseArrayLayer = if (src_3d) 0 else src_origin[2],
            .layerCount = if (src_3d) 1 else extent[2],
        },
        .srcOffset = .{ .x = @intCast(src_origin[0]), .y = @intCast(src_origin[1]), .z = if (src_3d) @intCast(src_origin[2]) else 0 },
        .dstSubresource = .{
            .aspectMask = sdk.IMAGE_ASPECT_COLOR_BIT,
            .mipLevel = dst_mip,
            .baseArrayLayer = if (dst_3d) 0 else dst_origin[2],
            .layerCount = if (dst_3d) 1 else extent[2],
        },
        .dstOffset = .{ .x = @intCast(dst_origin[0]), .y = @intCast(dst_origin[1]), .z = if (dst_3d) @intCast(dst_origin[2]) else 0 },
        .extent = .{ .width = extent[0], .height = extent[1], .depth = if (src_3d or dst_3d) extent[2] else 1 },
    };
    d.vkCmdCopyImage(cmd, src.native.vulkan.img, sdk.IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, dst.native.vulkan.img, sdk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, @ptrCast(&region));
    barrier.imageBarrier(d, cmd, src, barrier.defaultImageAccessMask());
    barrier.imageBarrier(d, cmd, dst, barrier.defaultImageAccessMask());
}

pub fn insertDebugMarker(self: *Backend, name: [*:0]const u8) void {
    const cmd = self.frame.cmd_buf orelse return;
    const insert = self.fns.device.vkCmdInsertDebugUtilsLabelEXT orelse return;
    const lbl: sdk.DebugUtilsLabelEXT = .{
        .sType = sdk.STRUCTURE_TYPE_DEBUG_UTILS_LABEL_EXT,
        .pLabelName = name,
        .color = .{ 0, 0, 0, 0 },
    };
    insert(cmd, &lbl);
}
