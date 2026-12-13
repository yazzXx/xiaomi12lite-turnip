/*
 * Turnip PGO/BOLT training workload.
 *
 * Runs on the real device GPU through the Freedreno Vulkan HAL (KGSL). The
 * goal is broad, deterministic driver coverage rather than a benchmark score:
 *
 *   - instance/device/queue setup, memory allocation and mapping
 *   - buffer/image creation, staging uploads, image layout transitions
 *   - 12 graphics pipelines per iteration (4 fragment shaders x 3 blend/depth/
 *     cull states) with a specialization constant, MSAA 4x + resolve
 *   - indexed draw with vertex buffer, uniform buffer updates, texture sampling
 *   - compute pipelines: storage buffer + storage image writes, push constants,
 *     shared memory reduction and atomics
 *   - image->buffer and buffer->buffer copies, fences and queue submits
 *
 * Every iteration reads the results back and verifies them on the CPU. A run
 * that silently fails to execute on the GPU (or corrupts the output) aborts
 * with a non-zero exit code, so collected profiles always describe real work.
 *
 * SPDX-License-Identifier: MIT
 */
#define VK_NO_PROTOTYPES 1
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdarg.h>
#include <inttypes.h>

#include <vulkan/vulkan.h>
#include <hardware/hwvulkan.h>

#include "shaders/turnip_shaders.h"

#define COLOR_FORMAT VK_FORMAT_R8G8B8A8_UNORM
#define TEX_W 64
#define TEX_H 64
#define COLOR_W 64
#define COLOR_H 64
#define SIMG_W 64
#define SIMG_H 16
#define COMP_COUNT (SIMG_W * SIMG_H)
#define NUM_FRAG 4
#define NUM_STATE 3
#define NUM_GFX (NUM_FRAG * NUM_STATE)

#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))

static void
die(const char *fmt, ...)
{
   va_list ap;
   va_start(ap, fmt);
   fprintf(stderr, "turnip-train: ");
   vfprintf(stderr, fmt, ap);
   fprintf(stderr, "\n");
   va_end(ap);
   exit(1);
}

#define VK_CHECK(expr)                                                        \
   do {                                                                       \
      VkResult res_ = (expr);                                                  \
      if (res_ != VK_SUCCESS)                                                  \
         die("%s failed: %d", #expr, (int)res_);                               \
   } while (0)

/* Function table, filled from the HAL's vkGetInstanceProcAddr. */
#define TRAIN_FUNCS(X)                                                        \
   X(vkDestroyInstance)                                                       \
   X(vkEnumeratePhysicalDevices)                                              \
   X(vkGetPhysicalDeviceProperties)                                           \
   X(vkGetPhysicalDeviceMemoryProperties)                                     \
   X(vkGetPhysicalDeviceQueueFamilyProperties)                                \
   X(vkGetPhysicalDeviceFormatProperties)                                     \
   X(vkGetPhysicalDeviceImageFormatProperties)                                \
   X(vkCreateDevice)                                                          \
   X(vkDestroyDevice)                                                         \
   X(vkGetDeviceQueue)                                                        \
   X(vkDeviceWaitIdle)                                                        \
   X(vkCreateBuffer)                                                          \
   X(vkDestroyBuffer)                                                         \
   X(vkGetBufferMemoryRequirements)                                           \
   X(vkCreateImage)                                                           \
   X(vkDestroyImage)                                                          \
   X(vkGetImageMemoryRequirements)                                            \
   X(vkAllocateMemory)                                                        \
   X(vkFreeMemory)                                                            \
   X(vkBindBufferMemory)                                                      \
   X(vkBindImageMemory)                                                       \
   X(vkMapMemory)                                                             \
   X(vkUnmapMemory)                                                           \
   X(vkCreateImageView)                                                       \
   X(vkDestroyImageView)                                                      \
   X(vkCreateSampler)                                                         \
   X(vkDestroySampler)                                                        \
   X(vkCreateShaderModule)                                                    \
   X(vkDestroyShaderModule)                                                   \
   X(vkCreateDescriptorSetLayout)                                             \
   X(vkDestroyDescriptorSetLayout)                                            \
   X(vkCreatePipelineLayout)                                                  \
   X(vkDestroyPipelineLayout)                                                 \
   X(vkCreateDescriptorPool)                                                  \
   X(vkDestroyDescriptorPool)                                                 \
   X(vkAllocateDescriptorSets)                                                \
   X(vkUpdateDescriptorSets)                                                  \
   X(vkCreateRenderPass)                                                      \
   X(vkDestroyRenderPass)                                                     \
   X(vkCreateFramebuffer)                                                     \
   X(vkDestroyFramebuffer)                                                    \
   X(vkCreateGraphicsPipelines)                                               \
   X(vkCreateComputePipelines)                                                \
   X(vkDestroyPipeline)                                                       \
   X(vkCreateCommandPool)                                                     \
   X(vkDestroyCommandPool)                                                    \
   X(vkAllocateCommandBuffers)                                                \
   X(vkFreeCommandBuffers)                                                    \
   X(vkResetCommandPool)                                                      \
   X(vkBeginCommandBuffer)                                                    \
   X(vkEndCommandBuffer)                                                      \
   X(vkCmdBeginRenderPass)                                                    \
   X(vkCmdEndRenderPass)                                                      \
   X(vkCmdBindPipeline)                                                       \
   X(vkCmdBindDescriptorSets)                                                 \
   X(vkCmdBindVertexBuffers)                                                  \
   X(vkCmdBindIndexBuffer)                                                    \
   X(vkCmdDrawIndexed)                                                        \
   X(vkCmdDispatch)                                                           \
   X(vkCmdPushConstants)                                                      \
   X(vkCmdPipelineBarrier)                                                    \
   X(vkCmdCopyImageToBuffer)                                                  \
   X(vkCmdCopyBuffer)                                                         \
   X(vkCmdCopyBufferToImage)                                                  \
   X(vkCmdUpdateBuffer)                                                       \
   X(vkCmdFillBuffer)                                                         \
   X(vkCmdSetViewport)                                                        \
   X(vkCmdSetScissor)                                                         \
   X(vkCreateFence)                                                           \
   X(vkDestroyFence)                                                          \
   X(vkWaitForFences)                                                         \
   X(vkResetFences)                                                           \
   X(vkQueueSubmit)

typedef struct {
   PFN_vkGetInstanceProcAddr gipa;
#define DECL(name) PFN_##name name;
   TRAIN_FUNCS(DECL)
#undef DECL

   VkInstance instance;
   VkPhysicalDevice phys;
   VkPhysicalDeviceProperties props;
   VkPhysicalDeviceMemoryProperties mem;
   VkDevice dev;
   VkQueue queue;
   uint32_t qfam;
   uint32_t samples;
   VkFormat depth_format;

   VkCommandPool pool;
   VkCommandBuffer cmd;
   VkFence fence;

   VkDescriptorSetLayout gfx_dsl;
   VkDescriptorSetLayout comp_dsl;
   VkPipelineLayout gfx_pl;
   VkPipelineLayout comp_pl;
   VkDescriptorPool dpool;
   VkDescriptorSet gfx_set;
   VkDescriptorSet comp_set;

   VkRenderPass rp;
   VkFramebuffer fb;
   VkSampler sampler;

   VkImage color_ms, depth, resolve, tex, simg;
   VkDeviceMemory color_ms_mem, depth_mem, resolve_mem, tex_mem, simg_mem;
   VkImageView color_ms_view, depth_view, resolve_view, tex_view, simg_view;

   VkBuffer vbo, ibo, ubo, ssbo, staging;
   VkDeviceMemory vbo_mem, ibo_mem, ubo_mem, ssbo_mem, staging_mem;
   VkBuffer color_rb, ssbo_rb, simg_rb;
   VkDeviceMemory color_rb_mem, ssbo_rb_mem, simg_rb_mem;
   uint8_t *color_rb_ptr, *simg_rb_ptr;
   uint32_t *ssbo_rb_ptr;
   uint32_t *ssbo_ptr;

   void *hal_dev;
   void *hal_lib;
} Ctx;

static uint32_t
find_mem_type(Ctx *c, uint32_t bits, VkMemoryPropertyFlags want)
{
   for (uint32_t i = 0; i < c->mem.memoryTypeCount; i++) {
      if ((bits & (1u << i)) &&
          (c->mem.memoryTypes[i].propertyFlags & want) == want)
         return i;
   }
   die("no memory type for bits=0x%x want=0x%x", bits, (unsigned)want);
   return 0;
}

static VkDeviceMemory
alloc_mem(Ctx *c, VkMemoryRequirements *req, VkMemoryPropertyFlags want)
{
   VkMemoryAllocateInfo ai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = req->size,
      .memoryTypeIndex = find_mem_type(c, req->memoryTypeBits, want),
   };
   VkDeviceMemory mem = VK_NULL_HANDLE;
   VK_CHECK(c->vkAllocateMemory(c->dev, &ai, NULL, &mem));
   return mem;
}

