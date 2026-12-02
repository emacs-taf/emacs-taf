/* egfx_vk_mini.h --- Minimal Vulkan 1.0 + WSI C ABI subset (zero -dev headers)  -*- c-file-style: "linux" -*-

   Declares the exact Khronos Vulkan 1.0 + VK_KHR_surface / VK_KHR_swapchain /
   VK_KHR_xlib_surface / VK_KHR_wayland_surface binary ABI used by Linux
   `egfx_host_linux.c' (L0) and `egfx_vulkan_linux.c' (L1) via runtime
   dlopen("libvulkan.so.1"), so Linux users never need libvulkan-dev headers
   installed to compile egfx-core.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_VK_MINI_H
#define EGFX_VK_MINI_H

#include <stddef.h>
#include <stdint.h>

typedef uint32_t VkBool32;
typedef uint32_t VkFlags;
typedef uint64_t VkDeviceSize;
typedef int32_t  VkResult;

#define VK_FALSE 0u
#define VK_TRUE  1u
#define VK_NULL_HANDLE 0ULL
#define VK_WHOLE_SIZE (~0ULL)
#define VK_QUEUE_FAMILY_IGNORED (~0u)
#define VK_SUBPASS_EXTERNAL (~0u)
#define VK_MAKE_VERSION(maj, min, pat) (((uint32_t)(maj) << 22) | ((uint32_t)(min) << 12) | (uint32_t)(pat))

/* Dispatchable handles (pointers in Vulkan C ABI). */
typedef struct VkInstance_T       *VkInstance;
typedef struct VkPhysicalDevice_T *VkPhysicalDevice;
typedef struct VkDevice_T         *VkDevice;
typedef struct VkQueue_T          *VkQueue;
typedef struct VkCommandBuffer_T  *VkCommandBuffer;

/* Non-dispatchable handles (always 64-bit in Vulkan C ABI). */
typedef uint64_t VkSurfaceKHR;
typedef uint64_t VkSwapchainKHR;
typedef uint64_t VkImage;
typedef uint64_t VkImageView;
typedef uint64_t VkBuffer;
typedef uint64_t VkDeviceMemory;
typedef uint64_t VkSampler;
typedef uint64_t VkShaderModule;
typedef uint64_t VkDescriptorSetLayout;
typedef uint64_t VkPipelineLayout;
typedef uint64_t VkRenderPass;
typedef uint64_t VkPipeline;
typedef uint64_t VkPipelineCache;
typedef uint64_t VkFramebuffer;
typedef uint64_t VkDescriptorPool;
typedef uint64_t VkDescriptorSet;
typedef uint64_t VkCommandPool;
typedef uint64_t VkSemaphore;
typedef uint64_t VkFence;

typedef void (*PFN_vkVoidFunction)(void);
typedef PFN_vkVoidFunction (*PFN_vkGetInstanceProcAddr)(VkInstance, const char *);
typedef PFN_vkVoidFunction (*PFN_vkGetDeviceProcAddr)(VkDevice, const char *);

/* VkResult values */
enum {
	VK_SUCCESS                     = 0,
	VK_NOT_READY                   = 1,
	VK_TIMEOUT                     = 2,
	VK_SUBOPTIMAL_KHR              = 1000001003,
	VK_ERROR_OUT_OF_DATE_KHR       = -1000001004,
};

/* VkStructureType values */
typedef enum {
	VK_STRUCTURE_TYPE_APPLICATION_INFO                         = 0,
	VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO                     = 1,
	VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO                 = 2,
	VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO                       = 3,
	VK_STRUCTURE_TYPE_SUBMIT_INFO                              = 4,
	VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO                     = 5,
	VK_STRUCTURE_TYPE_FENCE_CREATE_INFO                        = 8,
	VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO                    = 9,
	VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO                       = 12,
	VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO                        = 14,
	VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO                   = 15,
	VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO                = 16,
	VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO        = 18,
	VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO  = 19,
	VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO = 20,
	VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO      = 22,
	VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO = 23,
	VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO   = 24,
	VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO   = 26,
	VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO       = 27,
	VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO            = 28,
	VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO              = 30,
	VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO                      = 31,
	VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO        = 32,
	VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO              = 33,
	VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO             = 34,
	VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET                     = 35,
	VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO                  = 37,
	VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO                  = 38,
	VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO                 = 39,
	VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO             = 40,
	VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO                = 42,
	VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO                   = 43,
	VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER                     = 45,
	VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR                = 1000001000,
	VK_STRUCTURE_TYPE_PRESENT_INFO_KHR                         = 1000001001,
	VK_STRUCTURE_TYPE_XLIB_SURFACE_CREATE_INFO_KHR             = 1000004000,
	VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR          = 1000006000,
} VkStructureType;

typedef enum {
	VK_FORMAT_UNDEFINED     = 0,
	VK_FORMAT_R8_UNORM      = 9,
	VK_FORMAT_R8G8B8A8_UNORM = 37,
	VK_FORMAT_B8G8R8A8_UNORM = 44,
} VkFormat;

typedef enum {
	VK_COLOR_SPACE_SRGB_NONLINEAR_KHR = 0,
} VkColorSpaceKHR;

