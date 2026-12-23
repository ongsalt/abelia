#ifndef ABELIA_CVOLK_H
#define ABELIA_CVOLK_H

#if defined(__linux__) && !defined(__ANDROID__)
#ifndef VK_USE_PLATFORM_WAYLAND_KHR
#define VK_USE_PLATFORM_WAYLAND_KHR
#endif
#endif

#include "volk.h"

// Wrap volk's pre-instance extern globals so Swift 6 strict concurrency never
// touches mutable C globals directly. Post-instance calls go through
// VolkInstanceTable and VolkDeviceTable.
static inline PFN_vkGetInstanceProcAddr abelia_volk_get_instance_proc_addr(void) {
    return vkGetInstanceProcAddr;
}

static inline VkResult abelia_volk_create_instance(
    const VkInstanceCreateInfo* pCreateInfo,
    const VkAllocationCallbacks* pAllocator,
    VkInstance* pInstance
) {
    return vkCreateInstance(pCreateInfo, pAllocator, pInstance);
}

static inline VkResult abelia_volk_enumerate_instance_layer_properties(
    uint32_t* pPropertyCount,
    VkLayerProperties* pProperties
) {
    return vkEnumerateInstanceLayerProperties(pPropertyCount, pProperties);
}

static inline VkResult abelia_volk_enumerate_instance_extension_properties(
    const char* pLayerName,
    uint32_t* pPropertyCount,
    VkExtensionProperties* pProperties
) {
    return vkEnumerateInstanceExtensionProperties(pLayerName, pPropertyCount, pProperties);
}

#endif