static void
create_buf(Ctx *c, VkDeviceSize size, VkBufferUsageFlags usage,
           VkMemoryPropertyFlags want, VkBuffer *buf, VkDeviceMemory *mem,
           void **ptr)
{
   VkBufferCreateInfo bi = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = size,
      .usage = usage,
      .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
   };
   VK_CHECK(c->vkCreateBuffer(c->dev, &bi, NULL, buf));
   VkMemoryRequirements req;
   c->vkGetBufferMemoryRequirements(c->dev, *buf, &req);
   *mem = alloc_mem(c, &req, want);
   VK_CHECK(c->vkBindBufferMemory(c->dev, *buf, *mem, 0));
   if (ptr) {
      VK_CHECK(c->vkMapMemory(c->dev, *mem, 0, VK_WHOLE_SIZE, 0, ptr));
   }
}

static void
create_img(Ctx *c, VkFormat fmt, uint32_t w, uint32_t h,
           VkSampleCountFlagBits samples, VkImageUsageFlags usage,
           VkImageAspectFlags aspect, VkImage *img, VkDeviceMemory *mem,
           VkImageView *view)
{
   VkImageCreateInfo ii = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
      .imageType = VK_IMAGE_TYPE_2D,
      .format = fmt,
      .extent = { w, h, 1 },
      .mipLevels = 1,
      .arrayLayers = 1,
      .samples = samples,
      .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = usage,
      .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
      .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
   };
   VK_CHECK(c->vkCreateImage(c->dev, &ii, NULL, img));
   VkMemoryRequirements req;
   c->vkGetImageMemoryRequirements(c->dev, *img, &req);
   *mem = alloc_mem(c, &req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
   VK_CHECK(c->vkBindImageMemory(c->dev, *img, *mem, 0));

   VkImageViewCreateInfo vi = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
      .image = *img,
      .viewType = VK_IMAGE_VIEW_TYPE_2D,
      .format = fmt,
      .components = { VK_COMPONENT_SWIZZLE_IDENTITY,
                      VK_COMPONENT_SWIZZLE_IDENTITY,
                      VK_COMPONENT_SWIZZLE_IDENTITY,
                      VK_COMPONENT_SWIZZLE_IDENTITY },
      .subresourceRange = { aspect, 0, 1, 0, 1 },
   };
   VK_CHECK(c->vkCreateImageView(c->dev, &vi, NULL, view));
}

static void
mem_barrier(Ctx *c, VkCommandBuffer cmd, VkPipelineStageFlags src_stage,
            VkAccessFlags src_access, VkPipelineStageFlags dst_stage,
            VkAccessFlags dst_access)
{
   VkMemoryBarrier mb = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
      .srcAccessMask = src_access,
      .dstAccessMask = dst_access,
   };
   c->vkCmdPipelineBarrier(cmd, src_stage, dst_stage, 0, 1, &mb, 0, NULL, 0,
                           NULL);
}

static void
img_barrier(Ctx *c, VkCommandBuffer cmd, VkImage img,
            VkImageLayout from, VkImageLayout to, VkPipelineStageFlags src_stage,
            VkAccessFlags src_access, VkPipelineStageFlags dst_stage,
            VkAccessFlags dst_access)
{
   VkImageMemoryBarrier ib = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
      .srcAccessMask = src_access,
      .dstAccessMask = dst_access,
      .oldLayout = from,
      .newLayout = to,
      .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .image = img,
      .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
   };
   c->vkCmdPipelineBarrier(cmd, src_stage, dst_stage, 0, 0, NULL, 0, NULL, 1,
                           &ib);
}

