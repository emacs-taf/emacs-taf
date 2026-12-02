/* egfx_vulkan_linux.c --- Native Linux Vulkan 1.0+ backend for L1 providers  -*- c-file-style: "linux" -*-

   Implements Vulkan 1.0+ (precompiled SPIR-V from egfx_vk_spv.h) pipelines for
   the built-in `pixels' and `egfx-2d' providers strictly inside
   native/providers/ (includes only egfx_abi.h, egfx_vk_mini.h, and
   egfx_providers_internal.h; zero -dev headers, zero OpenGL / EGL):
   - Process-wide shared pipelines (BGRA8_UNORM + RGBA8_UNORM onscreen swapchain
     render passes and RGBA8_UNORM offscreen grab render pass), samplers, and
     queue mutex for safe multi-surface concurrency
   - Double-buffered persistently-mapped host-coherent SSBOs for shapes, groups,
     and instanced text labels
   - 2048x2048 shelf-packed RGBA8 text atlas + 128 image slots with staged
     optimal-tiling uploads
   - Automatic swapchain recreation on resize / OUT_OF_DATE / SUBOPTIMAL
   - Synchronous offscreen RGBA8 readback via vkCmdCopyImageToBuffer (zero flip)

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"
#include "egfx_vk_mini.h"
#include "egfx_vk_spv.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define EGFX_VK_INFLIGHT    2
#define EGFX_VK_MAX_SC_IMGS 8
#define EGFX_VK_ATLAS_SIZE  2048
#define EGFX_VK_IMG_SLOTS   128
#define EGFX_VK_INIT_LABELS 2048

/* -------------------------------------------------------------------------
   Shared per-device Vulkan dispatch table, render passes & pipeline cache
   ------------------------------------------------------------------------- */

typedef struct {
	VkInstance instance;
	VkPhysicalDevice phys_dev;
	VkDevice dev;
	VkQueue queue;
	uint32_t qfam;
	pthread_mutex_t queue_mu;
	VkPhysicalDeviceMemoryProperties mem_props;

	/* Instance procs */
	PFN_vkGetPhysicalDeviceMemoryProperties vkGetPhysicalDeviceMemoryProperties;
	PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR vkGetPhysicalDeviceSurfaceCapabilitiesKHR;
	PFN_vkGetPhysicalDeviceSurfaceFormatsKHR vkGetPhysicalDeviceSurfaceFormatsKHR;
	PFN_vkGetPhysicalDeviceSurfacePresentModesKHR vkGetPhysicalDeviceSurfacePresentModesKHR;

	/* Device procs */
	PFN_vkQueueSubmit vkQueueSubmit;
	PFN_vkQueueWaitIdle vkQueueWaitIdle;
	PFN_vkDeviceWaitIdle vkDeviceWaitIdle;
	PFN_vkCreateSwapchainKHR vkCreateSwapchainKHR;
	PFN_vkDestroySwapchainKHR vkDestroySwapchainKHR;
	PFN_vkGetSwapchainImagesKHR vkGetSwapchainImagesKHR;
	PFN_vkAcquireNextImageKHR vkAcquireNextImageKHR;
	PFN_vkQueuePresentKHR vkQueuePresentKHR;
	PFN_vkCreateBuffer vkCreateBuffer;
	PFN_vkDestroyBuffer vkDestroyBuffer;
	PFN_vkGetBufferMemoryRequirements vkGetBufferMemoryRequirements;
	PFN_vkBindBufferMemory vkBindBufferMemory;
	PFN_vkCreateImage vkCreateImage;
	PFN_vkDestroyImage vkDestroyImage;
	PFN_vkGetImageMemoryRequirements vkGetImageMemoryRequirements;
	PFN_vkBindImageMemory vkBindImageMemory;
	PFN_vkAllocateMemory vkAllocateMemory;
	PFN_vkFreeMemory vkFreeMemory;
	PFN_vkMapMemory vkMapMemory;
	PFN_vkUnmapMemory vkUnmapMemory;
	PFN_vkCreateImageView vkCreateImageView;
	PFN_vkDestroyImageView vkDestroyImageView;
	PFN_vkCreateSampler vkCreateSampler;
	PFN_vkDestroySampler vkDestroySampler;
	PFN_vkCreateShaderModule vkCreateShaderModule;
	PFN_vkDestroyShaderModule vkDestroyShaderModule;
	PFN_vkCreateDescriptorSetLayout vkCreateDescriptorSetLayout;
	PFN_vkDestroyDescriptorSetLayout vkDestroyDescriptorSetLayout;
	PFN_vkCreatePipelineLayout vkCreatePipelineLayout;
	PFN_vkDestroyPipelineLayout vkDestroyPipelineLayout;
	PFN_vkCreateRenderPass vkCreateRenderPass;
	PFN_vkDestroyRenderPass vkDestroyRenderPass;
	PFN_vkCreateGraphicsPipelines vkCreateGraphicsPipelines;
	PFN_vkDestroyPipeline vkDestroyPipeline;
	PFN_vkCreateFramebuffer vkCreateFramebuffer;
	PFN_vkDestroyFramebuffer vkDestroyFramebuffer;
	PFN_vkCreateDescriptorPool vkCreateDescriptorPool;
	PFN_vkDestroyDescriptorPool vkDestroyDescriptorPool;
	PFN_vkAllocateDescriptorSets vkAllocateDescriptorSets;
	PFN_vkFreeDescriptorSets vkFreeDescriptorSets;
	PFN_vkUpdateDescriptorSets vkUpdateDescriptorSets;
	PFN_vkCreateCommandPool vkCreateCommandPool;
	PFN_vkDestroyCommandPool vkDestroyCommandPool;
	PFN_vkAllocateCommandBuffers vkAllocateCommandBuffers;
	PFN_vkFreeCommandBuffers vkFreeCommandBuffers;
	PFN_vkBeginCommandBuffer vkBeginCommandBuffer;
	PFN_vkEndCommandBuffer vkEndCommandBuffer;
	PFN_vkResetCommandBuffer vkResetCommandBuffer;
	PFN_vkCreateSemaphore vkCreateSemaphore;
	PFN_vkDestroySemaphore vkDestroySemaphore;
	PFN_vkCreateFence vkCreateFence;
	PFN_vkDestroyFence vkDestroyFence;
	PFN_vkWaitForFences vkWaitForFences;
	PFN_vkResetFences vkResetFences;
	PFN_vkCmdBeginRenderPass vkCmdBeginRenderPass;
	PFN_vkCmdEndRenderPass vkCmdEndRenderPass;
	PFN_vkCmdBindPipeline vkCmdBindPipeline;
	PFN_vkCmdSetViewport vkCmdSetViewport;
	PFN_vkCmdSetScissor vkCmdSetScissor;
	PFN_vkCmdBindDescriptorSets vkCmdBindDescriptorSets;
	PFN_vkCmdPushConstants vkCmdPushConstants;
	PFN_vkCmdDraw vkCmdDraw;
	PFN_vkCmdPipelineBarrier vkCmdPipelineBarrier;
	PFN_vkCmdCopyBufferToImage vkCmdCopyBufferToImage;
	PFN_vkCmdCopyImageToBuffer vkCmdCopyImageToBuffer;

	/* Shared immutable GPU objects */
	VkSampler linear_samp;
	VkSampler nearest_samp;
	VkDescriptorSetLayout dsl_px, dsl_d2, dsl_img, dsl_lbl;
	VkPipelineLayout pl_px, pl_d2, pl_img, pl_lbl;
	/* 0 = BGRA8 onscreen, 1 = RGBA8 onscreen, 2 = RGBA8 offscreen grab */
	VkRenderPass rp[3];
	VkPipeline pipe_px[3];
	VkPipeline pipe_d2[3];
	VkPipeline pipe_img[3];
	VkPipeline pipe_lbl[3];
	bool ready;
} egfx_vk_shared_t;

static pthread_mutex_t g_vk_sh_mu = PTHREAD_MUTEX_INITIALIZER;
static egfx_vk_shared_t g_vk_sh;

static int
vk_rp_index_for_format (VkFormat fmt)
{
	return (fmt == VK_FORMAT_R8G8B8A8_UNORM) ? 1 : 0;
}

static uint32_t
vk_find_mem_type (const egfx_vk_shared_t *sh, uint32_t type_bits, VkFlags req)
{
	for (uint32_t i = 0; i < sh->mem_props.memoryTypeCount; i++) {
		if ((type_bits & (1u << i))
		    && (sh->mem_props.memoryTypes[i].propertyFlags & req) == req)
			return i;
	}
	return ~0u;
}

static VkShaderModule
vk_make_shader (egfx_vk_shared_t *sh, const uint32_t *code, size_t bytes)
{
	VkShaderModuleCreateInfo ci;
	memset(&ci, 0, sizeof ci);
	ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
	ci.codeSize = bytes;
	ci.pCode = code;
	VkShaderModule mod = VK_NULL_HANDLE;
	if (sh->vkCreateShaderModule(sh->dev, &ci, NULL, &mod) != VK_SUCCESS)
		return VK_NULL_HANDLE;
	return mod;
}