typedef enum {
	VK_PRESENT_MODE_IMMEDIATE_KHR    = 0,
	VK_PRESENT_MODE_MAILBOX_KHR      = 1,
	VK_PRESENT_MODE_FIFO_KHR         = 2,
	VK_PRESENT_MODE_FIFO_RELAXED_KHR = 3,
} VkPresentModeKHR;

typedef enum {
	VK_PHYSICAL_DEVICE_TYPE_OTHER          = 0,
	VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU = 1,
	VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU   = 2,
	VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU    = 3,
	VK_PHYSICAL_DEVICE_TYPE_CPU            = 4,
} VkPhysicalDeviceType;

typedef enum {
	VK_IMAGE_TYPE_2D = 1,
} VkImageType;

typedef enum {
	VK_IMAGE_VIEW_TYPE_2D = 1,
} VkImageViewType;

typedef enum {
	VK_IMAGE_TILING_OPTIMAL = 0,
	VK_IMAGE_TILING_LINEAR  = 1,
} VkImageTiling;

typedef enum {
	VK_IMAGE_LAYOUT_UNDEFINED                = 0,
	VK_IMAGE_LAYOUT_GENERAL                  = 1,
	VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL = 2,
	VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL = 5,
	VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL     = 6,
	VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL     = 7,
	VK_IMAGE_LAYOUT_PRESENT_SRC_KHR          = 1000001002,
} VkImageLayout;

typedef enum {
	VK_SHARING_MODE_EXCLUSIVE = 0,
} VkSharingMode;

typedef enum {
	VK_COMPONENT_SWIZZLE_IDENTITY = 0,
} VkComponentSwizzle;

typedef enum {
	VK_FILTER_NEAREST = 0,
	VK_FILTER_LINEAR  = 1,
} VkFilter;

typedef enum {
	VK_SAMPLER_MIPMAP_MODE_NEAREST = 0,
	VK_SAMPLER_MIPMAP_MODE_LINEAR  = 1,
} VkSamplerMipmapMode;

typedef enum {
	VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE = 2,
} VkSamplerAddressMode;

typedef enum {
	VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK = 0,
} VkBorderColor;

typedef enum {
	VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER = 1,
	VK_DESCRIPTOR_TYPE_STORAGE_BUFFER         = 7,
} VkDescriptorType;

typedef enum {
	VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP = 4,
} VkPrimitiveTopology;

typedef enum {
	VK_POLYGON_MODE_FILL = 0,
} VkPolygonMode;

typedef enum {
	VK_FRONT_FACE_COUNTER_CLOCKWISE = 0,
	VK_FRONT_FACE_CLOCKWISE         = 1,
} VkFrontFace;

typedef enum {
	VK_BLEND_FACTOR_ZERO                = 0,
	VK_BLEND_FACTOR_ONE                 = 1,
	VK_BLEND_FACTOR_SRC_ALPHA           = 6,
	VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA = 7,
} VkBlendFactor;

typedef enum {
	VK_BLEND_OP_ADD = 0,
} VkBlendOp;

typedef enum {
	VK_LOGIC_OP_COPY = 3,
} VkLogicOp;

typedef enum {
	VK_DYNAMIC_STATE_VIEWPORT = 0,
	VK_DYNAMIC_STATE_SCISSOR  = 1,
} VkDynamicState;

typedef enum {
	VK_ATTACHMENT_LOAD_OP_LOAD      = 0,
	VK_ATTACHMENT_LOAD_OP_CLEAR     = 1,
	VK_ATTACHMENT_LOAD_OP_DONT_CARE = 2,
} VkAttachmentLoadOp;

typedef enum {
	VK_ATTACHMENT_STORE_OP_STORE     = 0,
	VK_ATTACHMENT_STORE_OP_DONT_CARE = 1,
} VkAttachmentStoreOp;

typedef enum {
	VK_PIPELINE_BIND_POINT_GRAPHICS = 0,
} VkPipelineBindPoint;

typedef enum {
	VK_SUBPASS_CONTENTS_INLINE = 0,
} VkSubpassContents;

typedef enum {
	VK_COMMAND_BUFFER_LEVEL_PRIMARY = 0,
} VkCommandBufferLevel;