static void
submit(Ctx *c, VkCommandBuffer cmd)
{
   VkSubmitInfo si = {
      .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1,
      .pCommandBuffers = &cmd,
   };
   VK_CHECK(c->vkQueueSubmit(c->queue, 1, &si, c->fence));
   VK_CHECK(c->vkWaitForFences(c->dev, 1, &c->fence, VK_TRUE, UINT64_MAX));
   VK_CHECK(c->vkResetFences(c->dev, 1, &c->fence));
}

static VkShaderModule
shader(Ctx *c, const uint32_t *spv, uint32_t size)
{
   VkShaderModuleCreateInfo si = {
      .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
      .codeSize = size,
      .pCode = spv,
   };
   VkShaderModule mod = VK_NULL_HANDLE;
   VK_CHECK(c->vkCreateShaderModule(c->dev, &si, NULL, &mod));
   return mod;
}

static void
init_hal(Ctx *c, const char *so_path)
{
   c->hal_lib = dlopen(so_path, RTLD_NOW | RTLD_LOCAL);
   if (!c->hal_lib)
      die("dlopen(%s): %s", so_path, dlerror());

   hwvulkan_module_t *mod = (hwvulkan_module_t *)dlsym(c->hal_lib, "HMI");
   if (!mod)
      die("dlsym(HMI): %s", dlerror());

   struct hw_device_t *hdev = NULL;
   int rc = mod->common.methods->open(&mod->common, HWVULKAN_DEVICE_0, &hdev);
   if (rc != 0 || !hdev)
      die("HWVULKAN_DEVICE_0 open failed: %d", rc);
   c->hal_dev = hdev;
   c->gipa = ((hwvulkan_device_t *)hdev)->GetInstanceProcAddr;

   PFN_vkCreateInstance create_instance =
      (PFN_vkCreateInstance)c->gipa(NULL, "vkCreateInstance");
   if (!create_instance)
      die("HAL has no vkCreateInstance");

   VkApplicationInfo app = {
      .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
      .pApplicationName = "turnip-train",
      .applicationVersion = 1,
      .pEngineName = "none",
      .engineVersion = 1,
      .apiVersion = VK_API_VERSION_1_1,
   };
   VkInstanceCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &app,
   };
   VK_CHECK(create_instance(&ici, NULL, &c->instance));

#define LOAD(name)                                                            \
   do {                                                                       \
      c->name = (PFN_##name)c->gipa(c->instance, #name);                      \
      if (!c->name)                                                           \
         die("missing entry point %s", #name);                                \
   } while (0);
   TRAIN_FUNCS(LOAD)
#undef LOAD

   uint32_t count = 0;
   VK_CHECK(c->vkEnumeratePhysicalDevices(c->instance, &count, NULL));
   if (count == 0)
      die("no Vulkan physical device");
   VkPhysicalDevice *devs = calloc(count, sizeof(*devs));
   VK_CHECK(c->vkEnumeratePhysicalDevices(c->instance, &count, devs));
   c->phys = devs[0];
   free(devs);
   c->vkGetPhysicalDeviceProperties(c->phys, &c->props);
   c->vkGetPhysicalDeviceMemoryProperties(c->phys, &c->mem);

   printf("device: %s\n", c->props.deviceName);
   printf("driver: 0x%08x  api: %u.%u.%u\n", c->props.driverVersion,
          VK_API_VERSION_MAJOR(c->props.apiVersion),
          VK_API_VERSION_MINOR(c->props.apiVersion),
          VK_API_VERSION_PATCH(c->props.apiVersion));

   uint32_t qcount = 0;
   c->vkGetPhysicalDeviceQueueFamilyProperties(c->phys, &qcount, NULL);
   VkQueueFamilyProperties *qf = calloc(qcount, sizeof(*qf));
   c->vkGetPhysicalDeviceQueueFamilyProperties(c->phys, &qcount, qf);
   int32_t chosen = -1;
   for (uint32_t i = 0; i < qcount; i++) {
      if ((qf[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) &&
          (qf[i].queueFlags & VK_QUEUE_COMPUTE_BIT)) {
         chosen = (int32_t)i;
         break;
      }
   }
   if (chosen < 0)
      die("no graphics+compute queue family");
   c->qfam = (uint32_t)chosen;
   free(qf);

   float prio = 1.0f;
   VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = c->qfam,
      .queueCount = 1,
      .pQueuePriorities = &prio,
   };
   VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
   };
   VK_CHECK(c->vkCreateDevice(c->phys, &dci, NULL, &c->dev));
   c->vkGetDeviceQueue(c->dev, c->qfam, 0, &c->queue);

   VkCommandPoolCreateInfo cpi = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
      .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
      .queueFamilyIndex = c->qfam,
   };
   VK_CHECK(c->vkCreateCommandPool(c->dev, &cpi, NULL, &c->pool));

   VkCommandBufferAllocateInfo cbai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = c->pool,
      .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
      .commandBufferCount = 1,
   };
   VK_CHECK(c->vkAllocateCommandBuffers(c->dev, &cbai, &c->cmd));

   VkFenceCreateInfo fci = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
   VK_CHECK(c->vkCreateFence(c->dev, &fci, NULL, &c->fence));

   /* MSAA 4x is used to exercise the resolve path; fall back to 1x. */
   VkImageFormatProperties ifp;
   VkResult r = c->vkGetPhysicalDeviceImageFormatProperties(
      c->phys, COLOR_FORMAT, VK_IMAGE_TYPE_2D, VK_IMAGE_TILING_OPTIMAL,
      VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, 0, &ifp);
   c->samples = 1;
   if (r == VK_SUCCESS && (ifp.sampleCounts & VK_SAMPLE_COUNT_4_BIT))
      c->samples = 4;

   c->depth_format = VK_FORMAT_D32_SFLOAT;
   VkFormatProperties fp;
   c->vkGetPhysicalDeviceFormatProperties(c->phys, VK_FORMAT_D32_SFLOAT, &fp);
   if (!(fp.optimalTilingFeatures &
         VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT)) {
      c->depth_format = VK_FORMAT_D24_UNORM_S8_UINT;
      c->vkGetPhysicalDeviceFormatProperties(c->phys, c->depth_format, &fp);
      if (!(fp.optimalTilingFeatures &
            VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT))
         die("no usable depth format");
   }

   c->vkGetPhysicalDeviceFormatProperties(c->phys, COLOR_FORMAT, &fp);
   if (!(fp.optimalTilingFeatures & VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT))
      die("RGBA8 storage images are not supported");
}