static VkRenderPass
vk_make_render_pass (egfx_vk_shared_t *sh, VkFormat fmt, VkImageLayout final_layout)
{
	VkAttachmentDescription att;
	memset(&att, 0, sizeof att);
	att.format = fmt;
	att.samples = VK_SAMPLE_COUNT_1_BIT;
	att.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
	att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
	att.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
	att.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
	att.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
	att.finalLayout = final_layout;

	VkAttachmentReference cref = { 0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
	VkSubpassDescription sub;
	memset(&sub, 0, sizeof sub);
	sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
	sub.colorAttachmentCount = 1;
	sub.pColorAttachments = &cref;

	VkSubpassDependency dep;
	memset(&dep, 0, sizeof dep);
	dep.srcSubpass = VK_SUBPASS_EXTERNAL;
	dep.dstSubpass = 0;
	dep.srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
	dep.dstStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
	dep.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;

	VkRenderPassCreateInfo rpci;
	memset(&rpci, 0, sizeof rpci);
	rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
	rpci.attachmentCount = 1;
	rpci.pAttachments = &att;
	rpci.subpassCount = 1;
	rpci.pSubpasses = &sub;
	rpci.dependencyCount = 1;
	rpci.pDependencies = &dep;

	VkRenderPass rp = VK_NULL_HANDLE;
	if (sh->vkCreateRenderPass(sh->dev, &rpci, NULL, &rp) != VK_SUCCESS)
		return VK_NULL_HANDLE;
	return rp;
}

static VkPipeline
vk_make_pipe (egfx_vk_shared_t *sh, VkShaderModule vs, VkShaderModule fs,
              VkPipelineLayout layout, VkRenderPass rp)
{
	VkPipelineShaderStageCreateInfo stages[2];
	memset(stages, 0, sizeof stages);
	stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
	stages[0].module = vs;
	stages[0].pName = "main";
	stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
	stages[1].module = fs;
	stages[1].pName = "main";

	VkPipelineVertexInputStateCreateInfo vi;
	memset(&vi, 0, sizeof vi);
	vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;

	VkPipelineInputAssemblyStateCreateInfo ia;
	memset(&ia, 0, sizeof ia);
	ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
	ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP;

	VkPipelineViewportStateCreateInfo vp;
	memset(&vp, 0, sizeof vp);
	vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
	vp.viewportCount = 1;
	vp.scissorCount = 1;

	VkPipelineRasterizationStateCreateInfo rs;
	memset(&rs, 0, sizeof rs);
	rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
	rs.polygonMode = VK_POLYGON_MODE_FILL;
	rs.cullMode = VK_CULL_MODE_NONE;
	rs.frontFace = VK_FRONT_FACE_CLOCKWISE;
	rs.lineWidth = 1.0f;

	VkPipelineMultisampleStateCreateInfo ms;
	memset(&ms, 0, sizeof ms);
	ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
	ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;

	VkPipelineColorBlendAttachmentState ba;
	memset(&ba, 0, sizeof ba);
	ba.blendEnable = VK_TRUE;
	ba.srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
	ba.dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
	ba.colorBlendOp = VK_BLEND_OP_ADD;
	ba.srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
	ba.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
	ba.alphaBlendOp = VK_BLEND_OP_ADD;
	ba.colorWriteMask = VK_COLOR_COMPONENT_RGBA_BITS;

	VkPipelineColorBlendStateCreateInfo cb;
	memset(&cb, 0, sizeof cb);
	cb.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
	cb.logicOp = VK_LOGIC_OP_COPY;
	cb.attachmentCount = 1;
	cb.pAttachments = &ba;

	static const VkDynamicState dstates[2] = {
		VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR
	};
	VkPipelineDynamicStateCreateInfo ds;
	memset(&ds, 0, sizeof ds);
	ds.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
	ds.dynamicStateCount = 2;
	ds.pDynamicStates = dstates;

	VkGraphicsPipelineCreateInfo pci;
	memset(&pci, 0, sizeof pci);
	pci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
	pci.stageCount = 2;
	pci.pStages = stages;
	pci.pVertexInputState = &vi;
	pci.pInputAssemblyState = &ia;
	pci.pViewportState = &vp;
	pci.pRasterizationState = &rs;
	pci.pMultisampleState = &ms;
	pci.pColorBlendState = &cb;
	pci.pDynamicState = &ds;
	pci.layout = layout;
	pci.renderPass = rp;
	pci.basePipelineIndex = -1;

	VkPipeline pipe = VK_NULL_HANDLE;
	if (sh->vkCreateGraphicsPipelines(sh->dev, VK_NULL_HANDLE, 1, &pci, NULL, &pipe) != VK_SUCCESS)
		return VK_NULL_HANDLE;
	return pipe;
}

static egfx_vk_shared_t *
vk_get_shared (const egfx_gpu_desc_t *gpu)
{
	if (!gpu || gpu->api != EGFX_GPU_VULKAN
	    || !gpu->vk_instance || !gpu->vk_physical_device || !gpu->vk_device
	    || !gpu->vk_queue || !gpu->vk_get_instance_proc_addr || !gpu->vk_get_device_proc_addr)
		return NULL;

	pthread_mutex_lock(&g_vk_sh_mu);
	if (g_vk_sh.ready && g_vk_sh.dev == (VkDevice) gpu->vk_device) {
		pthread_mutex_unlock(&g_vk_sh_mu);
		return &g_vk_sh;
	}

	egfx_vk_shared_t sh;
	memset(&sh, 0, sizeof sh);
	sh.instance = (VkInstance) gpu->vk_instance;
	sh.phys_dev = (VkPhysicalDevice) gpu->vk_physical_device;
	sh.dev = (VkDevice) gpu->vk_device;
	sh.queue = (VkQueue) gpu->vk_queue;
	sh.qfam = gpu->vk_queue_family;
	pthread_mutex_init(&sh.queue_mu, NULL);

	PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr) gpu->vk_get_instance_proc_addr;
	PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr) gpu->vk_get_device_proc_addr;