/* Bitmasks */
enum {
	VK_QUEUE_GRAPHICS_BIT                      = 0x00000001u,
	VK_SAMPLE_COUNT_1_BIT                      = 0x00000001u,
	VK_IMAGE_ASPECT_COLOR_BIT                  = 0x00000001u,
	VK_IMAGE_USAGE_TRANSFER_SRC_BIT            = 0x00000001u,
	VK_IMAGE_USAGE_TRANSFER_DST_BIT            = 0x00000002u,
	VK_IMAGE_USAGE_SAMPLED_BIT                 = 0x00000004u,
	VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT        = 0x00000010u,
	VK_BUFFER_USAGE_TRANSFER_SRC_BIT           = 0x00000001u,
	VK_BUFFER_USAGE_TRANSFER_DST_BIT           = 0x00000002u,
	VK_BUFFER_USAGE_STORAGE_BUFFER_BIT         = 0x00000020u,
	VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT        = 0x00000001u,
	VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT        = 0x00000002u,
	VK_MEMORY_PROPERTY_HOST_COHERENT_BIT       = 0x00000004u,
	VK_MEMORY_PROPERTY_HOST_CACHED_BIT         = 0x00000008u,
	VK_SHADER_STAGE_VERTEX_BIT                 = 0x00000001u,
	VK_SHADER_STAGE_FRAGMENT_BIT               = 0x00000010u,
	VK_CULL_MODE_NONE                          = 0x00000000u,
	VK_COLOR_COMPONENT_RGBA_BITS               = 0x0000000Fu,
	VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT = 0x00000002u,
	VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT = 0x00000001u,
	VK_FENCE_CREATE_SIGNALED_BIT               = 0x00000001u,
	VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT = 0x00000001u,
	VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR          = 0x00000001u,
	VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR  = 0x00000002u,
	VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT          = 0x00000001u,
	VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT      = 0x00000080u,
	VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT = 0x00000400u,
	VK_PIPELINE_STAGE_TRANSFER_BIT             = 0x00001000u,
	VK_PIPELINE_STAGE_HOST_BIT                 = 0x00004000u,
	VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT       = 0x00002000u,
	VK_ACCESS_SHADER_READ_BIT                  = 0x00000020u,
	VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT       = 0x00000100u,
	VK_ACCESS_TRANSFER_READ_BIT                = 0x00000800u,
	VK_ACCESS_TRANSFER_WRITE_BIT               = 0x00001000u,
	VK_ACCESS_HOST_READ_BIT                    = 0x00002000u,
};

/* Core structs (exact Khronos Vulkan 1.0 layout) */
typedef struct { uint32_t width, height; } VkExtent2D;
typedef struct { uint32_t width, height, depth; } VkExtent3D;
typedef struct { int32_t x, y; } VkOffset2D;
typedef struct { int32_t x, y, z; } VkOffset3D;
typedef struct { VkOffset2D offset; VkExtent2D extent; } VkRect2D;
typedef struct { float x, y, width, height, minDepth, maxDepth; } VkViewport;

typedef struct {
	char     extensionName[256];
	uint32_t specVersion;
} VkExtensionProperties;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	const char     *pApplicationName;
	uint32_t        applicationVersion;
	const char     *pEngineName;
	uint32_t        engineVersion;
	uint32_t        apiVersion;
} VkApplicationInfo;

typedef struct {
	VkStructureType          sType;
	const void              *pNext;
	VkFlags                  flags;
	const VkApplicationInfo *pApplicationInfo;
	uint32_t                 enabledLayerCount;
	const char *const       *ppEnabledLayerNames;
	uint32_t                 enabledExtensionCount;
	const char *const       *ppEnabledExtensionNames;
} VkInstanceCreateInfo;

typedef struct {
	uint32_t   queueFlags;
	uint32_t   queueCount;
	uint32_t   timestampValidBits;
	VkExtent3D minImageTransferGranularity;
} VkQueueFamilyProperties;

typedef struct {
	uint32_t             apiVersion;
	uint32_t             driverVersion;
	uint32_t             vendorID;
	uint32_t             deviceID;
	VkPhysicalDeviceType deviceType;
	char                 deviceName[256];
	uint8_t              pipelineCacheUUID[16];
	uint8_t              limits_and_sparse[600]; /* oversize pad: real VkPhysicalDeviceProperties is 824B */
} VkPhysicalDeviceProperties;

typedef struct {
	VkFlags  propertyFlags;
	uint32_t heapIndex;
} VkMemoryType;

typedef struct {
	VkDeviceSize size;
	VkFlags      flags;
} VkMemoryHeap;

typedef struct {
	uint32_t     memoryTypeCount;
	VkMemoryType memoryTypes[32];
	uint32_t     memoryHeapCount;
	VkMemoryHeap memoryHeaps[16];
} VkPhysicalDeviceMemoryProperties;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	uint32_t        queueFamilyIndex;
	uint32_t        queueCount;
	const float    *pQueuePriorities;
} VkDeviceQueueCreateInfo;

typedef struct {
	VkStructureType                sType;
	const void                    *pNext;
	VkFlags                        flags;
	uint32_t                       queueCreateInfoCount;
	const VkDeviceQueueCreateInfo *pQueueCreateInfos;
	uint32_t                       enabledLayerCount;
	const char *const             *ppEnabledLayerNames;
	uint32_t                       enabledExtensionCount;
	const char *const             *ppEnabledExtensionNames;
	const void                    *pEnabledFeatures;
} VkDeviceCreateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	void           *dpy;
	unsigned long   window;
} VkXlibSurfaceCreateInfoKHR;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	void           *display;
	void           *surface;
} VkWaylandSurfaceCreateInfoKHR;

typedef struct {
	uint32_t   minImageCount;
	uint32_t   maxImageCount;
	VkExtent2D currentExtent;
	VkExtent2D minImageExtent;
	VkExtent2D maxImageExtent;
	uint32_t   maxImageArrayLayers;
	VkFlags    supportedTransforms;
	VkFlags    currentTransform;
	VkFlags    supportedCompositeAlpha;
	VkFlags    supportedUsageFlags;
} VkSurfaceCapabilitiesKHR;

typedef struct {
	VkFormat        format;
	VkColorSpaceKHR colorSpace;
} VkSurfaceFormatKHR;