static void
create_resources(Ctx *c)
{
   VkSampleCountFlagBits ms = (VkSampleCountFlagBits)c->samples;

   create_img(c, COLOR_FORMAT, COLOR_W, COLOR_H, ms,
              VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
                 VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
              VK_IMAGE_ASPECT_COLOR_BIT, &c->color_ms, &c->color_ms_mem,
              &c->color_ms_view);
   create_img(c, c->depth_format, COLOR_W, COLOR_H, ms,
              VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT,
              VK_IMAGE_ASPECT_DEPTH_BIT, &c->depth, &c->depth_mem,
              &c->depth_view);
   create_img(c, COLOR_FORMAT, COLOR_W, COLOR_H, VK_SAMPLE_COUNT_1_BIT,
              VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
                 VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
              VK_IMAGE_ASPECT_COLOR_BIT, &c->resolve, &c->resolve_mem,
              &c->resolve_view);

   create_img(c, COLOR_FORMAT, TEX_W, TEX_H, VK_SAMPLE_COUNT_1_BIT,
              VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
              VK_IMAGE_ASPECT_COLOR_BIT, &c->tex, &c->tex_mem, &c->tex_view);
   create_img(c, COLOR_FORMAT, SIMG_W, SIMG_H, VK_SAMPLE_COUNT_1_BIT,
              VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
              VK_IMAGE_ASPECT_COLOR_BIT, &c->simg, &c->simg_mem,
              &c->simg_view);

   VkSamplerCreateInfo sci = {
      .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
      .magFilter = VK_FILTER_LINEAR,
      .minFilter = VK_FILTER_LINEAR,
      .mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST,
      .addressModeU = VK_SAMPLER_ADDRESS_MODE_REPEAT,
      .addressModeV = VK_SAMPLER_ADDRESS_MODE_REPEAT,
      .addressModeW = VK_SAMPLER_ADDRESS_MODE_REPEAT,
      .maxLod = 1.0f,
   };
   VK_CHECK(c->vkCreateSampler(c->dev, &sci, NULL, &c->sampler));

   const VkMemoryPropertyFlags host =
      VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
   const VkMemoryPropertyFlags dev_local =
      VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;

   create_buf(c, 4 * 16, VK_BUFFER_USAGE_VERTEX_BUFFER_BIT |
                             VK_BUFFER_USAGE_TRANSFER_DST_BIT,
              dev_local, &c->vbo, &c->vbo_mem, NULL);
   create_buf(c, 6 * 2, VK_BUFFER_USAGE_INDEX_BUFFER_BIT |
                            VK_BUFFER_USAGE_TRANSFER_DST_BIT,
              dev_local, &c->ibo, &c->ibo_mem, NULL);
   create_buf(c, 16, VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT |
                         VK_BUFFER_USAGE_TRANSFER_DST_BIT,
              dev_local, &c->ubo, &c->ubo_mem, NULL);
   create_buf(c, (COMP_COUNT + 1) * 4,
              VK_BUFFER_USAGE_STORAGE_BUFFER_BIT |
                 VK_BUFFER_USAGE_TRANSFER_DST_BIT |
                 VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
              dev_local, &c->ssbo, &c->ssbo_mem, NULL);
   create_buf(c, 1 << 16, VK_BUFFER_USAGE_TRANSFER_SRC_BIT, host, &c->staging,
              &c->staging_mem, (void **)&c->ssbo_ptr);

   create_buf(c, COLOR_W * COLOR_H * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT, host,
              &c->color_rb, &c->color_rb_mem, (void **)&c->color_rb_ptr);
   create_buf(c, (COMP_COUNT + 1) * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT, host,
              &c->ssbo_rb, &c->ssbo_rb_mem, (void **)&c->ssbo_rb_ptr);
   create_buf(c, SIMG_W * SIMG_H * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT, host,
              &c->simg_rb, &c->simg_rb_mem, (void **)&c->simg_rb_ptr);

   /* ---- one-time uploads and layout transitions ---------------------- */
   VkCommandBufferAllocateInfo cai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = c->pool,
      .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
      .commandBufferCount = 1,
   };
   VkCommandBuffer setup;
   VK_CHECK(c->vkAllocateCommandBuffers(c->dev, &cai, &setup));
   VkCommandBufferBeginInfo bi = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
   };
   VK_CHECK(c->vkBeginCommandBuffer(setup, &bi));

   float verts[4][4] = {
      { -1.0f, -1.0f, 0.0f, 1.0f },
      { 1.0f, -1.0f, 1.0f, 1.0f },
      { 1.0f, 1.0f, 1.0f, 0.0f },
      { -1.0f, 1.0f, 0.0f, 0.0f },
   };
   uint16_t idx[6] = { 0, 1, 2, 0, 2, 3 };
   memcpy(c->ssbo_ptr, verts, sizeof(verts));
   const VkDeviceSize vert_off = 0;
   const VkDeviceSize idx_off = 256;
   memcpy(c->ssbo_ptr + idx_off / 4, idx, sizeof(idx));
   const VkDeviceSize tex_off = 512;
   uint8_t *texels = (uint8_t *)c->ssbo_ptr + tex_off;
   for (int y = 0; y < TEX_H; y++) {
      for (int x = 0; x < TEX_W; x++) {
         texels[(y * TEX_W + x) * 4 + 0] = (uint8_t)(x * 4);
         texels[(y * TEX_W + x) * 4 + 1] = (uint8_t)(y * 4);
         texels[(y * TEX_W + x) * 4 + 2] = (uint8_t)((x ^ y) * 4);
         texels[(y * TEX_W + x) * 4 + 3] = 255;
      }
   }
   const VkDeviceSize init_off = 8192;
   uint32_t *init = (uint32_t *)((uint8_t *)c->ssbo_ptr + init_off);
   for (uint32_t i = 0; i < COMP_COUNT + 1; i++)
      init[i] = 0xdeadbeefu ^ i;
   init[COMP_COUNT] = 0;

   VkBufferCopy cpy = { .srcOffset = vert_off, .dstOffset = 0, .size = sizeof(verts) };
   c->vkCmdCopyBuffer(setup, c->staging, c->vbo, 1, &cpy);
   cpy = (VkBufferCopy){ .srcOffset = idx_off, .dstOffset = 0, .size = sizeof(idx) };
   c->vkCmdCopyBuffer(setup, c->staging, c->ibo, 1, &cpy);
   cpy = (VkBufferCopy){ .srcOffset = init_off, .dstOffset = 0,
                         .size = (COMP_COUNT + 1) * 4 };
   c->vkCmdCopyBuffer(setup, c->staging, c->ssbo, 1, &cpy);

   img_barrier(c, setup, c->tex, VK_IMAGE_LAYOUT_UNDEFINED,
               VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
               0, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_ACCESS_TRANSFER_WRITE_BIT);
   VkBufferImageCopy bic = {
      .bufferOffset = tex_off,
      .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
      .imageExtent = { TEX_W, TEX_H, 1 },
   };
   c->vkCmdCopyBufferToImage(setup, c->staging, c->tex,
                             VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bic);
   img_barrier(c, setup, c->tex, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
               VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
               VK_PIPELINE_STAGE_TRANSFER_BIT, VK_ACCESS_TRANSFER_WRITE_BIT,
               VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
               VK_ACCESS_SHADER_READ_BIT);
   img_barrier(c, setup, c->simg, VK_IMAGE_LAYOUT_UNDEFINED,
               VK_IMAGE_LAYOUT_GENERAL, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, 0,
               VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
               VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
   mem_barrier(c, setup, VK_PIPELINE_STAGE_TRANSFER_BIT,
               VK_ACCESS_TRANSFER_WRITE_BIT,
               VK_PIPELINE_STAGE_VERTEX_SHADER_BIT |
                  VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT |
                  VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
               VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
   VK_CHECK(c->vkEndCommandBuffer(setup));
   submit(c, setup);
   c->vkFreeCommandBuffers(c->dev, c->pool, 1, &setup);

   /* ---- descriptors ------------------------------------------------- */
   VkDescriptorSetLayoutBinding gb[2] = {
      { 0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1,
        VK_SHADER_STAGE_FRAGMENT_BIT, NULL },
      { 1, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1,
        VK_SHADER_STAGE_FRAGMENT_BIT, NULL },
   };
   VkDescriptorSetLayoutCreateInfo dsl = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 2,
      .pBindings = gb,
   };
   VK_CHECK(c->vkCreateDescriptorSetLayout(c->dev, &dsl, NULL, &c->gfx_dsl));

   VkDescriptorSetLayoutBinding cb[2] = {
      { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1,
        VK_SHADER_STAGE_COMPUTE_BIT, NULL },
      { 1, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 1,
        VK_SHADER_STAGE_COMPUTE_BIT, NULL },
   };
   dsl.pBindings = cb;
   VK_CHECK(c->vkCreateDescriptorSetLayout(c->dev, &dsl, NULL, &c->comp_dsl));

   VkDescriptorPoolSize ps[4] = {
      { VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 4 },
      { VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 4 },
      { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 4 },
      { VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 4 },
   };
   VkDescriptorPoolCreateInfo dpi = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
      .maxSets = 8,
      .poolSizeCount = 4,
      .pPoolSizes = ps,
   };
   VK_CHECK(c->vkCreateDescriptorPool(c->dev, &dpi, NULL, &c->dpool));

   VkDescriptorSetAllocateInfo dsai = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
      .descriptorPool = c->dpool,
      .descriptorSetCount = 1,
      .pSetLayouts = &c->gfx_dsl,
   };
   VK_CHECK(c->vkAllocateDescriptorSets(c->dev, &dsai, &c->gfx_set));
   dsai.pSetLayouts = &c->comp_dsl;
   VK_CHECK(c->vkAllocateDescriptorSets(c->dev, &dsai, &c->comp_set));

   VkDescriptorImageInfo dii = {
      .sampler = c->sampler,
      .imageView = c->tex_view,
      .imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
   };
   VkDescriptorBufferInfo dbi = { .buffer = c->ubo, .offset = 0, .range = 16 };
   VkDescriptorImageInfo sii = {
      .imageView = c->simg_view,
      .imageLayout = VK_IMAGE_LAYOUT_GENERAL,
   };
   VkDescriptorBufferInfo sbi = { .buffer = c->ssbo, .offset = 0,
                                  .range = VK_WHOLE_SIZE };
   VkWriteDescriptorSet w[4] = {
      { .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = c->gfx_set, .dstBinding = 0, .descriptorCount = 1,
        .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
        .pImageInfo = &dii },
      { .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = c->gfx_set, .dstBinding = 1, .descriptorCount = 1,
        .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
        .pBufferInfo = &dbi },
      { .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = c->comp_set, .dstBinding = 0, .descriptorCount = 1,
        .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
        .pBufferInfo = &sbi },
      { .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = c->comp_set, .dstBinding = 1, .descriptorCount = 1,
        .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,
        .pImageInfo = &sii },
   };
   c->vkUpdateDescriptorSets(c->dev, 4, w, 0, NULL);

   VkPushConstantRange pcr = { VK_SHADER_STAGE_COMPUTE_BIT, 0, 8 };
   VkPipelineLayoutCreateInfo pli = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 1,
      .pSetLayouts = &c->gfx_dsl,
   };
   VK_CHECK(c->vkCreatePipelineLayout(c->dev, &pli, NULL, &c->gfx_pl));
   pli.pSetLayouts = &c->comp_dsl;
   pli.pushConstantRangeCount = 1;
   pli.pPushConstantRanges = &pcr;
   VK_CHECK(c->vkCreatePipelineLayout(c->dev, &pli, NULL, &c->comp_pl));

   /* ---- render pass ------------------------------------------------- */
   VkAttachmentDescription att[3];
   uint32_t natt = 0;
   att[natt++] = (VkAttachmentDescription){
      .format = COLOR_FORMAT,
      .samples = ms,
      .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
      .storeOp = c->samples > 1 ? VK_ATTACHMENT_STORE_OP_DONT_CARE
                                : VK_ATTACHMENT_STORE_OP_STORE,
      .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
      .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
      .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
      .finalLayout = c->samples > 1 ? VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
                                    : VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
   };
   att[natt++] = (VkAttachmentDescription){
      .format = c->depth_format,
      .samples = ms,
      .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
      .storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
      .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
      .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
      .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
      .finalLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL,
   };
   if (c->samples > 1) {
      att[natt++] = (VkAttachmentDescription){
         .format = COLOR_FORMAT,
         .samples = VK_SAMPLE_COUNT_1_BIT,
         .loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
         .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
         .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
         .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
         .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
         .finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
      };
   }
   VkAttachmentReference color_ref = { 0,
                                       VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
   VkAttachmentReference depth_ref = { 1,
                                       VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL };
   VkAttachmentReference resolve_ref = { 2,
                                         VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
   VkSubpassDescription sub = {
      .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
      .colorAttachmentCount = 1,
      .pColorAttachments = &color_ref,
      .pDepthStencilAttachment = &depth_ref,
      .pResolveAttachments = c->samples > 1 ? &resolve_ref : NULL,
   };
   VkSubpassDependency dep = {
      .srcSubpass = VK_SUBPASS_EXTERNAL,
      .dstSubpass = 0,
      .srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
      .dstStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT |
                      VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT,
      .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT |
                       VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,
   };
   VkRenderPassCreateInfo rpi = {
      .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
      .attachmentCount = natt,
      .pAttachments = att,
      .subpassCount = 1,
      .pSubpasses = &sub,
      .dependencyCount = 1,
      .pDependencies = &dep,
   };
   VK_CHECK(c->vkCreateRenderPass(c->dev, &rpi, NULL, &c->rp));

   VkImageView views[3];
   uint32_t nviews = 0;
   views[nviews++] = c->color_ms_view;
   views[nviews++] = c->depth_view;
   if (c->samples > 1)
      views[nviews++] = c->resolve_view;
   VkFramebufferCreateInfo fbi = {
      .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
      .renderPass = c->rp,
      .attachmentCount = nviews,
      .pAttachments = views,
      .width = COLOR_W,
      .height = COLOR_H,
      .layers = 1,
   };
   VK_CHECK(c->vkCreateFramebuffer(c->dev, &fbi, NULL, &c->fb));
}

static VkPipeline
make_gfx_pipeline(Ctx *c, VkShaderModule vs, VkShaderModule fs, int state,
                  float spec_scale)
{
   VkSpecializationMapEntry sme = { 0, 0, sizeof(float) };
   VkSpecializationInfo spec = {
      .mapEntryCount = 1,
      .pMapEntries = &sme,
      .dataSize = sizeof(float),
      .pData = &spec_scale,
   };
   VkPipelineShaderStageCreateInfo stages[2] = {
      { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
        .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vs, .pName = "main" },
      { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
        .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs, .pName = "main",
        .pSpecializationInfo = &spec },
   };
   VkVertexInputBindingDescription vib = {
      .binding = 0, .stride = 16, .inputRate = VK_VERTEX_INPUT_RATE_VERTEX
   };
   VkVertexInputAttributeDescription via[2] = {
      { 0, 0, VK_FORMAT_R32G32_SFLOAT, 0 },
      { 1, 0, VK_FORMAT_R32G32_SFLOAT, 8 },
   };
   VkPipelineVertexInputStateCreateInfo vin = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
      .vertexBindingDescriptionCount = 1,
      .pVertexBindingDescriptions = &vib,
      .vertexAttributeDescriptionCount = 2,
      .pVertexAttributeDescriptions = via,
   };
   VkPipelineInputAssemblyStateCreateInfo ia = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
      .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
   };
   VkViewport vp = { 0, 0, COLOR_W, COLOR_H, 0, 1 };
   VkRect2D sc = { { 0, 0 }, { COLOR_W, COLOR_H } };
   VkPipelineViewportStateCreateInfo vps = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
      .viewportCount = 1,
      .pViewports = &vp,
      .scissorCount = 1,
      .pScissors = &sc,
   };
   VkPipelineRasterizationStateCreateInfo rs = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
      .polygonMode = VK_POLYGON_MODE_FILL,
      .cullMode = state == 1 ? VK_CULL_MODE_BACK_BIT
                 : state == 2 ? VK_CULL_MODE_FRONT_BIT
                              : VK_CULL_MODE_NONE,
      .frontFace = state == 2 ? VK_FRONT_FACE_CLOCKWISE
                              : VK_FRONT_FACE_COUNTER_CLOCKWISE,
      .lineWidth = 1.0f,
   };
   VkPipelineMultisampleStateCreateInfo mss = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
      .rasterizationSamples = (VkSampleCountFlagBits)c->samples,
   };
   VkPipelineDepthStencilStateCreateInfo dss = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
      .depthTestEnable = VK_TRUE,
      .depthWriteEnable = state == 1 ? VK_FALSE : VK_TRUE,
      .depthCompareOp = VK_COMPARE_OP_LESS_OR_EQUAL,
   };
   VkPipelineColorBlendAttachmentState cba = {
      .blendEnable = state == 0 ? VK_FALSE : VK_TRUE,
      .srcColorBlendFactor = state == 1 ? VK_BLEND_FACTOR_SRC_ALPHA
                                        : VK_BLEND_FACTOR_SRC_ALPHA,
      .dstColorBlendFactor = state == 1 ? VK_BLEND_FACTOR_ONE
                                        : VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
      .colorBlendOp = VK_BLEND_OP_ADD,
      .srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE,
      .dstAlphaBlendFactor = state == 1 ? VK_BLEND_FACTOR_ONE
                                        : VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
      .alphaBlendOp = VK_BLEND_OP_ADD,
      .colorWriteMask = 0xf,
   };
   VkPipelineColorBlendStateCreateInfo cbs = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
      .attachmentCount = 1,
      .pAttachments = &cba,
   };
   VkDynamicState dyn[2] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
   VkPipelineDynamicStateCreateInfo ds = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
      .dynamicStateCount = 2,
      .pDynamicStates = dyn,
   };
   VkGraphicsPipelineCreateInfo gp = {
      .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
      .stageCount = 2,
      .pStages = stages,
      .pVertexInputState = &vin,
      .pInputAssemblyState = &ia,
      .pViewportState = &vps,
      .pRasterizationState = &rs,
      .pMultisampleState = &mss,
      .pDepthStencilState = &dss,
      .pColorBlendState = &cbs,
      .pDynamicState = &ds,
      .layout = c->gfx_pl,
      .renderPass = c->rp,
      .subpass = 0,
   };
   VkPipeline p = VK_NULL_HANDLE;
   VK_CHECK(c->vkCreateGraphicsPipelines(c->dev, VK_NULL_HANDLE, 1, &gp, NULL,
                                         &p));
   return p;
}

