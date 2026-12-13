/* Minimal Android Vulkan HAL smoke test.
 *
 * Loads libvulkan_freedreno.so directly (no Android Vulkan loader), calls the
 * hwvulkan HAL entry point, creates a VkInstance and enumerates the physical
 * device. Used to validate that Turnip can open /dev/kgsl-3d0 inside the
 * profile chroot before running the training workload.
 *
 * SPDX-License-Identifier: MIT
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <hardware/hwvulkan.h>
#include <vulkan/vulkan.h>

#define LOAD(var, name) \
   do { \
      var = (void *)gipa(NULL, name); \
      if (!var) { fprintf(stderr, "missing %s\n", name); return 1; } \
   } while (0)

int
main(int argc, char **argv)
{
   const char *path = argc > 1 ? argv[1] : "/data/local/tmp/libvulkan_freedreno.so";
   void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
   if (!lib) {
      fprintf(stderr, "dlopen(%s): %s\n", path, dlerror());
      return 1;
   }

   hwvulkan_module_t *mod = (hwvulkan_module_t *)dlsym(lib, "HMI");
   if (!mod) {
      fprintf(stderr, "dlsym(HMI): %s\n", dlerror());
      return 1;
   }

   struct hw_device_t *hwdev = NULL;
   int rc = mod->common.methods->open(&mod->common, HWVULKAN_DEVICE_0, &hwdev);
   if (rc != 0 || !hwdev) {
      fprintf(stderr, "HMI open failed: %d\n", rc);
      return 1;
   }
   hwvulkan_device_t *vdev = (hwvulkan_device_t *)hwdev;
   PFN_vkGetInstanceProcAddr gipa = vdev->GetInstanceProcAddr;

   PFN_vkCreateInstance create_instance;
   LOAD(create_instance, "vkCreateInstance");

   VkApplicationInfo app = {
      .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
      .pApplicationName = "turnip-smoke",
      .applicationVersion = 1,
      .pEngineName = "none",
      .engineVersion = 1,
      .apiVersion = VK_API_VERSION_1_1,
   };
   VkInstanceCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &app,
   };
   VkInstance instance = VK_NULL_HANDLE;
   VkResult r = create_instance(&ici, NULL, &instance);
   if (r != VK_SUCCESS) {
      fprintf(stderr, "vkCreateInstance: %d\n", r);
      return 1;
   }

   PFN_vkEnumeratePhysicalDevices enumerate_physical_devices;
   PFN_vkGetPhysicalDeviceProperties get_physical_device_properties;
   PFN_vkCreateDevice create_device;
   PFN_vkGetDeviceProcAddr get_device_proc_addr;
   PFN_vkDestroyDevice destroy_device;
   PFN_vkDestroyInstance destroy_instance;
#define LOAD_INST(var, name) \
   do { \
      var = (void *)gipa(instance, name); \
      if (!var) { fprintf(stderr, "missing %s\n", name); return 1; } \
   } while (0)
   LOAD_INST(enumerate_physical_devices, "vkEnumeratePhysicalDevices");
   LOAD_INST(get_physical_device_properties, "vkGetPhysicalDeviceProperties");
   LOAD_INST(create_device, "vkCreateDevice");
   LOAD_INST(get_device_proc_addr, "vkGetDeviceProcAddr");
   LOAD_INST(destroy_device, "vkDestroyDevice");
   LOAD_INST(destroy_instance, "vkDestroyInstance");

   uint32_t count = 0;
   r = enumerate_physical_devices(instance, &count, NULL);
   if (r != VK_SUCCESS || count == 0) {
      fprintf(stderr, "vkEnumeratePhysicalDevices: %d, count=%u\n", r, count);
      return 1;
   }
   VkPhysicalDevice *devs = calloc(count, sizeof(*devs));
   r = enumerate_physical_devices(instance, &count, devs);
   if (r != VK_SUCCESS) {
      fprintf(stderr, "vkEnumeratePhysicalDevices(2): %d\n", r);
      return 1;
   }
   printf("physical devices: %u\n", count);
   for (uint32_t i = 0; i < count; i++) {
      VkPhysicalDeviceProperties p;
      get_physical_device_properties(devs[i], &p);
      printf("  [%u] %s | api=%u.%u.%u | type=%d\n",
             i, p.deviceName,
             VK_API_VERSION_MAJOR(p.apiVersion),
             VK_API_VERSION_MINOR(p.apiVersion),
             VK_API_VERSION_PATCH(p.apiVersion), p.deviceType);
      printf("      vendor=0x%04x device=0x%04x driverVersion=0x%08x\n",
             p.vendorID, p.deviceID, p.driverVersion);
   }

   float prio = 1.0f;
   VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = 0,
      .queueCount = 1,
      .pQueuePriorities = &prio,
   };
   VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
   };
   VkDevice device = VK_NULL_HANDLE;
   r = create_device(devs[0], &dci, NULL, &device);
   if (r != VK_SUCCESS) {
      fprintf(stderr, "vkCreateDevice: %d\n", r);
   } else {
      printf("VkDevice created\n");
      PFN_vkDeviceWaitIdle wait_idle = (PFN_vkDeviceWaitIdle)get_device_proc_addr(device, "vkDeviceWaitIdle");
      if (wait_idle) wait_idle(device);
      destroy_device(device, NULL);
      printf("VkDevice destroyed\n");
   }

   destroy_instance(instance, NULL);
   vdev->common.close(hwdev);
   dlclose(lib);
   free(devs);
   return 0;
}