typedef struct {
	VkStructureType  sType;
	const void      *pNext;
	VkFlags          flags;
	VkSurfaceKHR     surface;
	uint32_t         minImageCount;
	VkFormat         imageFormat;
	VkColorSpaceKHR  imageColorSpace;
	VkExtent2D       imageExtent;
	uint32_t         imageArrayLayers;
	VkFlags          imageUsage;
	VkSharingMode    imageSharingMode;
	uint32_t         queueFamilyIndexCount;
	const uint32_t  *pQueueFamilyIndices;
	VkFlags          preTransform;
	VkFlags          compositeAlpha;
	VkPresentModeKHR presentMode;
	VkBool32         clipped;
	VkSwapchainKHR   oldSwapchain;
} VkSwapchainCreateInfoKHR;

typedef struct {
	VkStructureType       sType;
	const void           *pNext;
	uint32_t              waitSemaphoreCount;
	const VkSemaphore    *pWaitSemaphores;
	uint32_t              swapchainCount;
	const VkSwapchainKHR *pSwapchains;
	const uint32_t       *pImageIndices;
	VkResult             *pResults;
} VkPresentInfoKHR;

typedef struct {
	VkDeviceSize size;
	VkDeviceSize alignment;
	uint32_t     memoryTypeBits;
} VkMemoryRequirements;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkDeviceSize    allocationSize;
	uint32_t        memoryTypeIndex;
} VkMemoryAllocateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	VkDeviceSize    size;
	VkFlags         usage;
	VkSharingMode   sharingMode;
	uint32_t        queueFamilyIndexCount;
	const uint32_t *pQueueFamilyIndices;
} VkBufferCreateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	VkImageType     imageType;
	VkFormat        format;
	VkExtent3D      extent;
	uint32_t        mipLevels;
	uint32_t        arrayLayers;
	VkFlags         samples;
	VkImageTiling   tiling;
	VkFlags         usage;
	VkSharingMode   sharingMode;
	uint32_t        queueFamilyIndexCount;
	const uint32_t *pQueueFamilyIndices;
	VkImageLayout   initialLayout;
} VkImageCreateInfo;

typedef struct {
	VkComponentSwizzle r, g, b, a;
} VkComponentMapping;

typedef struct {
	VkFlags  aspectMask;
	uint32_t baseMipLevel;
	uint32_t levelCount;
	uint32_t baseArrayLayer;
	uint32_t layerCount;
} VkImageSubresourceRange;

typedef struct {
	VkFlags  aspectMask;
	uint32_t mipLevel;
	uint32_t baseArrayLayer;
	uint32_t layerCount;
} VkImageSubresourceLayers;

typedef struct {
	VkStructureType         sType;
	const void             *pNext;
	VkFlags                 flags;
	VkImage                 image;
	VkImageViewType         viewType;
	VkFormat                format;
	VkComponentMapping      components;
	VkImageSubresourceRange subresourceRange;
} VkImageViewCreateInfo;

typedef struct {
	VkStructureType      sType;
	const void          *pNext;
	VkFlags              flags;
	VkFilter             magFilter;
	VkFilter             minFilter;
	VkSamplerMipmapMode  mipmapMode;
	VkSamplerAddressMode addressModeU;
	VkSamplerAddressMode addressModeV;
	VkSamplerAddressMode addressModeW;
	float                mipLodBias;
	VkBool32             anisotropyEnable;
	float                maxAnisotropy;
	VkBool32             compareEnable;
	uint32_t             compareOp;
	float                minLod;
	float                maxLod;
	VkBorderColor        borderColor;
	VkBool32             unnormalizedCoordinates;
} VkSamplerCreateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	size_t          codeSize;
	const uint32_t *pCode;
} VkShaderModuleCreateInfo;

typedef struct {
	uint32_t         binding;
	VkDescriptorType descriptorType;
	uint32_t         descriptorCount;
	VkFlags          stageFlags;
	const VkSampler *pImmutableSamplers;
} VkDescriptorSetLayoutBinding;

typedef struct {
	VkStructureType                     sType;
	const void                         *pNext;
	VkFlags                             flags;
	uint32_t                            bindingCount;
	const VkDescriptorSetLayoutBinding *pBindings;
} VkDescriptorSetLayoutCreateInfo;

typedef struct {
	VkFlags  stageFlags;
	uint32_t offset;
	uint32_t size;
} VkPushConstantRange;

typedef struct {
	VkStructureType              sType;
	const void                  *pNext;
	VkFlags                      flags;
	uint32_t                     setLayoutCount;
	const VkDescriptorSetLayout *pSetLayouts;
	uint32_t                     pushConstantRangeCount;
	const VkPushConstantRange   *pPushConstantRanges;
} VkPipelineLayoutCreateInfo;

typedef struct {
	VkFlags             flags;
	VkFormat            format;
	VkFlags             samples;
	VkAttachmentLoadOp  loadOp;
	VkAttachmentStoreOp storeOp;
	VkAttachmentLoadOp  stencilLoadOp;
	VkAttachmentStoreOp stencilStoreOp;
	VkImageLayout       initialLayout;
	VkImageLayout       finalLayout;
} VkAttachmentDescription;

typedef struct {
	uint32_t      attachment;
	VkImageLayout layout;
} VkAttachmentReference;