static void
run_iteration(Ctx *c, uint32_t iter, uint32_t *pipeline_count)
{
   VkShaderModule vs = shader(c, train_vert_spv, train_vert_spv_size);
   VkShaderModule fs[NUM_FRAG] = {
      shader(c, train_frag_sample_spv, train_frag_sample_spv_size),
      shader(c, train_frag_math_spv, train_frag_math_spv_size),
      shader(c, train_frag_discard_spv, train_frag_discard_spv_size),
      shader(c, train_frag_loop_spv, train_frag_loop_spv_size),
   };
   VkShaderModule cf = shader(c, train_comp_fill_spv, train_comp_fill_spv_size);
   VkShaderModule cr = shader(c, train_comp_reduce_spv, train_comp_reduce_spv_size);

   VkPipeline gfx[NUM_GFX];
   uint32_t ngfx = 0;
   for (uint32_t f = 0; f < NUM_FRAG; f++) {
      for (int s = 0; s < NUM_STATE; s++) {
         float scale = 0.5f + 0.25f * (float)((iter + f + s) & 3);
         gfx[ngfx++] = make_gfx_pipeline(c, vs, fs[f], s, scale);
      }
   }

   VkComputePipelineCreateInfo cp = {
      .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
      .stage = { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                 .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = cf,
                 .pName = "main" },
      .layout = c->comp_pl,
   };
   VkPipeline fill = VK_NULL_HANDLE;
   VK_CHECK(c->vkCreateComputePipelines(c->dev, VK_NULL_HANDLE, 1, &cp, NULL,
                                        &fill));
   cp.stage.module = cr;
   VkPipeline reduce = VK_NULL_HANDLE;
   VK_CHECK(c->vkCreateComputePipelines(c->dev, VK_NULL_HANDLE, 1, &cp, NULL,
                                        &reduce));
   *pipeline_count += ngfx + 2;

   VK_CHECK(c->vkResetCommandPool(c->dev, c->pool, 0));
   VkCommandBufferBeginInfo bi = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
   };
   VK_CHECK(c->vkBeginCommandBuffer(c->cmd, &bi));

   float tint[4] = { 1.0f, 1.0f, 1.0f, 1.0f };
   c->vkCmdUpdateBuffer(c->cmd, c->ubo, 0, sizeof(tint), tint);
   mem_barrier(c, c->cmd, VK_PIPELINE_STAGE_TRANSFER_BIT,
               VK_ACCESS_TRANSFER_WRITE_BIT,
               VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, VK_ACCESS_UNIFORM_READ_BIT);

   VkClearValue clears[3] = {
      { .color = { { 0.05f, 0.05f, 0.05f, 1.0f } } },
      { .depthStencil = { 1.0f, 0 } },
      { .color = { { 0.0f, 0.0f, 0.0f, 0.0f } } },
   };
   VkRenderPassBeginInfo rbi = {
      .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
      .renderPass = c->rp,
      .framebuffer = c->fb,
      .renderArea = { { 0, 0 }, { COLOR_W, COLOR_H } },
      .clearValueCount = c->samples > 1 ? 3 : 2,
      .pClearValues = clears,
   };
   c->vkCmdBeginRenderPass(c->cmd, &rbi, VK_SUBPASS_CONTENTS_INLINE);
   VkViewport vp = { 0, 0, COLOR_W, COLOR_H, 0, 1 };
   VkRect2D sc = { { 0, 0 }, { COLOR_W, COLOR_H } };
   c->vkCmdSetViewport(c->cmd, 0, 1, &vp);
   c->vkCmdSetScissor(c->cmd, 0, 1, &sc);
   c->vkCmdBindVertexBuffers(c->cmd, 0, 1, &c->vbo, (VkDeviceSize[]){ 0 });
   c->vkCmdBindIndexBuffer(c->cmd, c->ibo, 0, VK_INDEX_TYPE_UINT16);
   for (uint32_t i = 0; i < ngfx; i++) {
      c->vkCmdBindPipeline(c->cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, gfx[i]);
      c->vkCmdBindDescriptorSets(c->cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
                                 c->gfx_pl, 0, 1, &c->gfx_set, 0, NULL);
      c->vkCmdDrawIndexed(c->cmd, 6, 1, 0, 0, 0);
   }
   c->vkCmdEndRenderPass(c->cmd);

   mem_barrier(c, c->cmd, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
               VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
               VK_PIPELINE_STAGE_TRANSFER_BIT, VK_ACCESS_TRANSFER_READ_BIT);
   VkBufferImageCopy copy = {
      .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
      .imageExtent = { COLOR_W, COLOR_H, 1 },
   };
   c->vkCmdCopyImageToBuffer(c->cmd,
                             c->samples > 1 ? c->resolve : c->color_ms,
                             VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, c->color_rb,
                             1, &copy);

   uint32_t seed = 0x9e3779b9u * (iter + 1) + 1u;
   uint32_t seed2 = 0x85ebca6bu * (iter + 3) + 7u;
   struct { uint32_t seed, count; } pc = { seed, COMP_COUNT };
   c->vkCmdBindPipeline(c->cmd, VK_PIPELINE_BIND_POINT_COMPUTE, fill);
   c->vkCmdBindDescriptorSets(c->cmd, VK_PIPELINE_BIND_POINT_COMPUTE, c->comp_pl,
                              0, 1, &c->comp_set, 0, NULL);
   c->vkCmdPushConstants(c->cmd, c->comp_pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, 8,
                         &pc);
   c->vkCmdDispatch(c->cmd, COMP_COUNT / 64, 1, 1);

   mem_barrier(c, c->cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
               VK_ACCESS_SHADER_WRITE_BIT,
               VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
               VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
   pc.seed = seed2;
   c->vkCmdBindPipeline(c->cmd, VK_PIPELINE_BIND_POINT_COMPUTE, reduce);
   c->vkCmdPushConstants(c->cmd, c->comp_pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, 8,
                         &pc);
   c->vkCmdDispatch(c->cmd, COMP_COUNT / 64, 1, 1);

   mem_barrier(c, c->cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
               VK_ACCESS_SHADER_WRITE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
               VK_ACCESS_TRANSFER_READ_BIT);
   VkBufferCopy ssbo_copy = { .size = (COMP_COUNT + 1) * 4 };
   c->vkCmdCopyBuffer(c->cmd, c->ssbo, c->ssbo_rb, 1, &ssbo_copy);
   VkBufferImageCopy si_copy = {
      .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
      .imageExtent = { SIMG_W, SIMG_H, 1 },
   };
   c->vkCmdCopyImageToBuffer(c->cmd, c->simg, VK_IMAGE_LAYOUT_GENERAL,
                             c->simg_rb, 1, &si_copy);
   VK_CHECK(c->vkEndCommandBuffer(c->cmd));
   submit(c, c->cmd);

   for (uint32_t i = 0; i < COMP_COUNT; i++) {
      uint32_t want = (i * 2654435761u) ^ seed;
      if (c->ssbo_rb_ptr[i] != want)
         die("iteration %u: SSBO[%u] = 0x%08x, expected 0x%08x", iter, i,
             c->ssbo_rb_ptr[i], want);
   }
   if (c->ssbo_rb_ptr[COMP_COUNT] == 0)
      die("iteration %u: atomic reduction produced 0", iter);

   for (uint32_t i = 0; i < COMP_COUNT; i++) {
      uint8_t *px = c->simg_rb_ptr + i * 4;
      int dr = (int)px[0] - (int)(i & 255u);
      int dg = (int)px[1] - 128;
      int db = (int)px[2] - 64;
      if (dr < -1 || dr > 1 || dg < -2 || dg > 2 || db < -2 || db > 2 ||
          px[3] != 255)
         die("iteration %u: storage image pixel %u = %u,%u,%u,%u", iter, i,
             px[0], px[1], px[2], px[3]);
   }

   uint32_t nonzero = 0, distinct = 0;
   uint32_t seen[256] = { 0 };
   for (uint32_t i = 0; i < COLOR_W * COLOR_H; i++) {
      uint8_t *px = c->color_rb_ptr + i * 4;
      uint32_t rgb = ((uint32_t)px[0] << 16) | ((uint32_t)px[1] << 8) | px[2];
      if (rgb)
         nonzero++;
      if (!seen[px[0] & 0xff]) {
         seen[px[0] & 0xff] = 1;
         distinct++;
      }
   }
   if (nonzero < 1000)
      die("iteration %u: render produced only %u non-black pixels", iter,
          nonzero);
   if (distinct < 8)
      die("iteration %u: render is suspiciously uniform (%u distinct)", iter,
          distinct);

   for (uint32_t i = 0; i < ngfx; i++)
      c->vkDestroyPipeline(c->dev, gfx[i], NULL);
   c->vkDestroyPipeline(c->dev, fill, NULL);
   c->vkDestroyPipeline(c->dev, reduce, NULL);
   c->vkDestroyShaderModule(c->dev, vs, NULL);
   for (uint32_t i = 0; i < NUM_FRAG; i++)
      c->vkDestroyShaderModule(c->dev, fs[i], NULL);
   c->vkDestroyShaderModule(c->dev, cf, NULL);
   c->vkDestroyShaderModule(c->dev, cr, NULL);
}