#define IPROC(fn) do { \
	sh.fn = (PFN_##fn) gipa(sh.instance, #fn); \
	if (!sh.fn) goto fail; \
} while (0)
#define DPROC(fn) do { \
	sh.fn = (PFN_##fn) gdpa(sh.dev, #fn); \
	if (!sh.fn) sh.fn = (PFN_##fn) gipa(sh.instance, #fn); \
	if (!sh.fn) goto fail; \
} while (0)
	IPROC(vkGetPhysicalDeviceMemoryProperties);
	IPROC(vkGetPhysicalDeviceSurfaceCapabilitiesKHR);
	IPROC(vkGetPhysicalDeviceSurfaceFormatsKHR);
	IPROC(vkGetPhysicalDeviceSurfacePresentModesKHR);

	DPROC(vkQueueSubmit);
	DPROC(vkQueueWaitIdle);
	DPROC(vkDeviceWaitIdle);
	DPROC(vkCreateSwapchainKHR);
	DPROC(vkDestroySwapchainKHR);
	DPROC(vkGetSwapchainImagesKHR);
	DPROC(vkAcquireNextImageKHR);
	DPROC(vkQueuePresentKHR);
	DPROC(vkCreateBuffer);
	DPROC(vkDestroyBuffer);
	DPROC(vkGetBufferMemoryRequirements);
	DPROC(vkBindBufferMemory);
	DPROC(vkCreateImage);
	DPROC(vkDestroyImage);
	DPROC(vkGetImageMemoryRequirements);
	DPROC(vkBindImageMemory);
	DPROC(vkAllocateMemory);
	DPROC(vkFreeMemory);
	DPROC(vkMapMemory);
	DPROC(vkUnmapMemory);
	DPROC(vkCreateImageView);
	DPROC(vkDestroyImageView);
	DPROC(vkCreateSampler);
	DPROC(vkDestroySampler);
	DPROC(vkCreateShaderModule);
	DPROC(vkDestroyShaderModule);
	DPROC(vkCreateDescriptorSetLayout);
	DPROC(vkDestroyDescriptorSetLayout);
	DPROC(vkCreatePipelineLayout);
	DPROC(vkDestroyPipelineLayout);
	DPROC(vkCreateRenderPass);
	DPROC(vkDestroyRenderPass);
	DPROC(vkCreateGraphicsPipelines);
	DPROC(vkDestroyPipeline);
	DPROC(vkCreateFramebuffer);
	DPROC(vkDestroyFramebuffer);
	DPROC(vkCreateDescriptorPool);
	DPROC(vkDestroyDescriptorPool);
	DPROC(vkAllocateDescriptorSets);
	DPROC(vkFreeDescriptorSets);
	DPROC(vkUpdateDescriptorSets);
	DPROC(vkCreateCommandPool);
	DPROC(vkDestroyCommandPool);
	DPROC(vkAllocateCommandBuffers);
	DPROC(vkFreeCommandBuffers);
	DPROC(vkBeginCommandBuffer);
	DPROC(vkEndCommandBuffer);
	DPROC(vkResetCommandBuffer);
	DPROC(vkCreateSemaphore);
	DPROC(vkDestroySemaphore);
	DPROC(vkCreateFence);
	DPROC(vkDestroyFence);
	DPROC(vkWaitForFences);
	DPROC(vkResetFences);
	DPROC(vkCmdBeginRenderPass);
	DPROC(vkCmdEndRenderPass);
	DPROC(vkCmdBindPipeline);
	DPROC(vkCmdSetViewport);
	DPROC(vkCmdSetScissor);
	DPROC(vkCmdBindDescriptorSets);
	DPROC(vkCmdPushConstants);
	DPROC(vkCmdDraw);
	DPROC(vkCmdPipelineBarrier);
	DPROC(vkCmdCopyBufferToImage);
	DPROC(vkCmdCopyImageToBuffer);
#undef DPROC
#undef IPROC

	sh.vkGetPhysicalDeviceMemoryProperties(sh.phys_dev, &sh.mem_props);

	/* Linear and nearest clamp samplers */
	VkSamplerCreateInfo sci;
	memset(&sci, 0, sizeof sci);
	sci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
	sci.magFilter = VK_FILTER_LINEAR;
	sci.minFilter = VK_FILTER_LINEAR;
	sci.mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR;
	sci.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
	sci.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
	sci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
	if (sh.vkCreateSampler(sh.dev, &sci, NULL, &sh.linear_samp) != VK_SUCCESS)
		goto fail;
	sci.magFilter = VK_FILTER_NEAREST;
	sci.minFilter = VK_FILTER_NEAREST;
	sci.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
	if (sh.vkCreateSampler(sh.dev, &sci, NULL, &sh.nearest_samp) != VK_SUCCESS)
		goto fail;

	/* Descriptor set layouts */
	{
		VkDescriptorSetLayoutBinding b = {
			0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL
		};
		VkDescriptorSetLayoutCreateInfo ci = {
			VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, NULL, 0, 1, &b
		};
		if (sh.vkCreateDescriptorSetLayout(sh.dev, &ci, NULL, &sh.dsl_px) != VK_SUCCESS)
			goto fail;
		if (sh.vkCreateDescriptorSetLayout(sh.dev, &ci, NULL, &sh.dsl_img) != VK_SUCCESS)
			goto fail;
	}
	{
		VkDescriptorSetLayoutBinding b[3] = {
			{ 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1,
			  VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, NULL },
			{ 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_VERTEX_BIT, NULL },
			{ 2, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL },
		};
		VkDescriptorSetLayoutCreateInfo ci = {
			VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, NULL, 0, 3, b
		};
		if (sh.vkCreateDescriptorSetLayout(sh.dev, &ci, NULL, &sh.dsl_d2) != VK_SUCCESS)
			goto fail;
	}
	{
		VkDescriptorSetLayoutBinding b[2] = {
			{ 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_VERTEX_BIT, NULL },
			{ 1, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL },
		};
		VkDescriptorSetLayoutCreateInfo ci = {
			VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, NULL, 0, 2, b
		};
		if (sh.vkCreateDescriptorSetLayout(sh.dev, &ci, NULL, &sh.dsl_lbl) != VK_SUCCESS)
			goto fail;
	}

	/* Pipeline layouts */
	{
		VkPipelineLayoutCreateInfo ci;
		memset(&ci, 0, sizeof ci);
		ci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
		ci.setLayoutCount = 1;
		ci.pSetLayouts = &sh.dsl_px;
		if (sh.vkCreatePipelineLayout(sh.dev, &ci, NULL, &sh.pl_px) != VK_SUCCESS)
			goto fail;

		VkPushConstantRange pcr_d2 = {
			VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0, 16
		};
		ci.pSetLayouts = &sh.dsl_d2;
		ci.pushConstantRangeCount = 1;
		ci.pPushConstantRanges = &pcr_d2;
		if (sh.vkCreatePipelineLayout(sh.dev, &ci, NULL, &sh.pl_d2) != VK_SUCCESS)
			goto fail;

		VkPushConstantRange pcr_img = {
			VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0, 64
		};
		ci.pSetLayouts = &sh.dsl_img;
		ci.pPushConstantRanges = &pcr_img;
		if (sh.vkCreatePipelineLayout(sh.dev, &ci, NULL, &sh.pl_img) != VK_SUCCESS)
			goto fail;

		VkPushConstantRange pcr_lbl = { VK_SHADER_STAGE_VERTEX_BIT, 0, 16 };
		ci.pSetLayouts = &sh.dsl_lbl;
		ci.pPushConstantRanges = &pcr_lbl;
		if (sh.vkCreatePipelineLayout(sh.dev, &ci, NULL, &sh.pl_lbl) != VK_SUCCESS)
			goto fail;
	}

	/* Render passes: 0=BGRA8 present, 1=RGBA8 present, 2=RGBA8 grab */
	sh.rp[0] = vk_make_render_pass(&sh, VK_FORMAT_B8G8R8A8_UNORM, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
	sh.rp[1] = vk_make_render_pass(&sh, VK_FORMAT_R8G8B8A8_UNORM, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
	sh.rp[2] = vk_make_render_pass(&sh, VK_FORMAT_R8G8B8A8_UNORM, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
	if (!sh.rp[0] || !sh.rp[1] || !sh.rp[2])
		goto fail;

	/* Shader modules (temporary, destroyed once pipelines compile) */
	VkShaderModule m_px_v  = vk_make_shader(&sh, k_spv_px_vert,  sizeof k_spv_px_vert);
	VkShaderModule m_px_f  = vk_make_shader(&sh, k_spv_px_frag,  sizeof k_spv_px_frag);
	VkShaderModule m_d2_v  = vk_make_shader(&sh, k_spv_d2_vert,  sizeof k_spv_d2_vert);
	VkShaderModule m_d2_f  = vk_make_shader(&sh, k_spv_d2_frag,  sizeof k_spv_d2_frag);
	VkShaderModule m_img_v = vk_make_shader(&sh, k_spv_img_vert, sizeof k_spv_img_vert);
	VkShaderModule m_img_f = vk_make_shader(&sh, k_spv_img_frag, sizeof k_spv_img_frag);
	VkShaderModule m_lbl_v = vk_make_shader(&sh, k_spv_lbl_vert, sizeof k_spv_lbl_vert);
	VkShaderModule m_lbl_f = vk_make_shader(&sh, k_spv_lbl_frag, sizeof k_spv_lbl_frag);

	bool pipes_ok = m_px_v && m_px_f && m_d2_v && m_d2_f
		&& m_img_v && m_img_f && m_lbl_v && m_lbl_f;
	for (int i = 0; i < 3 && pipes_ok; i++) {
		sh.pipe_px[i]  = vk_make_pipe(&sh, m_px_v,  m_px_f,  sh.pl_px,  sh.rp[i]);
		sh.pipe_d2[i]  = vk_make_pipe(&sh, m_d2_v,  m_d2_f,  sh.pl_d2,  sh.rp[i]);
		sh.pipe_img[i] = vk_make_pipe(&sh, m_img_v, m_img_f, sh.pl_img, sh.rp[i]);
		sh.pipe_lbl[i] = vk_make_pipe(&sh, m_lbl_v, m_lbl_f, sh.pl_lbl, sh.rp[i]);
		if (!sh.pipe_px[i] || !sh.pipe_d2[i] || !sh.pipe_img[i] || !sh.pipe_lbl[i])
			pipes_ok = false;
	}
	if (m_px_v)  sh.vkDestroyShaderModule(sh.dev, m_px_v, NULL);
	if (m_px_f)  sh.vkDestroyShaderModule(sh.dev, m_px_f, NULL);
	if (m_d2_v)  sh.vkDestroyShaderModule(sh.dev, m_d2_v, NULL);
	if (m_d2_f)  sh.vkDestroyShaderModule(sh.dev, m_d2_f, NULL);
	if (m_img_v) sh.vkDestroyShaderModule(sh.dev, m_img_v, NULL);
	if (m_img_f) sh.vkDestroyShaderModule(sh.dev, m_img_f, NULL);
	if (m_lbl_v) sh.vkDestroyShaderModule(sh.dev, m_lbl_v, NULL);
	if (m_lbl_f) sh.vkDestroyShaderModule(sh.dev, m_lbl_f, NULL);
	if (!pipes_ok)
		goto fail;

	sh.ready = true;
	g_vk_sh = sh;
	pthread_mutex_unlock(&g_vk_sh_mu);
	return &g_vk_sh;

fail:
	pthread_mutex_destroy(&sh.queue_mu);
	pthread_mutex_unlock(&g_vk_sh_mu);
	return NULL;
}

/* -------------------------------------------------------------------------
   Reusable Vulkan buffer, texture, swapchain & offscreen readback helpers
   ------------------------------------------------------------------------- */

typedef struct {
	VkBuffer buf;
	VkDeviceMemory mem;
	void *mapped;
	size_t cap;
} vk_buf_t;

static void
vk_buf_destroy (egfx_vk_shared_t *sh, vk_buf_t *b)
{
	if (b->mapped && b->mem) {
		sh->vkUnmapMemory(sh->dev, b->mem);
		b->mapped = NULL;
	}
	if (b->buf) { sh->vkDestroyBuffer(sh->dev, b->buf, NULL); b->buf = VK_NULL_HANDLE; }
	if (b->mem) { sh->vkFreeMemory(sh->dev, b->mem, NULL);    b->mem = VK_NULL_HANDLE; }
	b->cap = 0;
}

static bool
vk_buf_ensure (egfx_vk_shared_t *sh, vk_buf_t *b, size_t need, VkFlags usage)
{
	if (need == 0) need = 256;
	if (b->buf && b->mapped && b->cap >= need)
		return true;
	size_t cap = b->cap ? b->cap * 2u : 4096u;
	while (cap < need) cap *= 2u;
	vk_buf_destroy(sh, b);

	VkBufferCreateInfo bci;
	memset(&bci, 0, sizeof bci);
	bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
	bci.size = cap;
	bci.usage = usage;
	bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
	if (sh->vkCreateBuffer(sh->dev, &bci, NULL, &b->buf) != VK_SUCCESS)
		return false;

	VkMemoryRequirements mr;
	sh->vkGetBufferMemoryRequirements(sh->dev, b->buf, &mr);
	uint32_t mt = vk_find_mem_type(
		sh, mr.memoryTypeBits,
		VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
	if (mt == ~0u) {
		vk_buf_destroy(sh, b);
		return false;
	}
	VkMemoryAllocateInfo mai = {
		VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, mr.size, mt
	};
	if (sh->vkAllocateMemory(sh->dev, &mai, NULL, &b->mem) != VK_SUCCESS
	    || sh->vkBindBufferMemory(sh->dev, b->buf, b->mem, 0) != VK_SUCCESS
	    || sh->vkMapMemory(sh->dev, b->mem, 0, cap, 0, &b->mapped) != VK_SUCCESS) {
		vk_buf_destroy(sh, b);
		return false;
	}
	b->cap = cap;
	return true;
}

typedef struct {
	VkImage img;
	VkDeviceMemory mem;
	VkImageView view;
	VkImageLayout layout;
	VkFormat format;
	int w, h;
} vk_tex_t;

static void
vk_tex_destroy (egfx_vk_shared_t *sh, vk_tex_t *t)
{
	if (t->view) { sh->vkDestroyImageView(sh->dev, t->view, NULL); t->view = VK_NULL_HANDLE; }
	if (t->img)  { sh->vkDestroyImage(sh->dev, t->img, NULL);      t->img = VK_NULL_HANDLE; }
	if (t->mem)  { sh->vkFreeMemory(sh->dev, t->mem, NULL);        t->mem = VK_NULL_HANDLE; }
	t->w = t->h = 0;
	t->layout = VK_IMAGE_LAYOUT_UNDEFINED;
}

static bool
vk_tex_create (egfx_vk_shared_t *sh, vk_tex_t *t, VkFormat fmt, int w, int h, VkFlags usage)
{
	vk_tex_destroy(sh, t);
	VkImageCreateInfo ici;
	memset(&ici, 0, sizeof ici);
	ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
	ici.imageType = VK_IMAGE_TYPE_2D;
	ici.format = fmt;
	ici.extent.width = (uint32_t) w;
	ici.extent.height = (uint32_t) h;
	ici.extent.depth = 1;
	ici.mipLevels = 1;
	ici.arrayLayers = 1;
	ici.samples = VK_SAMPLE_COUNT_1_BIT;
	ici.tiling = VK_IMAGE_TILING_OPTIMAL;
	ici.usage = usage;
	ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
	ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
	if (sh->vkCreateImage(sh->dev, &ici, NULL, &t->img) != VK_SUCCESS)
		return false;

	VkMemoryRequirements mr;
	sh->vkGetImageMemoryRequirements(sh->dev, t->img, &mr);
	uint32_t mt = vk_find_mem_type(sh, mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
	if (mt == ~0u)
		mt = vk_find_mem_type(sh, mr.memoryTypeBits, 0);
	if (mt == ~0u) {
		vk_tex_destroy(sh, t);
		return false;
	}
	VkMemoryAllocateInfo mai = {
		VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, mr.size, mt
	};
	if (sh->vkAllocateMemory(sh->dev, &mai, NULL, &t->mem) != VK_SUCCESS
	    || sh->vkBindImageMemory(sh->dev, t->img, t->mem, 0) != VK_SUCCESS) {
		vk_tex_destroy(sh, t);
		return false;
	}

	VkImageViewCreateInfo ivci;
	memset(&ivci, 0, sizeof ivci);
	ivci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
	ivci.image = t->img;
	ivci.viewType = VK_IMAGE_VIEW_TYPE_2D;
	ivci.format = fmt;
	ivci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	ivci.subresourceRange.levelCount = 1;
	ivci.subresourceRange.layerCount = 1;
	if (sh->vkCreateImageView(sh->dev, &ivci, NULL, &t->view) != VK_SUCCESS) {
		vk_tex_destroy(sh, t);
		return false;
	}
	t->format = fmt;
	t->layout = VK_IMAGE_LAYOUT_UNDEFINED;
	t->w = w;
	t->h = h;
	return true;
}

typedef struct {
	VkCommandPool pool;
	VkCommandBuffer cmd;
	VkFence fence;
	vk_buf_t staging;
} vk_uploader_t;

static bool
vk_uploader_init (egfx_vk_shared_t *sh, vk_uploader_t *up)
{
	memset(up, 0, sizeof *up);
	VkCommandPoolCreateInfo cpci = {
		VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL,
		VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, sh->qfam
	};
	if (sh->vkCreateCommandPool(sh->dev, &cpci, NULL, &up->pool) != VK_SUCCESS)
		return false;
	VkCommandBufferAllocateInfo cbai = {
		VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL,
		up->pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1
	};
	if (sh->vkAllocateCommandBuffers(sh->dev, &cbai, &up->cmd) != VK_SUCCESS)
		return false;
	VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, 0 };
	if (sh->vkCreateFence(sh->dev, &fci, NULL, &up->fence) != VK_SUCCESS)
		return false;
	return true;
}

static void
vk_uploader_destroy (egfx_vk_shared_t *sh, vk_uploader_t *up)
{
	vk_buf_destroy(sh, &up->staging);
	if (up->fence) { sh->vkDestroyFence(sh->dev, up->fence, NULL); up->fence = VK_NULL_HANDLE; }
	if (up->pool)  { sh->vkDestroyCommandPool(sh->dev, up->pool, NULL); up->pool = VK_NULL_HANDLE; }
	up->cmd = NULL;
}

static bool
vk_upload_tex_region (egfx_vk_shared_t *sh, vk_uploader_t *up, vk_tex_t *t,
                      int x, int y, int w, int h, size_t bpp, const uint8_t *src)
{
	size_t bytes = (size_t) w * (size_t) h * bpp;
	if (!vk_buf_ensure(sh, &up->staging, bytes, VK_BUFFER_USAGE_TRANSFER_SRC_BIT))
		return false;
	memcpy(up->staging.mapped, src, bytes);

	sh->vkResetCommandBuffer(up->cmd, 0);
	VkCommandBufferBeginInfo cbi = {
		VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL,
		VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
	};
	sh->vkBeginCommandBuffer(up->cmd, &cbi);

	VkImageMemoryBarrier b1;
	memset(&b1, 0, sizeof b1);
	b1.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
	b1.srcAccessMask = (t->layout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)
		? VK_ACCESS_SHADER_READ_BIT : 0;
	b1.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
	b1.oldLayout = t->layout;
	b1.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
	b1.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
	b1.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
	b1.image = t->img;
	b1.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	b1.subresourceRange.levelCount = 1;
	b1.subresourceRange.layerCount = 1;
	sh->vkCmdPipelineBarrier(
		up->cmd,
		(t->layout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)
			? VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT : VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
		VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b1);

	VkBufferImageCopy bic;
	memset(&bic, 0, sizeof bic);
	bic.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	bic.imageSubresource.layerCount = 1;
	bic.imageOffset.x = x;
	bic.imageOffset.y = y;
	bic.imageExtent.width = (uint32_t) w;
	bic.imageExtent.height = (uint32_t) h;
	bic.imageExtent.depth = 1;
	sh->vkCmdCopyBufferToImage(
		up->cmd, up->staging.buf, t->img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bic);

	VkImageMemoryBarrier b2 = b1;
	b2.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
	b2.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
	b2.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
	b2.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
	sh->vkCmdPipelineBarrier(
		up->cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
		0, 0, NULL, 0, NULL, 1, &b2);

	sh->vkEndCommandBuffer(up->cmd);

	VkSubmitInfo si;
	memset(&si, 0, sizeof si);
	si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
	si.commandBufferCount = 1;
	si.pCommandBuffers = &up->cmd;
	sh->vkResetFences(sh->dev, 1, &up->fence);
	pthread_mutex_lock(&sh->queue_mu);
	VkResult r = sh->vkQueueSubmit(sh->queue, 1, &si, up->fence);
	pthread_mutex_unlock(&sh->queue_mu);
	if (r != VK_SUCCESS)
		return false;
	sh->vkWaitForFences(sh->dev, 1, &up->fence, VK_TRUE, ~0ULL);
	t->layout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
	return true;
}

typedef struct {
	VkSurfaceKHR surface;
	VkSwapchainKHR swapchain;
	VkFormat format;
	int rp_idx;
	uint32_t w, h;
	uint32_t img_count;
	VkImage imgs[EGFX_VK_MAX_SC_IMGS];
	VkImageView views[EGFX_VK_MAX_SC_IMGS];
	VkFramebuffer fbs[EGFX_VK_MAX_SC_IMGS];
	bool needs_recreate;
} vk_sc_t;

static void
vk_sc_destroy_views (egfx_vk_shared_t *sh, vk_sc_t *sc)
{
	for (uint32_t i = 0; i < sc->img_count; i++) {
		if (sc->fbs[i])   { sh->vkDestroyFramebuffer(sh->dev, sc->fbs[i], NULL); sc->fbs[i] = VK_NULL_HANDLE; }
		if (sc->views[i]) { sh->vkDestroyImageView(sh->dev, sc->views[i], NULL); sc->views[i] = VK_NULL_HANDLE; }
	}
	sc->img_count = 0;
}

static void
vk_sc_destroy (egfx_vk_shared_t *sh, vk_sc_t *sc)
{
	vk_sc_destroy_views(sh, sc);
	if (sc->swapchain) {
		sh->vkDestroySwapchainKHR(sh->dev, sc->swapchain, NULL);
		sc->swapchain = VK_NULL_HANDLE;
	}
	sc->w = sc->h = 0;
}

static bool
vk_sc_ensure (egfx_vk_shared_t *sh, vk_sc_t *sc, int phys_w, int phys_h)
{
	if (sc->swapchain && !sc->needs_recreate
	    && (int) sc->w == phys_w && (int) sc->h == phys_h)
		return true;

	VkSurfaceCapabilitiesKHR caps;
	if (sh->vkGetPhysicalDeviceSurfaceCapabilitiesKHR(sh->phys_dev, sc->surface, &caps) != VK_SUCCESS)
		return false;

	uint32_t rw = (uint32_t) phys_w, rh = (uint32_t) phys_h;
	if (caps.currentExtent.width != 0xFFFFFFFFu && caps.currentExtent.width > 0
	    && caps.currentExtent.height > 0) {
		rw = caps.currentExtent.width;
		rh = caps.currentExtent.height;
	} else {
		if (rw < caps.minImageExtent.width)  rw = caps.minImageExtent.width;
		if (rw > caps.maxImageExtent.width)  rw = caps.maxImageExtent.width;
		if (rh < caps.minImageExtent.height) rh = caps.minImageExtent.height;
		if (rh > caps.maxImageExtent.height) rh = caps.maxImageExtent.height;
	}
	if (rw == 0 || rh == 0)
		return false;

	uint32_t nfmt = 0;
	sh->vkGetPhysicalDeviceSurfaceFormatsKHR(sh->phys_dev, sc->surface, &nfmt, NULL);
	VkFormat chosen_fmt = VK_FORMAT_B8G8R8A8_UNORM;
	VkColorSpaceKHR chosen_cs = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR;
	if (nfmt > 0) {
		VkSurfaceFormatKHR *fmts = calloc(nfmt, sizeof *fmts);
		if (fmts && sh->vkGetPhysicalDeviceSurfaceFormatsKHR(sh->phys_dev, sc->surface, &nfmt, fmts) == VK_SUCCESS) {
			bool found = false;
			for (uint32_t i = 0; i < nfmt; i++) {
				if (fmts[i].format == VK_FORMAT_B8G8R8A8_UNORM
				    && fmts[i].colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) {
					chosen_fmt = fmts[i].format;
					chosen_cs = fmts[i].colorSpace;
					found = true;
					break;
				}
			}
			if (!found) {
				for (uint32_t i = 0; i < nfmt; i++) {
					if (fmts[i].format == VK_FORMAT_R8G8B8A8_UNORM) {
						chosen_fmt = fmts[i].format;
						chosen_cs = fmts[i].colorSpace;
						found = true;
						break;
					}
				}
			}
			if (!found && fmts[0].format != VK_FORMAT_UNDEFINED) {
				chosen_fmt = fmts[0].format;
				chosen_cs = fmts[0].colorSpace;
			}
		}
		free(fmts);
	}

	uint32_t img_cnt = caps.minImageCount < 2 ? 2 : caps.minImageCount;
	if (caps.maxImageCount > 0 && img_cnt > caps.maxImageCount)
		img_cnt = caps.maxImageCount;
	if (img_cnt > EGFX_VK_MAX_SC_IMGS)
		img_cnt = EGFX_VK_MAX_SC_IMGS;

	VkFlags alpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
	if (caps.supportedCompositeAlpha & VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR)
		alpha = VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR;
	else if (caps.supportedCompositeAlpha & VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR)
		alpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
	else if (caps.supportedCompositeAlpha)
		alpha = caps.supportedCompositeAlpha & (uint32_t) (-(int32_t) caps.supportedCompositeAlpha);

	pthread_mutex_lock(&sh->queue_mu);
	sh->vkQueueWaitIdle(sh->queue);
	pthread_mutex_unlock(&sh->queue_mu);

	vk_sc_destroy_views(sh, sc);
	VkSwapchainKHR old_sc = sc->swapchain;

	VkSwapchainCreateInfoKHR scci;
	memset(&scci, 0, sizeof scci);
	scci.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
	scci.surface = sc->surface;
	scci.minImageCount = img_cnt;
	scci.imageFormat = chosen_fmt;
	scci.imageColorSpace = chosen_cs;
	scci.imageExtent.width = rw;
	scci.imageExtent.height = rh;
	scci.imageArrayLayers = 1;
	scci.imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
	scci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
	scci.preTransform = caps.currentTransform;
	scci.compositeAlpha = alpha;
	scci.presentMode = VK_PRESENT_MODE_FIFO_KHR;
	scci.clipped = VK_TRUE;
	scci.oldSwapchain = old_sc;

	VkSwapchainKHR new_sc = VK_NULL_HANDLE;
	VkResult r = sh->vkCreateSwapchainKHR(sh->dev, &scci, NULL, &new_sc);
	if (old_sc)
		sh->vkDestroySwapchainKHR(sh->dev, old_sc, NULL);
	if (r != VK_SUCCESS || !new_sc) {
		sc->swapchain = VK_NULL_HANDLE;
		return false;
	}
	sc->swapchain = new_sc;
	sc->format = chosen_fmt;
	sc->rp_idx = vk_rp_index_for_format(chosen_fmt);
	sc->w = rw;
	sc->h = rh;
	sc->needs_recreate = false;

	uint32_t n = 0;
	sh->vkGetSwapchainImagesKHR(sh->dev, new_sc, &n, NULL);
	if (n > EGFX_VK_MAX_SC_IMGS) n = EGFX_VK_MAX_SC_IMGS;
	sh->vkGetSwapchainImagesKHR(sh->dev, new_sc, &n, sc->imgs);
	sc->img_count = n;

	for (uint32_t i = 0; i < n; i++) {
		VkImageViewCreateInfo ivci;
		memset(&ivci, 0, sizeof ivci);
		ivci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
		ivci.image = sc->imgs[i];
		ivci.viewType = VK_IMAGE_VIEW_TYPE_2D;
		ivci.format = chosen_fmt;
		ivci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
		ivci.subresourceRange.levelCount = 1;
		ivci.subresourceRange.layerCount = 1;
		if (sh->vkCreateImageView(sh->dev, &ivci, NULL, &sc->views[i]) != VK_SUCCESS) {
			vk_sc_destroy(sh, sc);
			return false;
		}
		VkFramebufferCreateInfo fbci;
		memset(&fbci, 0, sizeof fbci);
		fbci.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
		fbci.renderPass = sh->rp[sc->rp_idx];
		fbci.attachmentCount = 1;
		fbci.pAttachments = &sc->views[i];
		fbci.width = rw;
		fbci.height = rh;
		fbci.layers = 1;
		if (sh->vkCreateFramebuffer(sh->dev, &fbci, NULL, &sc->fbs[i]) != VK_SUCCESS) {
			vk_sc_destroy(sh, sc);
			return false;
		}
	}
	return true;
}

typedef struct {
	vk_tex_t rt;
	VkFramebuffer fb;
	vk_buf_t readback;
	int w, h;
} vk_grab_t;

static void
vk_grab_destroy (egfx_vk_shared_t *sh, vk_grab_t *gr)
{
	if (gr->fb) { sh->vkDestroyFramebuffer(sh->dev, gr->fb, NULL); gr->fb = VK_NULL_HANDLE; }
	vk_tex_destroy(sh, &gr->rt);
	vk_buf_destroy(sh, &gr->readback);
	gr->w = gr->h = 0;
}

static bool
vk_grab_ensure (egfx_vk_shared_t *sh, vk_grab_t *gr, int w, int h)
{
	if (gr->fb && gr->w == w && gr->h == h)
		return true;
	vk_grab_destroy(sh, gr);
	if (!vk_tex_create(sh, &gr->rt, VK_FORMAT_R8G8B8A8_UNORM, w, h,
	                   VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT))
		return false;
	if (!vk_buf_ensure(sh, &gr->readback, (size_t) w * (size_t) h * 4u,
	                   VK_BUFFER_USAGE_TRANSFER_DST_BIT)) {
		vk_grab_destroy(sh, gr);
		return false;
	}
	VkFramebufferCreateInfo fbci;
	memset(&fbci, 0, sizeof fbci);
	fbci.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
	fbci.renderPass = sh->rp[2];
	fbci.attachmentCount = 1;
	fbci.pAttachments = &gr->rt.view;
	fbci.width = (uint32_t) w;
	fbci.height = (uint32_t) h;
	fbci.layers = 1;
	if (sh->vkCreateFramebuffer(sh->dev, &fbci, NULL, &gr->fb) != VK_SUCCESS) {
		vk_grab_destroy(sh, gr);
		return false;
	}
	gr->w = w;
	gr->h = h;
	return true;
}

static void
vk_cmd_record_grab_copy (egfx_vk_shared_t *sh, VkCommandBuffer cmd,
                         vk_grab_t *gr, int w, int h)
{
	VkBufferImageCopy bic;
	memset(&bic, 0, sizeof bic);
	bic.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	bic.imageSubresource.layerCount = 1;
	bic.imageExtent.width = (uint32_t) w;
	bic.imageExtent.height = (uint32_t) h;
	bic.imageExtent.depth = 1;
	sh->vkCmdCopyImageToBuffer(
		cmd, gr->rt.img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
		gr->readback.buf, 1, &bic);
}

/* -------------------------------------------------------------------------
   Vulkan Backend for `pixels' Provider and Staged Blitter
   ------------------------------------------------------------------------- */

struct egfx_gpu_px {
	egfx_vk_shared_t *sh;
	vk_sc_t sc;
	vk_uploader_t up;
	vk_tex_t tex;
	bool has_tex;
	VkDescriptorPool dpool;
	VkDescriptorSet ds;
	VkCommandPool cpool;
	VkCommandBuffer cmds[EGFX_VK_INFLIGHT];
	VkCommandBuffer grab_cmd;
	VkSemaphore img_avail[EGFX_VK_INFLIGHT];
	VkSemaphore render_done[EGFX_VK_INFLIGHT];
	VkFence fences[EGFX_VK_INFLIGHT];
	VkFence grab_fence;
	int frame_slot;
	vk_grab_t grab;
};

egfx_gpu_px_t *
egfx_gpu_px_create (const egfx_gpu_desc_t *gpu)
{
	egfx_vk_shared_t *sh = vk_get_shared(gpu);
	if (!sh || gpu->vk_surface == VK_NULL_HANDLE)
		return NULL;
	egfx_gpu_px_t *g = calloc(1, sizeof *g);
	if (!g)
		return NULL;
	g->sh = sh;
	g->sc.surface = (VkSurfaceKHR) gpu->vk_surface;
	if (!vk_uploader_init(sh, &g->up))
		goto fail;

	VkDescriptorPoolSize ps = { VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1 };
	VkDescriptorPoolCreateInfo dpci = {
		VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, NULL, 0, 1, 1, &ps
	};
	if (sh->vkCreateDescriptorPool(sh->dev, &dpci, NULL, &g->dpool) != VK_SUCCESS)
		goto fail;
	VkDescriptorSetAllocateInfo dsai = {
		VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, NULL, g->dpool, 1, &sh->dsl_px
	};
	if (sh->vkAllocateDescriptorSets(sh->dev, &dsai, &g->ds) != VK_SUCCESS)
		goto fail;

	VkCommandPoolCreateInfo cpci = {
		VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL,
		VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, sh->qfam
	};
	if (sh->vkCreateCommandPool(sh->dev, &cpci, NULL, &g->cpool) != VK_SUCCESS)
		goto fail;
	VkCommandBufferAllocateInfo cbai = {
		VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL,
		g->cpool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, EGFX_VK_INFLIGHT
	};
	if (sh->vkAllocateCommandBuffers(sh->dev, &cbai, g->cmds) != VK_SUCCESS)
		goto fail;
	cbai.commandBufferCount = 1;
	if (sh->vkAllocateCommandBuffers(sh->dev, &cbai, &g->grab_cmd) != VK_SUCCESS)
		goto fail;

	VkSemaphoreCreateInfo sci = { VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, NULL, 0 };
	VkFenceCreateInfo fci = {
		VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, VK_FENCE_CREATE_SIGNALED_BIT
	};
	for (int i = 0; i < EGFX_VK_INFLIGHT; i++) {
		if (sh->vkCreateSemaphore(sh->dev, &sci, NULL, &g->img_avail[i]) != VK_SUCCESS
		    || sh->vkCreateSemaphore(sh->dev, &sci, NULL, &g->render_done[i]) != VK_SUCCESS
		    || sh->vkCreateFence(sh->dev, &fci, NULL, &g->fences[i]) != VK_SUCCESS)
			goto fail;
	}
	fci.flags = 0;
	if (sh->vkCreateFence(sh->dev, &fci, NULL, &g->grab_fence) != VK_SUCCESS)
		goto fail;
	return g;

fail:
	egfx_gpu_px_destroy(g);
	return NULL;
}

void
egfx_gpu_px_resize (egfx_gpu_px_t *g, int phys_w, int phys_h)
{
	(void) phys_w; (void) phys_h;
	if (g)
		g->sc.needs_recreate = true;
}

void
egfx_gpu_px_upload (egfx_gpu_px_t *g, const uint8_t *rgba, int w, int h)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return;
	egfx_vk_shared_t *sh = g->sh;
	bool recreated = false;
	if (!g->tex.img || g->tex.w != w || g->tex.h != h) {
		pthread_mutex_lock(&sh->queue_mu);
		sh->vkQueueWaitIdle(sh->queue);
		pthread_mutex_unlock(&sh->queue_mu);
		if (!vk_tex_create(sh, &g->tex, VK_FORMAT_R8G8B8A8_UNORM, w, h,
		                   VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT))
			return;
		recreated = true;
	}
	if (!vk_upload_tex_region(sh, &g->up, &g->tex, 0, 0, w, h, 4u, rgba))
		return;
	if (recreated || !g->has_tex) {
		VkDescriptorImageInfo dii = {
			sh->linear_samp, g->tex.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
		};
		VkWriteDescriptorSet wds;
		memset(&wds, 0, sizeof wds);
		wds.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
		wds.dstSet = g->ds;
		wds.dstBinding = 0;
		wds.descriptorCount = 1;
		wds.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
		wds.pImageInfo = &dii;
		sh->vkUpdateDescriptorSets(sh->dev, 1, &wds, 0, NULL);
		g->has_tex = true;
	}
}

static void
vk_px_record_pass (egfx_gpu_px_t *g, VkCommandBuffer cmd, int rp_idx,
                   VkFramebuffer fb, uint32_t w, uint32_t h, const float clear_rgba[4])
{
	egfx_vk_shared_t *sh = g->sh;
	float a = clear_rgba[3];
	VkClearValue cv;
	memset(&cv, 0, sizeof cv);
	cv.color.float32[0] = clear_rgba[0] * a;
	cv.color.float32[1] = clear_rgba[1] * a;
	cv.color.float32[2] = clear_rgba[2] * a;
	cv.color.float32[3] = a;

	VkRenderPassBeginInfo rpbi;
	memset(&rpbi, 0, sizeof rpbi);
	rpbi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
	rpbi.renderPass = sh->rp[rp_idx];
	rpbi.framebuffer = fb;
	rpbi.renderArea.extent.width = w;
	rpbi.renderArea.extent.height = h;
	rpbi.clearValueCount = 1;
	rpbi.pClearValues = &cv;
	sh->vkCmdBeginRenderPass(cmd, &rpbi, VK_SUBPASS_CONTENTS_INLINE);

	VkViewport vp = { 0.0f, 0.0f, (float) w, (float) h, 0.0f, 1.0f };
	VkRect2D sc = { { 0, 0 }, { w, h } };
	sh->vkCmdSetViewport(cmd, 0, 1, &vp);
	sh->vkCmdSetScissor(cmd, 0, 1, &sc);

	if (g->has_tex) {
		sh->vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, sh->pipe_px[rp_idx]);
		sh->vkCmdBindDescriptorSets(
			cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, sh->pl_px, 0, 1, &g->ds, 0, NULL);
		sh->vkCmdDraw(cmd, 4, 1, 0, 0);
	}
	sh->vkCmdEndRenderPass(cmd);
}

bool
egfx_gpu_px_render (egfx_gpu_px_t *g, int phys_w, int phys_h, const float clear_rgba[4])
{
	if (!g || phys_w <= 0 || phys_h <= 0)
		return false;
	egfx_vk_shared_t *sh = g->sh;
	if (!vk_sc_ensure(sh, &g->sc, phys_w, phys_h))
		return false;

	int s = g->frame_slot;
	sh->vkWaitForFences(sh->dev, 1, &g->fences[s], VK_TRUE, ~0ULL);

	uint32_t img_idx = 0;
	VkResult r = sh->vkAcquireNextImageKHR(
		sh->dev, g->sc.swapchain, ~0ULL, g->img_avail[s], VK_NULL_HANDLE, &img_idx);
	if (r == VK_ERROR_OUT_OF_DATE_KHR) {
		g->sc.needs_recreate = true;
		if (!vk_sc_ensure(sh, &g->sc, phys_w, phys_h))
			return false;
		r = sh->vkAcquireNextImageKHR(
			sh->dev, g->sc.swapchain, ~0ULL, g->img_avail[s], VK_NULL_HANDLE, &img_idx);
	}
	if (r != VK_SUCCESS && r != VK_SUBOPTIMAL_KHR)
		return false;
	if (r == VK_SUBOPTIMAL_KHR)
		g->sc.needs_recreate = true;

	sh->vkResetFences(sh->dev, 1, &g->fences[s]);
	sh->vkResetCommandBuffer(g->cmds[s], 0);
	VkCommandBufferBeginInfo cbi = {
		VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL,
		VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
	};
	sh->vkBeginCommandBuffer(g->cmds[s], &cbi);
	vk_px_record_pass(g, g->cmds[s], g->sc.rp_idx, g->sc.fbs[img_idx],
	                  g->sc.w, g->sc.h, clear_rgba);
	sh->vkEndCommandBuffer(g->cmds[s]);

	VkFlags wait_stage = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
	VkSubmitInfo si;
	memset(&si, 0, sizeof si);
	si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
	si.waitSemaphoreCount = 1;
	si.pWaitSemaphores = &g->img_avail[s];
	si.pWaitDstStageMask = &wait_stage;
	si.commandBufferCount = 1;
	si.pCommandBuffers = &g->cmds[s];
	si.signalSemaphoreCount = 1;
	si.pSignalSemaphores = &g->render_done[s];

	VkPresentInfoKHR pi;
	memset(&pi, 0, sizeof pi);
	pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
	pi.waitSemaphoreCount = 1;
	pi.pWaitSemaphores = &g->render_done[s];
	pi.swapchainCount = 1;
	pi.pSwapchains = &g->sc.swapchain;
	pi.pImageIndices = &img_idx;

	pthread_mutex_lock(&sh->queue_mu);
	VkResult sr = sh->vkQueueSubmit(sh->queue, 1, &si, g->fences[s]);
	VkResult pr = (sr == VK_SUCCESS) ? sh->vkQueuePresentKHR(sh->queue, &pi) : sr;
	pthread_mutex_unlock(&sh->queue_mu);

	if (pr == VK_ERROR_OUT_OF_DATE_KHR || pr == VK_SUBOPTIMAL_KHR)
		g->sc.needs_recreate = true;
	g->frame_slot = (s + 1) % EGFX_VK_INFLIGHT;
	return sr == VK_SUCCESS;
}

bool
egfx_gpu_px_grab (egfx_gpu_px_t *g, int w, int h,
                  const float clear_rgba[4], uint8_t *dst_rgba)
{
	if (!g || !dst_rgba || w <= 0 || h <= 0)
		return false;
	egfx_vk_shared_t *sh = g->sh;
	if (!vk_grab_ensure(sh, &g->grab, w, h))
		return false;

	VkCommandBuffer cmd = g->grab_cmd;
	sh->vkResetCommandBuffer(cmd, 0);
	VkCommandBufferBeginInfo cbi = {
		VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL,
		VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
	};
	sh->vkBeginCommandBuffer(cmd, &cbi);
	vk_px_record_pass(g, cmd, 2, g->grab.fb, (uint32_t) w, (uint32_t) h, clear_rgba);
	vk_cmd_record_grab_copy(sh, cmd, &g->grab, w, h);
	sh->vkEndCommandBuffer(cmd);

	VkSubmitInfo si;
	memset(&si, 0, sizeof si);
	si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
	si.commandBufferCount = 1;
	si.pCommandBuffers = &cmd;
	sh->vkResetFences(sh->dev, 1, &g->grab_fence);
	pthread_mutex_lock(&sh->queue_mu);
	VkResult r = sh->vkQueueSubmit(sh->queue, 1, &si, g->grab_fence);
	pthread_mutex_unlock(&sh->queue_mu);
	if (r != VK_SUCCESS)
		return false;
	sh->vkWaitForFences(sh->dev, 1, &g->grab_fence, VK_TRUE, ~0ULL);
	memcpy(dst_rgba, g->grab.readback.mapped, (size_t) w * (size_t) h * 4u);
	return true;
}

void
egfx_gpu_px_destroy (egfx_gpu_px_t *g)
{
	if (!g)
		return;
	egfx_vk_shared_t *sh = g->sh;
	pthread_mutex_lock(&sh->queue_mu);
	sh->vkQueueWaitIdle(sh->queue);
	pthread_mutex_unlock(&sh->queue_mu);

	vk_grab_destroy(sh, &g->grab);
	vk_sc_destroy(sh, &g->sc);
	vk_tex_destroy(sh, &g->tex);
	vk_uploader_destroy(sh, &g->up);
	if (g->grab_fence) sh->vkDestroyFence(sh->dev, g->grab_fence, NULL);
	for (int i = 0; i < EGFX_VK_INFLIGHT; i++) {
		if (g->fences[i])      sh->vkDestroyFence(sh->dev, g->fences[i], NULL);
		if (g->render_done[i]) sh->vkDestroySemaphore(sh->dev, g->render_done[i], NULL);
		if (g->img_avail[i])   sh->vkDestroySemaphore(sh->dev, g->img_avail[i], NULL);
	}
	if (g->cpool) sh->vkDestroyCommandPool(sh->dev, g->cpool, NULL);
	if (g->dpool) sh->vkDestroyDescriptorPool(sh->dev, g->dpool, NULL);
	free(g);
}

/* -------------------------------------------------------------------------
   Vulkan Backend for `egfx-2d' Provider
   ------------------------------------------------------------------------- */

typedef struct {
	float res[2];
	float scale;
	int32_t base_idx;
} vk_d2_push_t;

typedef struct {
	float rect[4];
	float clip[4];
	float res[2];
	float scale;
	float radius;
	float opacity;
	float pad[3];
} vk_img_push_t;

typedef struct {
	float res[2];
	float scale;
	int32_t base_idx;
} vk_lbl_push_t;

struct egfx_gpu_2d {
	egfx_vk_shared_t *sh;
	vk_sc_t sc;
	vk_uploader_t up;

	vk_tex_t font_tex;
	vk_tex_t atlas_tex;
	bool atlas_ready;
	vk_tex_t img_texs[EGFX_VK_IMG_SLOTS];
	VkDescriptorSet img_ds[EGFX_VK_IMG_SLOTS];

	VkDescriptorPool dpool;
	VkDescriptorSet d2_ds[EGFX_VK_INFLIGHT];
	VkDescriptorSet lbl_ds[EGFX_VK_INFLIGHT];
	VkCommandPool cpool;
	VkCommandBuffer cmds[EGFX_VK_INFLIGHT];
	VkCommandBuffer grab_cmd;
	VkSemaphore img_avail[EGFX_VK_INFLIGHT];
	VkSemaphore render_done[EGFX_VK_INFLIGHT];
	VkFence fences[EGFX_VK_INFLIGHT];
	VkFence grab_fence;
	int frame_slot;

	float *shapes_cpu;
	int shapes_count, shapes_cap;
	uint64_t shapes_gen;
	vk_buf_t shape_bufs[EGFX_VK_INFLIGHT];
	uint64_t shape_buf_gen[EGFX_VK_INFLIGHT];

	float *groups_cpu;
	int groups_count, groups_cap;
	uint64_t groups_gen;
	vk_buf_t group_bufs[EGFX_VK_INFLIGHT];
	uint64_t group_buf_gen[EGFX_VK_INFLIGHT];

	vk_buf_t label_bufs[EGFX_VK_INFLIGHT];
	int label_cap_inst[EGFX_VK_INFLIGHT];
	int frame_label_count;
	int label_grow_hint;

	vk_grab_t grab;

	/* Active frame recording state */
	bool in_frame;
	bool frame_offscreen;
	int active_slot;
	int active_rp_idx;
	uint32_t active_img_idx;
	VkCommandBuffer cur_cmd;
};

static void
vk_2d_update_d2_ds (egfx_gpu_2d_t *g, int s)
{
	egfx_vk_shared_t *sh = g->sh;
	if (!g->shape_bufs[s].buf || !g->group_bufs[s].buf || !g->font_tex.view)
		return;
	VkDescriptorBufferInfo b0 = { g->shape_bufs[s].buf, 0, VK_WHOLE_SIZE };
	VkDescriptorBufferInfo b1 = { g->group_bufs[s].buf, 0, VK_WHOLE_SIZE };
	VkDescriptorImageInfo  i2 = {
		sh->nearest_samp, g->font_tex.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
	};
	VkWriteDescriptorSet w[3];
	memset(w, 0, sizeof w);
	w[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	w[0].dstSet = g->d2_ds[s];
	w[0].dstBinding = 0;
	w[0].descriptorCount = 1;
	w[0].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
	w[0].pBufferInfo = &b0;

	w[1].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	w[1].dstSet = g->d2_ds[s];
	w[1].dstBinding = 1;
	w[1].descriptorCount = 1;
	w[1].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
	w[1].pBufferInfo = &b1;

	w[2].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	w[2].dstSet = g->d2_ds[s];
	w[2].dstBinding = 2;
	w[2].descriptorCount = 1;
	w[2].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
	w[2].pImageInfo = &i2;

	sh->vkUpdateDescriptorSets(sh->dev, 3, w, 0, NULL);
}

static void
vk_2d_update_lbl_ds (egfx_gpu_2d_t *g, int s)
{
	egfx_vk_shared_t *sh = g->sh;
	if (!g->label_bufs[s].buf || !g->atlas_tex.view)
		return;
	VkDescriptorBufferInfo b0 = { g->label_bufs[s].buf, 0, VK_WHOLE_SIZE };
	VkDescriptorImageInfo  i1 = {
		sh->linear_samp, g->atlas_tex.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
	};
	VkWriteDescriptorSet w[2];
	memset(w, 0, sizeof w);
	w[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	w[0].dstSet = g->lbl_ds[s];
	w[0].dstBinding = 0;
	w[0].descriptorCount = 1;
	w[0].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
	w[0].pBufferInfo = &b0;

	w[1].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	w[1].dstSet = g->lbl_ds[s];
	w[1].dstBinding = 1;
	w[1].descriptorCount = 1;
	w[1].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
	w[1].pImageInfo = &i1;

	sh->vkUpdateDescriptorSets(sh->dev, 2, w, 0, NULL);
}

static bool
vk_2d_ensure_atlas (egfx_gpu_2d_t *g)
{
	if (g->atlas_ready && g->atlas_tex.img)
		return true;
	egfx_vk_shared_t *sh = g->sh;
	if (!vk_tex_create(sh, &g->atlas_tex, VK_FORMAT_R8G8B8A8_UNORM,
	                   EGFX_VK_ATLAS_SIZE, EGFX_VK_ATLAS_SIZE,
	                   VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT))
		return false;
	/* Transition freshly allocated atlas image to SHADER_READ_ONLY_OPTIMAL
	   using a 1x1 transparent seed pixel so partial uploads are always valid. */
	uint8_t zero4[4] = { 0, 0, 0, 0 };
	if (!vk_upload_tex_region(sh, &g->up, &g->atlas_tex, 0, 0, 1, 1, 4u, zero4))
		return false;
	pthread_mutex_lock(&sh->queue_mu);
	sh->vkQueueWaitIdle(sh->queue);
	pthread_mutex_unlock(&sh->queue_mu);
	g->atlas_ready = true;
	for (int i = 0; i < EGFX_VK_INFLIGHT; i++)
		vk_2d_update_lbl_ds(g, i);
	return true;
}

egfx_gpu_2d_t *
egfx_gpu_2d_create (const egfx_gpu_desc_t *gpu, const uint8_t font8x8[95][8])
{
	egfx_vk_shared_t *sh = vk_get_shared(gpu);
	if (!sh || gpu->vk_surface == VK_NULL_HANDLE)
		return NULL;
	egfx_gpu_2d_t *g = calloc(1, sizeof *g);
	if (!g)
		return NULL;
	g->sh = sh;
	g->sc.surface = (VkSurfaceKHR) gpu->vk_surface;
	if (!vk_uploader_init(sh, &g->up))
		goto fail;

	/* Upload 8x8 bitmap ASCII font texture (760x8 R8_UNORM). */
	{
		const int fw = 95 * 8, fh = 8;
		uint8_t *px = calloc((size_t) fw * (size_t) fh, 1);
		if (!px)
			goto fail;
		for (int ch = 0; ch < 95; ch++) {
			for (int row = 0; row < 8; row++) {
				uint8_t bits = font8x8[ch][row];
				for (int col = 0; col < 8; col++)
					px[row * fw + ch * 8 + col] = (bits & (0x80u >> col)) ? 255 : 0;
			}
		}
		bool ok = vk_tex_create(sh, &g->font_tex, VK_FORMAT_R8_UNORM, fw, fh,
		                        VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT)
			&& vk_upload_tex_region(sh, &g->up, &g->font_tex, 0, 0, fw, fh, 1u, px);
		free(px);
		if (!ok)
			goto fail;
	}

	/* Descriptor pool: d2_ds[2] + lbl_ds[2] + img_ds[128]. */
	{
		VkDescriptorPoolSize ps[2] = {
			{ VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, (uint32_t) (EGFX_VK_INFLIGHT * 3) },
			{ VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
			  (uint32_t) (EGFX_VK_INFLIGHT * 2 + EGFX_VK_IMG_SLOTS) },
		};
		VkDescriptorPoolCreateInfo dpci = {
			VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, NULL, 0,
			(uint32_t) (EGFX_VK_INFLIGHT * 2 + EGFX_VK_IMG_SLOTS), 2, ps
		};
		if (sh->vkCreateDescriptorPool(sh->dev, &dpci, NULL, &g->dpool) != VK_SUCCESS)
			goto fail;

		VkDescriptorSetLayout d2_ls[EGFX_VK_INFLIGHT];
		VkDescriptorSetLayout lbl_ls[EGFX_VK_INFLIGHT];
		for (int i = 0; i < EGFX_VK_INFLIGHT; i++) {
			d2_ls[i] = sh->dsl_d2;
			lbl_ls[i] = sh->dsl_lbl;
		}
		VkDescriptorSetAllocateInfo dsai = {
			VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, NULL,
			g->dpool, EGFX_VK_INFLIGHT, d2_ls
		};
		if (sh->vkAllocateDescriptorSets(sh->dev, &dsai, g->d2_ds) != VK_SUCCESS)
			goto fail;
		dsai.pSetLayouts = lbl_ls;
		if (sh->vkAllocateDescriptorSets(sh->dev, &dsai, g->lbl_ds) != VK_SUCCESS)
			goto fail;
		for (int i = 0; i < EGFX_VK_IMG_SLOTS; i++) {
			VkDescriptorSetAllocateInfo iai = {
				VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, NULL,
				g->dpool, 1, &sh->dsl_img
			};
			if (sh->vkAllocateDescriptorSets(sh->dev, &iai, &g->img_ds[i]) != VK_SUCCESS)
				goto fail;
		}
	}

	/* Command pool, command buffers & sync primitives */
	{
		VkCommandPoolCreateInfo cpci = {
			VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL,
			VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, sh->qfam
		};
		if (sh->vkCreateCommandPool(sh->dev, &cpci, NULL, &g->cpool) != VK_SUCCESS)
			goto fail;
		VkCommandBufferAllocateInfo cbai = {
			VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL,
			g->cpool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, EGFX_VK_INFLIGHT
		};
		if (sh->vkAllocateCommandBuffers(sh->dev, &cbai, g->cmds) != VK_SUCCESS)
			goto fail;
		cbai.commandBufferCount = 1;
		if (sh->vkAllocateCommandBuffers(sh->dev, &cbai, &g->grab_cmd) != VK_SUCCESS)
			goto fail;

		VkSemaphoreCreateInfo sci = { VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, NULL, 0 };
		VkFenceCreateInfo fci = {
			VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, VK_FENCE_CREATE_SIGNALED_BIT
		};
		for (int i = 0; i < EGFX_VK_INFLIGHT; i++) {
			if (sh->vkCreateSemaphore(sh->dev, &sci, NULL, &g->img_avail[i]) != VK_SUCCESS
			    || sh->vkCreateSemaphore(sh->dev, &sci, NULL, &g->render_done[i]) != VK_SUCCESS
			    || sh->vkCreateFence(sh->dev, &fci, NULL, &g->fences[i]) != VK_SUCCESS)
				goto fail;
			if (!vk_buf_ensure(sh, &g->shape_bufs[i], 16384u, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)
			    || !vk_buf_ensure(sh, &g->group_bufs[i], 1024u, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)
			    || !vk_buf_ensure(sh, &g->label_bufs[i],
			                      (size_t) EGFX_VK_INIT_LABELS * 16u * sizeof(float),
			                      VK_BUFFER_USAGE_STORAGE_BUFFER_BIT))
				goto fail;
			g->label_cap_inst[i] = EGFX_VK_INIT_LABELS;
			vk_2d_update_d2_ds(g, i);
		}
		fci.flags = 0;
		if (sh->vkCreateFence(sh->dev, &fci, NULL, &g->grab_fence) != VK_SUCCESS)
			goto fail;
	}

	float id_grp[8] = { 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f };
	egfx_gpu_2d_upload_groups(g, id_grp, 1);
	return g;

fail:
	egfx_gpu_2d_destroy(g);
	return NULL;
}

void
egfx_gpu_2d_resize (egfx_gpu_2d_t *g, int phys_w, int phys_h)
{
	(void) phys_w; (void) phys_h;
	if (g)
		g->sc.needs_recreate = true;
}

void
egfx_gpu_2d_upload_shapes (egfx_gpu_2d_t *g, const float *packed, int count)
{
	if (!g)
		return;
	if (count <= 0 || !packed) {
		g->shapes_count = 0;
		g->shapes_gen++;
		return;
	}
	if (count > g->shapes_cap) {
		int ncap = g->shapes_cap ? g->shapes_cap * 2 : 64;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(g->shapes_cpu, (size_t) ncap * 36u * sizeof(float));
		if (!nb)
			return;
		g->shapes_cpu = nb;
		g->shapes_cap = ncap;
	}
	memcpy(g->shapes_cpu, packed, (size_t) count * 36u * sizeof(float));
	g->shapes_count = count;
	g->shapes_gen++;
}

void
egfx_gpu_2d_patch_shape_row (egfx_gpu_2d_t *g, int idx, const float row36[36])
{
	if (!g || !g->shapes_cpu || idx < 0 || idx >= g->shapes_count || !row36)
		return;
	memcpy(g->shapes_cpu + (size_t) idx * 36u, row36, 36u * sizeof(float));
	g->shapes_gen++;
}

void
egfx_gpu_2d_upload_groups (egfx_gpu_2d_t *g, const float *buf8, int count)
{
	if (!g || count <= 0 || !buf8)
		return;
	if (count > g->groups_cap) {
		int ncap = g->groups_cap ? g->groups_cap * 2 : 32;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(g->groups_cpu, (size_t) ncap * 8u * sizeof(float));
		if (!nb)
			return;
		g->groups_cpu = nb;
		g->groups_cap = ncap;
	}
	memcpy(g->groups_cpu, buf8, (size_t) count * 8u * sizeof(float));
	g->groups_count = count;
	g->groups_gen++;
}

void
egfx_gpu_2d_atlas_reset (egfx_gpu_2d_t *g)
{
	if (!g)
		return;
	egfx_vk_shared_t *sh = g->sh;
	pthread_mutex_lock(&sh->queue_mu);
	sh->vkQueueWaitIdle(sh->queue);
	pthread_mutex_unlock(&sh->queue_mu);
	vk_tex_destroy(sh, &g->atlas_tex);
	g->atlas_ready = false;
}

void
egfx_gpu_2d_atlas_upload (egfx_gpu_2d_t *g, int x, int y, int w, int h,
                          const uint8_t *rgba)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return;
	if (!vk_2d_ensure_atlas(g))
		return;
	vk_upload_tex_region(g->sh, &g->up, &g->atlas_tex, x, y, w, h, 4u, rgba);
}

uint32_t
egfx_gpu_2d_img_create (egfx_gpu_2d_t *g, int w, int h, const uint8_t *rgba)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return 0;
	int slot = -1;
	for (int i = 0; i < EGFX_VK_IMG_SLOTS; i++) {
		if (!g->img_texs[i].img) {
			slot = i;
			break;
		}
	}
	if (slot < 0)
		return 0;
	egfx_vk_shared_t *sh = g->sh;
	if (!vk_tex_create(sh, &g->img_texs[slot], VK_FORMAT_R8G8B8A8_UNORM, w, h,
	                   VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT))
		return 0;
	if (!vk_upload_tex_region(sh, &g->up, &g->img_texs[slot], 0, 0, w, h, 4u, rgba)) {
		vk_tex_destroy(sh, &g->img_texs[slot]);
		return 0;
	}
	VkDescriptorImageInfo dii = {
		sh->linear_samp, g->img_texs[slot].view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
	};
	VkWriteDescriptorSet wds;
	memset(&wds, 0, sizeof wds);
	wds.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	wds.dstSet = g->img_ds[slot];
	wds.dstBinding = 0;
	wds.descriptorCount = 1;
	wds.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
	wds.pImageInfo = &dii;
	sh->vkUpdateDescriptorSets(sh->dev, 1, &wds, 0, NULL);
	return (uint32_t) (slot + 1);
}

void
egfx_gpu_2d_img_destroy (egfx_gpu_2d_t *g, uint32_t handle)
{
	if (!g || handle == 0 || handle > EGFX_VK_IMG_SLOTS)
		return;
	egfx_vk_shared_t *sh = g->sh;
	pthread_mutex_lock(&sh->queue_mu);
	sh->vkQueueWaitIdle(sh->queue);
	pthread_mutex_unlock(&sh->queue_mu);
	vk_tex_destroy(sh, &g->img_texs[handle - 1]);
}

static void
vk_2d_sync_slot_buffers (egfx_gpu_2d_t *g, int s)
{
	egfx_vk_shared_t *sh = g->sh;
	bool ds_dirty = false;

	size_t need_sh = (size_t) (g->shapes_count > 0 ? g->shapes_count : 1) * 36u * sizeof(float);
	if (g->shape_bufs[s].cap < need_sh) {
		if (vk_buf_ensure(sh, &g->shape_bufs[s], need_sh, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)) {
			g->shape_buf_gen[s] = 0;
			ds_dirty = true;
		}
	}
	if (g->shape_bufs[s].mapped && g->shapes_cpu && g->shapes_count > 0
	    && g->shape_buf_gen[s] != g->shapes_gen) {
		memcpy(g->shape_bufs[s].mapped, g->shapes_cpu,
		       (size_t) g->shapes_count * 36u * sizeof(float));
		g->shape_buf_gen[s] = g->shapes_gen;
	}

	size_t need_gr = (size_t) (g->groups_count > 0 ? g->groups_count : 1) * 8u * sizeof(float);
	if (g->group_bufs[s].cap < need_gr) {
		if (vk_buf_ensure(sh, &g->group_bufs[s], need_gr, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)) {
			g->group_buf_gen[s] = 0;
			ds_dirty = true;
		}
	}
	if (g->group_bufs[s].mapped && g->groups_cpu && g->groups_count > 0
	    && g->group_buf_gen[s] != g->groups_gen) {
		memcpy(g->group_bufs[s].mapped, g->groups_cpu,
		       (size_t) g->groups_count * 8u * sizeof(float));
		g->group_buf_gen[s] = g->groups_gen;
	}

	if (ds_dirty)
		vk_2d_update_d2_ds(g, s);

	if (g->label_grow_hint > g->label_cap_inst[s]) {
		int ncap = g->label_cap_inst[s] ? g->label_cap_inst[s] * 2 : EGFX_VK_INIT_LABELS;
		while (ncap < g->label_grow_hint) ncap *= 2;
		if (vk_buf_ensure(sh, &g->label_bufs[s],
		                  (size_t) ncap * 16u * sizeof(float),
		                  VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)) {
			g->label_cap_inst[s] = ncap;
			if (g->atlas_ready)
				vk_2d_update_lbl_ds(g, s);
		}
	}
}

bool
egfx_gpu_2d_begin_frame (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         const float clear_rgba[4], bool offscreen)
{
	if (!g || phys_w <= 0 || phys_h <= 0 || g->in_frame)
		return false;
	egfx_vk_shared_t *sh = g->sh;
	int s = g->frame_slot;
	sh->vkWaitForFences(sh->dev, 1, &g->fences[s], VK_TRUE, ~0ULL);

	VkFramebuffer fb = VK_NULL_HANDLE;
	int rp_idx = 0;
	uint32_t fb_w = (uint32_t) phys_w, fb_h = (uint32_t) phys_h;
	uint32_t img_idx = 0;
	VkCommandBuffer cmd = NULL;

	if (offscreen) {
		if (!vk_grab_ensure(sh, &g->grab, phys_w, phys_h))
			return false;
		fb = g->grab.fb;
		rp_idx = 2;
		cmd = g->grab_cmd;
	} else {
		if (!vk_sc_ensure(sh, &g->sc, phys_w, phys_h))
			return false;
		VkResult r = sh->vkAcquireNextImageKHR(
			sh->dev, g->sc.swapchain, ~0ULL, g->img_avail[s], VK_NULL_HANDLE, &img_idx);
		if (r == VK_ERROR_OUT_OF_DATE_KHR) {
			g->sc.needs_recreate = true;
			if (!vk_sc_ensure(sh, &g->sc, phys_w, phys_h))
				return false;
			r = sh->vkAcquireNextImageKHR(
				sh->dev, g->sc.swapchain, ~0ULL, g->img_avail[s], VK_NULL_HANDLE, &img_idx);
		}
		if (r != VK_SUCCESS && r != VK_SUBOPTIMAL_KHR)
			return false;
		if (r == VK_SUBOPTIMAL_KHR)
			g->sc.needs_recreate = true;
		fb = g->sc.fbs[img_idx];
		rp_idx = g->sc.rp_idx;
		fb_w = g->sc.w;
		fb_h = g->sc.h;
		cmd = g->cmds[s];
	}

	vk_2d_sync_slot_buffers(g, s);
	g->frame_label_count = 0;

	sh->vkResetCommandBuffer(cmd, 0);
	VkCommandBufferBeginInfo cbi = {
		VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL,
		VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
	};
	sh->vkBeginCommandBuffer(cmd, &cbi);

	float a = clear_rgba[3];
	VkClearValue cv;
	memset(&cv, 0, sizeof cv);
	cv.color.float32[0] = clear_rgba[0] * a;
	cv.color.float32[1] = clear_rgba[1] * a;
	cv.color.float32[2] = clear_rgba[2] * a;
	cv.color.float32[3] = a;

	VkRenderPassBeginInfo rpbi;
	memset(&rpbi, 0, sizeof rpbi);
	rpbi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
	rpbi.renderPass = sh->rp[rp_idx];
	rpbi.framebuffer = fb;
	rpbi.renderArea.extent.width = fb_w;
	rpbi.renderArea.extent.height = fb_h;
	rpbi.clearValueCount = 1;
	rpbi.pClearValues = &cv;
	sh->vkCmdBeginRenderPass(cmd, &rpbi, VK_SUBPASS_CONTENTS_INLINE);

	VkViewport vp = { 0.0f, 0.0f, (float) fb_w, (float) fb_h, 0.0f, 1.0f };
	VkRect2D sc = { { 0, 0 }, { fb_w, fb_h } };
	sh->vkCmdSetViewport(cmd, 0, 1, &vp);
	sh->vkCmdSetScissor(cmd, 0, 1, &sc);

	g->in_frame = true;
	g->frame_offscreen = offscreen;
	g->active_slot = s;
	g->active_rp_idx = rp_idx;
	g->active_img_idx = img_idx;
	g->cur_cmd = cmd;
	return true;
}

void
egfx_gpu_2d_draw_shapes (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         float scale, int base_idx, int count)
{
	if (!g || !g->in_frame || !g->cur_cmd || count <= 0)
		return;
	egfx_vk_shared_t *sh = g->sh;
	int s = g->active_slot;
	vk_d2_push_t u = { { (float) phys_w, (float) phys_h }, scale, base_idx };
	sh->vkCmdBindPipeline(g->cur_cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
	                      sh->pipe_d2[g->active_rp_idx]);
	sh->vkCmdBindDescriptorSets(g->cur_cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
	                            sh->pl_d2, 0, 1, &g->d2_ds[s], 0, NULL);
	sh->vkCmdPushConstants(g->cur_cmd, sh->pl_d2,
	                       VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
	                       0, sizeof u, &u);
	sh->vkCmdDraw(g->cur_cmd, 4, (uint32_t) count, 0, 0);
}

void
egfx_gpu_2d_draw_image (egfx_gpu_2d_t *g, uint32_t img_handle,
                        int phys_w, int phys_h, float scale,
                        const float rect[4], float radius,
                        float opacity, const float clip[4])
{
	if (!g || !g->in_frame || !g->cur_cmd
	    || img_handle == 0 || img_handle > EGFX_VK_IMG_SLOTS)
		return;
	int slot = (int) img_handle - 1;
	if (!g->img_texs[slot].img)
		return;
	egfx_vk_shared_t *sh = g->sh;
	vk_img_push_t u;
	memset(&u, 0, sizeof u);
	memcpy(u.rect, rect, 4u * sizeof(float));
	memcpy(u.clip, clip, 4u * sizeof(float));
	u.res[0] = (float) phys_w;
	u.res[1] = (float) phys_h;
	u.scale = scale;
	u.radius = radius;
	u.opacity = opacity;

	sh->vkCmdBindPipeline(g->cur_cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
	                      sh->pipe_img[g->active_rp_idx]);
	sh->vkCmdBindDescriptorSets(g->cur_cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
	                            sh->pl_img, 0, 1, &g->img_ds[slot], 0, NULL);
	sh->vkCmdPushConstants(g->cur_cmd, sh->pl_img,
	                       VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
	                       0, sizeof u, &u);
	sh->vkCmdDraw(g->cur_cmd, 4, 1, 0, 0);
}

void
egfx_gpu_2d_draw_labels (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         float scale, const float *inst16, int count)
{
	if (!g || !g->in_frame || !g->cur_cmd || !g->atlas_ready || !inst16 || count <= 0)
		return;
	int s = g->active_slot;
	int base = g->frame_label_count;
	int avail = g->label_cap_inst[s] - base;
	if (avail <= 0) {
		g->label_grow_hint = base + count;
		return;
	}
	if (count > avail) {
		g->label_grow_hint = base + count;
		count = avail;
	}
	float *dst = (float *) g->label_bufs[s].mapped;
	if (!dst)
		return;
	memcpy(dst + (size_t) base * 16u, inst16, (size_t) count * 16u * sizeof(float));
	g->frame_label_count = base + count;

	egfx_vk_shared_t *sh = g->sh;
	vk_lbl_push_t u = { { (float) phys_w, (float) phys_h }, scale, base };
	sh->vkCmdBindPipeline(g->cur_cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
	                      sh->pipe_lbl[g->active_rp_idx]);
	sh->vkCmdBindDescriptorSets(g->cur_cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
	                            sh->pl_lbl, 0, 1, &g->lbl_ds[s], 0, NULL);
	sh->vkCmdPushConstants(g->cur_cmd, sh->pl_lbl, VK_SHADER_STAGE_VERTEX_BIT,
	                       0, sizeof u, &u);
	sh->vkCmdDraw(g->cur_cmd, 4, (uint32_t) count, 0, 0);
}

bool
egfx_gpu_2d_end_frame (egfx_gpu_2d_t *g, uint8_t *grab_dst_rgba,
                       int grab_w, int grab_h)
{
	if (!g || !g->in_frame || !g->cur_cmd)
		return false;
	egfx_vk_shared_t *sh = g->sh;
	VkCommandBuffer cmd = g->cur_cmd;
	bool offscreen = g->frame_offscreen;
	int s = g->active_slot;
	uint32_t img_idx = g->active_img_idx;
	g->in_frame = false;
	g->cur_cmd = NULL;

	sh->vkCmdEndRenderPass(cmd);

	if (offscreen && grab_dst_rgba && grab_w > 0 && grab_h > 0) {
		vk_cmd_record_grab_copy(sh, cmd, &g->grab, grab_w, grab_h);
		sh->vkEndCommandBuffer(cmd);
		VkSubmitInfo si;
		memset(&si, 0, sizeof si);
		si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
		si.commandBufferCount = 1;
		si.pCommandBuffers = &cmd;
		sh->vkResetFences(sh->dev, 1, &g->grab_fence);
		pthread_mutex_lock(&sh->queue_mu);
		VkResult r = sh->vkQueueSubmit(sh->queue, 1, &si, g->grab_fence);
		pthread_mutex_unlock(&sh->queue_mu);
		if (r != VK_SUCCESS)
			return false;
		sh->vkWaitForFences(sh->dev, 1, &g->grab_fence, VK_TRUE, ~0ULL);
		memcpy(grab_dst_rgba, g->grab.readback.mapped,
		       (size_t) grab_w * (size_t) grab_h * 4u);
		return true;
	}

	sh->vkEndCommandBuffer(cmd);
	sh->vkResetFences(sh->dev, 1, &g->fences[s]);

	VkFlags wait_stage = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
	VkSubmitInfo si;
	memset(&si, 0, sizeof si);
	si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
	si.waitSemaphoreCount = 1;
	si.pWaitSemaphores = &g->img_avail[s];
	si.pWaitDstStageMask = &wait_stage;
	si.commandBufferCount = 1;
	si.pCommandBuffers = &cmd;
	si.signalSemaphoreCount = 1;
	si.pSignalSemaphores = &g->render_done[s];

	VkPresentInfoKHR pi;
	memset(&pi, 0, sizeof pi);
	pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
	pi.waitSemaphoreCount = 1;
	pi.pWaitSemaphores = &g->render_done[s];
	pi.swapchainCount = 1;
	pi.pSwapchains = &g->sc.swapchain;
	pi.pImageIndices = &img_idx;

	pthread_mutex_lock(&sh->queue_mu);
	VkResult sr = sh->vkQueueSubmit(sh->queue, 1, &si, g->fences[s]);
	VkResult pr = (sr == VK_SUCCESS) ? sh->vkQueuePresentKHR(sh->queue, &pi) : sr;
	pthread_mutex_unlock(&sh->queue_mu);

	if (pr == VK_ERROR_OUT_OF_DATE_KHR || pr == VK_SUBOPTIMAL_KHR)
		g->sc.needs_recreate = true;
	g->frame_slot = (s + 1) % EGFX_VK_INFLIGHT;
	return sr == VK_SUCCESS;
}

void
egfx_gpu_2d_destroy (egfx_gpu_2d_t *g)
{
	if (!g)
		return;
	egfx_vk_shared_t *sh = g->sh;
	pthread_mutex_lock(&sh->queue_mu);
	sh->vkQueueWaitIdle(sh->queue);
	pthread_mutex_unlock(&sh->queue_mu);

	vk_grab_destroy(sh, &g->grab);
	vk_sc_destroy(sh, &g->sc);
	vk_tex_destroy(sh, &g->font_tex);
	vk_tex_destroy(sh, &g->atlas_tex);
	for (int i = 0; i < EGFX_VK_IMG_SLOTS; i++)
		vk_tex_destroy(sh, &g->img_texs[i]);
	if (g->grab_fence) sh->vkDestroyFence(sh->dev, g->grab_fence, NULL);
	for (int i = 0; i < EGFX_VK_INFLIGHT; i++) {
		vk_buf_destroy(sh, &g->shape_bufs[i]);
		vk_buf_destroy(sh, &g->group_bufs[i]);
		vk_buf_destroy(sh, &g->label_bufs[i]);
		if (g->fences[i])      sh->vkDestroyFence(sh->dev, g->fences[i], NULL);
		if (g->render_done[i]) sh->vkDestroySemaphore(sh->dev, g->render_done[i], NULL);
		if (g->img_avail[i])   sh->vkDestroySemaphore(sh->dev, g->img_avail[i], NULL);
	}
	vk_uploader_destroy(sh, &g->up);
	if (g->cpool) sh->vkDestroyCommandPool(sh->dev, g->cpool, NULL);
	if (g->dpool) sh->vkDestroyDescriptorPool(sh->dev, g->dpool, NULL);
	free(g->shapes_cpu);
	free(g->groups_cpu);
	free(g);
}