typedef struct {
	VkFlags                      flags;
	VkPipelineBindPoint          pipelineBindPoint;
	uint32_t                     inputAttachmentCount;
	const VkAttachmentReference *pInputAttachments;
	uint32_t                     colorAttachmentCount;
	const VkAttachmentReference *pColorAttachments;
	const VkAttachmentReference *pResolveAttachments;
	const VkAttachmentReference *pDepthStencilAttachment;
	uint32_t                     preserveAttachmentCount;
	const uint32_t              *pPreserveAttachments;
} VkSubpassDescription;

typedef struct {
	uint32_t srcSubpass;
	uint32_t dstSubpass;
	VkFlags  srcStageMask;
	VkFlags  dstStageMask;
	VkFlags  srcAccessMask;
	VkFlags  dstAccessMask;
	VkFlags  dependencyFlags;
} VkSubpassDependency;

typedef struct {
	VkStructureType                sType;
	const void                    *pNext;
	VkFlags                        flags;
	uint32_t                       attachmentCount;
	const VkAttachmentDescription *pAttachments;
	uint32_t                       subpassCount;
	const VkSubpassDescription    *pSubpasses;
	uint32_t                       dependencyCount;
	const VkSubpassDependency     *pDependencies;
} VkRenderPassCreateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	VkFlags         stage;
	VkShaderModule  module;
	const char     *pName;
	const void     *pSpecializationInfo;
} VkPipelineShaderStageCreateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	uint32_t        vertexBindingDescriptionCount;
	const void     *pVertexBindingDescriptions;
	uint32_t        vertexAttributeDescriptionCount;
	const void     *pVertexAttributeDescriptions;
} VkPipelineVertexInputStateCreateInfo;

typedef struct {
	VkStructureType     sType;
	const void         *pNext;
	VkFlags             flags;
	VkPrimitiveTopology topology;
	VkBool32            primitiveRestartEnable;
} VkPipelineInputAssemblyStateCreateInfo;

typedef struct {
	VkStructureType   sType;
	const void       *pNext;
	VkFlags           flags;
	uint32_t          viewportCount;
	const VkViewport *pViewports;
	uint32_t          scissorCount;
	const VkRect2D   *pScissors;
} VkPipelineViewportStateCreateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	VkBool32        depthClampEnable;
	VkBool32        rasterizerDiscardEnable;
	VkPolygonMode   polygonMode;
	VkFlags         cullMode;
	VkFrontFace     frontFace;
	VkBool32        depthBiasEnable;
	float           depthBiasConstantFactor;
	float           depthBiasClamp;
	float           depthBiasSlopeFactor;
	float           lineWidth;
} VkPipelineRasterizationStateCreateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	VkFlags         rasterizationSamples;
	VkBool32        sampleShadingEnable;
	float           minSampleShading;
	const uint32_t *pSampleMask;
	VkBool32        alphaToCoverageEnable;
	VkBool32        alphaToOneEnable;
} VkPipelineMultisampleStateCreateInfo;

typedef struct {
	VkBool32      blendEnable;
	VkBlendFactor srcColorBlendFactor;
	VkBlendFactor dstColorBlendFactor;
	VkBlendOp     colorBlendOp;
	VkBlendFactor srcAlphaBlendFactor;
	VkBlendFactor dstAlphaBlendFactor;
	VkBlendOp     alphaBlendOp;
	VkFlags       colorWriteMask;
} VkPipelineColorBlendAttachmentState;

typedef struct {
	VkStructureType                            sType;
	const void                                *pNext;
	VkFlags                                    flags;
	VkBool32                                   logicOpEnable;
	VkLogicOp                                  logicOp;
	uint32_t                                   attachmentCount;
	const VkPipelineColorBlendAttachmentState *pAttachments;
	float                                      blendConstants[4];
} VkPipelineColorBlendStateCreateInfo;

typedef struct {
	VkStructureType       sType;
	const void           *pNext;
	VkFlags               flags;
	uint32_t              dynamicStateCount;
	const VkDynamicState *pDynamicStates;
} VkPipelineDynamicStateCreateInfo;

typedef struct {
	VkStructureType                               sType;
	const void                                   *pNext;
	VkFlags                                       flags;
	uint32_t                                      stageCount;
	const VkPipelineShaderStageCreateInfo        *pStages;
	const VkPipelineVertexInputStateCreateInfo   *pVertexInputState;
	const VkPipelineInputAssemblyStateCreateInfo *pInputAssemblyState;
	const void                                   *pTessellationState;
	const VkPipelineViewportStateCreateInfo      *pViewportState;
	const VkPipelineRasterizationStateCreateInfo *pRasterizationState;
	const VkPipelineMultisampleStateCreateInfo   *pMultisampleState;
	const void                                   *pDepthStencilState;
	const VkPipelineColorBlendStateCreateInfo    *pColorBlendState;
	const VkPipelineDynamicStateCreateInfo       *pDynamicState;
	VkPipelineLayout                              layout;
	VkRenderPass                                  renderPass;
	uint32_t                                      subpass;
	VkPipeline                                    basePipelineHandle;
	int32_t                                       basePipelineIndex;
} VkGraphicsPipelineCreateInfo;

typedef struct {
	VkStructureType    sType;
	const void        *pNext;
	VkFlags            flags;
	VkRenderPass       renderPass;
	uint32_t           attachmentCount;
	const VkImageView *pAttachments;
	uint32_t           width;
	uint32_t           height;
	uint32_t           layers;
} VkFramebufferCreateInfo;