int
main(int argc, char **argv)
{
   const char *so_path = "/data/local/tmp/libvulkan_freedreno.so";
   uint32_t iterations = 16;

   for (int i = 1; i < argc; i++) {
      if (!strcmp(argv[i], "--so") && i + 1 < argc)
         so_path = argv[++i];
      else if (!strcmp(argv[i], "--iterations") && i + 1 < argc)
         iterations = (uint32_t)strtoul(argv[++i], NULL, 0);
      else
         die("usage: %s [--so PATH] [--iterations N]", argv[0]);
   }
   if (iterations == 0)
      die("--iterations must be > 0");

   Ctx c;
   memset(&c, 0, sizeof(c));
   init_hal(&c, so_path);
   create_resources(&c);

   uint32_t pipeline_count = 0;
   for (uint32_t i = 0; i < iterations; i++)
      run_iteration(&c, i, &pipeline_count);
   VK_CHECK(c.vkDeviceWaitIdle(c.dev));

   printf("iterations: %u\n", iterations);
   printf("pipelines_created: %u\n", pipeline_count);
   printf("draws: %u\n", iterations * NUM_GFX);
   printf("dispatches: %u\n", iterations * 2);
   printf("verification: ok\n");

   /* Teardown is part of the profile too (driver destroy paths). */
   c.vkDeviceWaitIdle(c.dev);
   c.vkDestroyFence(c.dev, c.fence, NULL);
   c.vkDestroyCommandPool(c.dev, c.pool, NULL);
   c.vkDestroyFramebuffer(c.dev, c.fb, NULL);
   c.vkDestroyRenderPass(c.dev, c.rp, NULL);
   c.vkDestroySampler(c.dev, c.sampler, NULL);
   c.vkDestroyDescriptorPool(c.dev, c.dpool, NULL);
   c.vkDestroyPipelineLayout(c.dev, c.gfx_pl, NULL);
   c.vkDestroyPipelineLayout(c.dev, c.comp_pl, NULL);
   c.vkDestroyDescriptorSetLayout(c.dev, c.gfx_dsl, NULL);
   c.vkDestroyDescriptorSetLayout(c.dev, c.comp_dsl, NULL);

   VkBuffer bufs[] = { c.vbo, c.ibo, c.ubo, c.ssbo, c.staging, c.color_rb,
                       c.ssbo_rb, c.simg_rb };
   VkDeviceMemory bmems[] = { c.vbo_mem, c.ibo_mem, c.ubo_mem, c.ssbo_mem,
                              c.staging_mem, c.color_rb_mem, c.ssbo_rb_mem,
                              c.simg_rb_mem };
   for (uint32_t i = 0; i < ARRAY_SIZE(bufs); i++) {
      c.vkDestroyBuffer(c.dev, bufs[i], NULL);
      c.vkFreeMemory(c.dev, bmems[i], NULL);
   }
   VkImage imgs[] = { c.color_ms, c.depth, c.resolve, c.tex, c.simg };
   VkImageView views[] = { c.color_ms_view, c.depth_view, c.resolve_view,
                           c.tex_view, c.simg_view };
   VkDeviceMemory imems[] = { c.color_ms_mem, c.depth_mem, c.resolve_mem,
                              c.tex_mem, c.simg_mem };
   for (uint32_t i = 0; i < ARRAY_SIZE(imgs); i++) {
      c.vkDestroyImageView(c.dev, views[i], NULL);
      c.vkDestroyImage(c.dev, imgs[i], NULL);
      c.vkFreeMemory(c.dev, imems[i], NULL);
   }

   c.vkDestroyDevice(c.dev, NULL);
   c.vkDestroyInstance(c.instance, NULL);
   ((hwvulkan_device_t *)c.hal_dev)->common.close(c.hal_dev);
   dlclose(c.hal_lib);
   return 0;
}