typedef struct {
	VkDescriptorType type;
	uint32_t         descriptorCount;
} VkDescriptorPoolSize;

typedef struct {
	VkStructureType             sType;
	const void                 *pNext;
	VkFlags                     flags;
	uint32_t                    maxSets;
	uint32_t                    poolSizeCount;
	const VkDescriptorPoolSize *pPoolSizes;
} VkDescriptorPoolCreateInfo;

typedef struct {
	VkStructureType              sType;
	const void                  *pNext;
	VkDescriptorPool             descriptorPool;
	uint32_t                     descriptorSetCount;
	const VkDescriptorSetLayout *pSetLayouts;
} VkDescriptorSetAllocateInfo;

typedef struct {
	VkSampler     sampler;
	VkImageView   imageView;
	VkImageLayout imageLayout;
} VkDescriptorImageInfo;

typedef struct {
	VkBuffer     buffer;
	VkDeviceSize offset;
	VkDeviceSize range;
} VkDescriptorBufferInfo;

typedef struct {
	VkStructureType               sType;
	const void                   *pNext;
	VkDescriptorSet               dstSet;
	uint32_t                      dstBinding;
	uint32_t                      dstArrayElement;
	uint32_t                      descriptorCount;
	VkDescriptorType              descriptorType;
	const VkDescriptorImageInfo  *pImageInfo;
	const VkDescriptorBufferInfo *pBufferInfo;
	const void                   *pTexelBufferView;
} VkWriteDescriptorSet;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	uint32_t        queueFamilyIndex;
} VkCommandPoolCreateInfo;

typedef struct {
	VkStructureType      sType;
	const void          *pNext;
	VkCommandPool        commandPool;
	VkCommandBufferLevel level;
	uint32_t             commandBufferCount;
} VkCommandBufferAllocateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
	const void     *pInheritanceInfo;
} VkCommandBufferBeginInfo;

typedef union {
	float    float32[4];
	int32_t  int32[4];
	uint32_t uint32[4];
} VkClearColorValue;

typedef union {
	VkClearColorValue color;
	struct { float depth; uint32_t stencil; } depthStencil;
} VkClearValue;

typedef struct {
	VkStructureType     sType;
	const void         *pNext;
	VkRenderPass        renderPass;
	VkFramebuffer       framebuffer;
	VkRect2D            renderArea;
	uint32_t            clearValueCount;
	const VkClearValue *pClearValues;
} VkRenderPassBeginInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
} VkSemaphoreCreateInfo;

typedef struct {
	VkStructureType sType;
	const void     *pNext;
	VkFlags         flags;
} VkFenceCreateInfo;

typedef struct {
	VkStructureType        sType;
	const void            *pNext;
	uint32_t               waitSemaphoreCount;
	const VkSemaphore     *pWaitSemaphores;
	const VkFlags         *pWaitDstStageMask;
	uint32_t               commandBufferCount;
	const VkCommandBuffer *pCommandBuffers;
	uint32_t               signalSemaphoreCount;
	const VkSemaphore     *pSignalSemaphores;
} VkSubmitInfo;

typedef struct {
	VkStructureType         sType;
	const void             *pNext;
	VkFlags                 srcAccessMask;
	VkFlags                 dstAccessMask;
	VkImageLayout           oldLayout;
	VkImageLayout           newLayout;
	uint32_t                srcQueueFamilyIndex;
	uint32_t                dstQueueFamilyIndex;
	VkImage                 image;
	VkImageSubresourceRange subresourceRange;
} VkImageMemoryBarrier;

typedef struct {
	VkDeviceSize             bufferOffset;
	uint32_t                 bufferRowLength;
	uint32_t                 bufferImageHeight;
	VkImageSubresourceLayers imageSubresource;
	VkOffset3D               imageOffset;
	VkExtent3D               imageExtent;
} VkBufferImageCopy;

/* Function pointer typedefs */
typedef VkResult (*PFN_vkEnumerateInstanceExtensionProperties)(const char *, uint32_t *, VkExtensionProperties *);
typedef VkResult (*PFN_vkCreateInstance)(const VkInstanceCreateInfo *, const void *, VkInstance *);
typedef void     (*PFN_vkDestroyInstance)(VkInstance, const void *);
typedef VkResult (*PFN_vkEnumeratePhysicalDevices)(VkInstance, uint32_t *, VkPhysicalDevice *);
typedef void     (*PFN_vkGetPhysicalDeviceProperties)(VkPhysicalDevice, VkPhysicalDeviceProperties *);
typedef void     (*PFN_vkGetPhysicalDeviceMemoryProperties)(VkPhysicalDevice, VkPhysicalDeviceMemoryProperties *);
typedef void     (*PFN_vkGetPhysicalDeviceQueueFamilyProperties)(VkPhysicalDevice, uint32_t *, VkQueueFamilyProperties *);
typedef VkResult (*PFN_vkEnumerateDeviceExtensionProperties)(VkPhysicalDevice, const char *, uint32_t *, VkExtensionProperties *);
typedef VkResult (*PFN_vkCreateDevice)(VkPhysicalDevice, const VkDeviceCreateInfo *, const void *, VkDevice *);
typedef void     (*PFN_vkDestroyDevice)(VkDevice, const void *);
typedef void     (*PFN_vkGetDeviceQueue)(VkDevice, uint32_t, uint32_t, VkQueue *);
typedef VkResult (*PFN_vkQueueSubmit)(VkQueue, uint32_t, const VkSubmitInfo *, VkFence);
typedef VkResult (*PFN_vkQueueWaitIdle)(VkQueue);
typedef VkResult (*PFN_vkDeviceWaitIdle)(VkDevice);

typedef VkResult (*PFN_vkCreateXlibSurfaceKHR)(VkInstance, const VkXlibSurfaceCreateInfoKHR *, const void *, VkSurfaceKHR *);
typedef VkResult (*PFN_vkCreateWaylandSurfaceKHR)(VkInstance, const VkWaylandSurfaceCreateInfoKHR *, const void *, VkSurfaceKHR *);
typedef void     (*PFN_vkDestroySurfaceKHR)(VkInstance, VkSurfaceKHR, const void *);
typedef VkResult (*PFN_vkGetPhysicalDeviceSurfaceSupportKHR)(VkPhysicalDevice, uint32_t, VkSurfaceKHR, VkBool32 *);
typedef VkResult (*PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR)(VkPhysicalDevice, VkSurfaceKHR, VkSurfaceCapabilitiesKHR *);
typedef VkResult (*PFN_vkGetPhysicalDeviceSurfaceFormatsKHR)(VkPhysicalDevice, VkSurfaceKHR, uint32_t *, VkSurfaceFormatKHR *);
typedef VkResult (*PFN_vkGetPhysicalDeviceSurfacePresentModesKHR)(VkPhysicalDevice, VkSurfaceKHR, uint32_t *, VkPresentModeKHR *);

typedef VkResult (*PFN_vkCreateSwapchainKHR)(VkDevice, const VkSwapchainCreateInfoKHR *, const void *, VkSwapchainKHR *);
typedef void     (*PFN_vkDestroySwapchainKHR)(VkDevice, VkSwapchainKHR, const void *);
typedef VkResult (*PFN_vkGetSwapchainImagesKHR)(VkDevice, VkSwapchainKHR, uint32_t *, VkImage *);
typedef VkResult (*PFN_vkAcquireNextImageKHR)(VkDevice, VkSwapchainKHR, uint64_t, VkSemaphore, VkFence, uint32_t *);
typedef VkResult (*PFN_vkQueuePresentKHR)(VkQueue, const VkPresentInfoKHR *);

typedef VkResult (*PFN_vkCreateBuffer)(VkDevice, const VkBufferCreateInfo *, const void *, VkBuffer *);
typedef void     (*PFN_vkDestroyBuffer)(VkDevice, VkBuffer, const void *);
typedef void     (*PFN_vkGetBufferMemoryRequirements)(VkDevice, VkBuffer, VkMemoryRequirements *);
typedef VkResult (*PFN_vkBindBufferMemory)(VkDevice, VkBuffer, VkDeviceMemory, VkDeviceSize);
typedef VkResult (*PFN_vkCreateImage)(VkDevice, const VkImageCreateInfo *, const void *, VkImage *);
typedef void     (*PFN_vkDestroyImage)(VkDevice, VkImage, const void *);
typedef void     (*PFN_vkGetImageMemoryRequirements)(VkDevice, VkImage, VkMemoryRequirements *);
typedef VkResult (*PFN_vkBindImageMemory)(VkDevice, VkImage, VkDeviceMemory, VkDeviceSize);
typedef VkResult (*PFN_vkAllocateMemory)(VkDevice, const VkMemoryAllocateInfo *, const void *, VkDeviceMemory *);
typedef void     (*PFN_vkFreeMemory)(VkDevice, VkDeviceMemory, const void *);
typedef VkResult (*PFN_vkMapMemory)(VkDevice, VkDeviceMemory, VkDeviceSize, VkDeviceSize, VkFlags, void **);
typedef void     (*PFN_vkUnmapMemory)(VkDevice, VkDeviceMemory);

typedef VkResult (*PFN_vkCreateImageView)(VkDevice, const VkImageViewCreateInfo *, const void *, VkImageView *);
typedef void     (*PFN_vkDestroyImageView)(VkDevice, VkImageView, const void *);
typedef VkResult (*PFN_vkCreateSampler)(VkDevice, const VkSamplerCreateInfo *, const void *, VkSampler *);
typedef void     (*PFN_vkDestroySampler)(VkDevice, VkSampler, const void *);
typedef VkResult (*PFN_vkCreateShaderModule)(VkDevice, const VkShaderModuleCreateInfo *, const void *, VkShaderModule *);
typedef void     (*PFN_vkDestroyShaderModule)(VkDevice, VkShaderModule, const void *);
typedef VkResult (*PFN_vkCreateDescriptorSetLayout)(VkDevice, const VkDescriptorSetLayoutCreateInfo *, const void *, VkDescriptorSetLayout *);
typedef void     (*PFN_vkDestroyDescriptorSetLayout)(VkDevice, VkDescriptorSetLayout, const void *);
typedef VkResult (*PFN_vkCreatePipelineLayout)(VkDevice, const VkPipelineLayoutCreateInfo *, const void *, VkPipelineLayout *);
typedef void     (*PFN_vkDestroyPipelineLayout)(VkDevice, VkPipelineLayout, const void *);
typedef VkResult (*PFN_vkCreateRenderPass)(VkDevice, const VkRenderPassCreateInfo *, const void *, VkRenderPass *);
typedef void     (*PFN_vkDestroyRenderPass)(VkDevice, VkRenderPass, const void *);
typedef VkResult (*PFN_vkCreateGraphicsPipelines)(VkDevice, VkPipelineCache, uint32_t, const VkGraphicsPipelineCreateInfo *, const void *, VkPipeline *);
typedef void     (*PFN_vkDestroyPipeline)(VkDevice, VkPipeline, const void *);
typedef VkResult (*PFN_vkCreateFramebuffer)(VkDevice, const VkFramebufferCreateInfo *, const void *, VkFramebuffer *);
typedef void     (*PFN_vkDestroyFramebuffer)(VkDevice, VkFramebuffer, const void *);
typedef VkResult (*PFN_vkCreateDescriptorPool)(VkDevice, const VkDescriptorPoolCreateInfo *, const void *, VkDescriptorPool *);
typedef void     (*PFN_vkDestroyDescriptorPool)(VkDevice, VkDescriptorPool, const void *);
typedef VkResult (*PFN_vkAllocateDescriptorSets)(VkDevice, const VkDescriptorSetAllocateInfo *, VkDescriptorSet *);
typedef VkResult (*PFN_vkFreeDescriptorSets)(VkDevice, VkDescriptorPool, uint32_t, const VkDescriptorSet *);
typedef void     (*PFN_vkUpdateDescriptorSets)(VkDevice, uint32_t, const VkWriteDescriptorSet *, uint32_t, const void *);
typedef VkResult (*PFN_vkCreateCommandPool)(VkDevice, const VkCommandPoolCreateInfo *, const void *, VkCommandPool *);
typedef void     (*PFN_vkDestroyCommandPool)(VkDevice, VkCommandPool, const void *);
typedef VkResult (*PFN_vkAllocateCommandBuffers)(VkDevice, const VkCommandBufferAllocateInfo *, VkCommandBuffer *);
typedef void     (*PFN_vkFreeCommandBuffers)(VkDevice, VkCommandPool, uint32_t, const VkCommandBuffer *);
typedef VkResult (*PFN_vkBeginCommandBuffer)(VkCommandBuffer, const VkCommandBufferBeginInfo *);
typedef VkResult (*PFN_vkEndCommandBuffer)(VkCommandBuffer);
typedef VkResult (*PFN_vkResetCommandBuffer)(VkCommandBuffer, VkFlags);
typedef VkResult (*PFN_vkCreateSemaphore)(VkDevice, const VkSemaphoreCreateInfo *, const void *, VkSemaphore *);
typedef void     (*PFN_vkDestroySemaphore)(VkDevice, VkSemaphore, const void *);
typedef VkResult (*PFN_vkCreateFence)(VkDevice, const VkFenceCreateInfo *, const void *, VkFence *);
typedef void     (*PFN_vkDestroyFence)(VkDevice, VkFence, const void *);
typedef VkResult (*PFN_vkWaitForFences)(VkDevice, uint32_t, const VkFence *, VkBool32, uint64_t);
typedef VkResult (*PFN_vkResetFences)(VkDevice, uint32_t, const VkFence *);

typedef void (*PFN_vkCmdBeginRenderPass)(VkCommandBuffer, const VkRenderPassBeginInfo *, VkSubpassContents);
typedef void (*PFN_vkCmdEndRenderPass)(VkCommandBuffer);
typedef void (*PFN_vkCmdBindPipeline)(VkCommandBuffer, VkPipelineBindPoint, VkPipeline);
typedef void (*PFN_vkCmdSetViewport)(VkCommandBuffer, uint32_t, uint32_t, const VkViewport *);
typedef void (*PFN_vkCmdSetScissor)(VkCommandBuffer, uint32_t, uint32_t, const VkRect2D *);
typedef void (*PFN_vkCmdBindDescriptorSets)(VkCommandBuffer, VkPipelineBindPoint, VkPipelineLayout, uint32_t, uint32_t, const VkDescriptorSet *, uint32_t, const uint32_t *);
typedef void (*PFN_vkCmdPushConstants)(VkCommandBuffer, VkPipelineLayout, VkFlags, uint32_t, uint32_t, const void *);
typedef void (*PFN_vkCmdDraw)(VkCommandBuffer, uint32_t, uint32_t, uint32_t, uint32_t);
typedef void (*PFN_vkCmdPipelineBarrier)(VkCommandBuffer, VkFlags, VkFlags, VkFlags, uint32_t, const void *, uint32_t, const void *, uint32_t, const VkImageMemoryBarrier *);
typedef void (*PFN_vkCmdCopyBufferToImage)(VkCommandBuffer, VkBuffer, VkImage, VkImageLayout, uint32_t, const VkBufferImageCopy *);
typedef void (*PFN_vkCmdCopyImageToBuffer)(VkCommandBuffer, VkImage, VkImageLayout, VkBuffer, uint32_t, const VkBufferImageCopy *);

#endif /* EGFX_VK_MINI_H */
