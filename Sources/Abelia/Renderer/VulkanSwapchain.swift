#if os(Linux)
import CVolk
import Glibc
import Skia

/// Per-window Wayland `VkSurfaceKHR` + `VkSwapchainKHR` presenter for Skia Graphite (`~Copyable`).
public struct VulkanSwapchain: ~Copyable {
    private static let framesInFlight = 2
    private static let vkImageLayoutUndefined: Int32 = 0
    private static let vkImageLayoutPresentSrcKHR: Int32 = 1_000_001_002

    private final class FrameSlot {
        var inFlight = false
    }

    private let surface: VkSurfaceKHR
    private var swapchain: VkSwapchainKHR?
    private var images: [VkImage] = []
    private var renderFinishedSemaphores: [VkSemaphore] = []
    private let acquiredSemaphores: [VkSemaphore]
    private let slots: [FrameSlot]
    private let presentableState: SKGraphiteMutableTextureState

    private var format: VkFormat = VK_FORMAT_UNDEFINED
    private var colorType: SKColorType = .bgra8888
    private var usage: VkImageUsageFlags = 0
    public private(set) var extent = SurfaceSize(width: 0, height: 0)
    private var frameCounter: Int = 0
    private var needsRecreate = true
    private var destroyed = false

    public init(
        context: borrowing VulkanContext,
        waylandDisplay: OpaquePointer,
        waylandSurface: OpaquePointer
    ) throws(VulkanError) {
        guard let createWaylandSurface = context.owner.instanceTable.pointee.vkCreateWaylandSurfaceKHR else {
            throw .missingProc("vkCreateWaylandSurfaceKHR")
        }

        var surfaceInfo = VkWaylandSurfaceCreateInfoKHR()
        surfaceInfo.sType = VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR
        surfaceInfo.display = waylandDisplay
        surfaceInfo.surface = waylandSurface

        var vkSurface: VkSurfaceKHR?
        let result = createWaylandSurface(context.owner.instance, &surfaceInfo, nil, &vkSurface)
        guard result == VK_SUCCESS, let vkSurface else {
            throw .vulkanCallFailed(call: "vkCreateWaylandSurfaceKHR", result: result)
        }

        guard let presentable = SKGraphiteMutableTextureState.vulkan(
            Self.vkImageLayoutPresentSrcKHR,
            context.owner.queueFamilyIndex
        ) else {
            context.owner.instanceTable.pointee.vkDestroySurfaceKHR?(context.owner.instance, vkSurface, nil)
            throw .skiaContextCreationFailed
        }

        var acquired: [VkSemaphore] = []
        acquired.reserveCapacity(Self.framesInFlight)
        do {
            for _ in 0..<Self.framesInFlight {
                acquired.append(try Self.createSemaphore(in: context.owner))
            }
        } catch {
            for sem in acquired {
                context.owner.deviceTable.pointee.vkDestroySemaphore?(context.owner.device, sem, nil)
            }
            context.owner.instanceTable.pointee.vkDestroySurfaceKHR?(context.owner.instance, vkSurface, nil)
            throw error
        }

        self.surface = vkSurface
        self.acquiredSemaphores = acquired
        self.slots = (0..<Self.framesInFlight).map { _ in FrameSlot() }
        self.presentableState = presentable
    }

    public mutating func markNeedsRecreate() {
        needsRecreate = true
    }

    /// Acquires a swapchain image, renders via `draw`, submits Graphite work, and presents.
    ///
    /// - Parameters:
    ///   - context: Shared `VulkanContext`.
    ///   - desiredExtent: Current physical pixel size of the window.
    ///   - beforePresent: Hook invoked right before `vkQueuePresentKHR` (e.g., `xdg_surface.ack_configure` + `wl_surface.frame`).
    ///   - draw: User draw callback receiving the Skia canvas targeting the swapchain image.
    @discardableResult
    public mutating func renderFrame(
        context: inout VulkanContext,
        desiredExtent: SurfaceSize,
        beforePresent: () -> Void,
        draw: (borrowing SKCanvas) -> Void
    ) throws(VulkanError) -> Bool {
        guard desiredExtent.width > 0, desiredExtent.height > 0 else { return false }

        if swapchain == nil || needsRecreate || extent != desiredExtent {
            try recreate(context: &context, desiredExtent: desiredExtent)
        }
        guard let swapchain else { return false }

        let slotIndex = frameCounter % Self.framesInFlight
        let slot = slots[slotIndex]
        while slot.inFlight {
            context.graphiteContext.checkAsyncWorkCompletion()
            if slot.inFlight {
                usleep(200)
            }
        }

        guard let acquireNext = context.owner.deviceTable.pointee.vkAcquireNextImageKHR else {
            throw .missingProc("vkAcquireNextImageKHR")
        }

        let acquiredSem = acquiredSemaphores[slotIndex]
        var imageIndex: UInt32 = 0
        let acquireResult = acquireNext(
            context.owner.device,
            swapchain,
            UInt64.max,
            acquiredSem,
            nil,
            &imageIndex
        )
        if acquireResult == VK_ERROR_OUT_OF_DATE_KHR {
            needsRecreate = true
            return false
        }
        guard acquireResult == VK_SUCCESS || acquireResult == VK_SUBOPTIMAL_KHR else {
            throw .vulkanCallFailed(call: "vkAcquireNextImageKHR", result: acquireResult)
        }
        if acquireResult == VK_SUBOPTIMAL_KHR {
            needsRecreate = true
        }

        let image = images[Int(imageIndex)]
        let renderFinishedSem = renderFinishedSemaphores[Int(imageIndex)]

        let textureInfo = SKGraphiteVkTextureInfo(
            fSampleCount: 1,
            fMipmapped: false,
            fFlags: 0,
            fFormat: Int32(format.rawValue),
            fImageTiling: Int32(VK_IMAGE_TILING_OPTIMAL.rawValue),
            fImageUsageFlags: usage,
            fSharingMode: Int32(VK_SHARING_MODE_EXCLUSIVE.rawValue),
            fAspectMask: VK_IMAGE_ASPECT_COLOR_BIT.rawValue
        )

        guard
            let backendTexture = SKGraphiteBackendTexture.vulkan(
                extent.width,
                extent.height,
                textureInfo,
                Self.vkImageLayoutUndefined,
                context.owner.queueFamilyIndex,
                image
            ),
            var skSurface = SKSurface.wrapBackendTexture(
                &context.graphiteRecorder,
                backendTexture,
                colorType
            )
        else {
            throw .skiaSurfaceWrapFailed
        }

        draw(skSurface.canvas)

        guard let recording = context.graphiteRecorder.snap() else {
            throw .skiaRecordingEmpty
        }

        guard
            let waitSem = SKGraphiteBackendSemaphore.vulkan(UInt64(UInt(bitPattern: acquiredSem))),
            let signalSem = SKGraphiteBackendSemaphore.vulkan(UInt64(UInt(bitPattern: renderFinishedSem)))
        else {
            throw .skiaContextCreationFailed
        }

        slot.inFlight = true
        let status = context.graphiteContext.insertRecording(
            recording,
            options: SKGraphiteInsertOptions(
                targetSurface: skSurface,
                targetTextureState: presentableState,
                waitSemaphores: [waitSem],
                signalSemaphores: [signalSem],
                finished: { _ in
                    slot.inFlight = false
                }
            )
        )
        guard status == .success else {
            slot.inFlight = false
            throw .skiaInsertFailed(status)
        }
        _ = context.graphiteContext.submit()

        beforePresent()

        guard let queuePresent = context.owner.deviceTable.pointee.vkQueuePresentKHR else {
            throw .missingProc("vkQueuePresentKHR")
        }

        var waitSemaphoreOpt: VkSemaphore? = renderFinishedSem
        var swapchainOpt: VkSwapchainKHR? = swapchain
        let presentResult: VkResult = withUnsafePointer(to: &waitSemaphoreOpt) { waitPtr in
            withUnsafePointer(to: &swapchainOpt) { scPtr in
                withUnsafePointer(to: &imageIndex) { idxPtr in
                    var presentInfo = VkPresentInfoKHR()
                    presentInfo.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR
                    presentInfo.waitSemaphoreCount = 1
                    presentInfo.pWaitSemaphores = waitPtr
                    presentInfo.swapchainCount = 1
                    presentInfo.pSwapchains = scPtr
                    presentInfo.pImageIndices = idxPtr
                    return queuePresent(context.owner.queue, &presentInfo)
                }
            }
        }

        frameCounter &+= 1
        if presentResult == VK_ERROR_OUT_OF_DATE_KHR || presentResult == VK_SUBOPTIMAL_KHR {
            needsRecreate = true
        } else if presentResult != VK_SUCCESS {
            throw .vulkanCallFailed(call: "vkQueuePresentKHR", result: presentResult)
        }

        return true
    }

    /// Deterministically destroys swapchain, semaphores, and `VkSurfaceKHR` before `VulkanContext` dies.
    public consuming func destroy(in context: inout VulkanContext) {
        context.finishGPUWork()
        destroyImageResources(in: context.owner)
        if let swapchain {
            context.owner.deviceTable.pointee.vkDestroySwapchainKHR?(context.owner.device, swapchain, nil)
        }
        for sem in acquiredSemaphores {
            context.owner.deviceTable.pointee.vkDestroySemaphore?(context.owner.device, sem, nil)
        }
        context.owner.instanceTable.pointee.vkDestroySurfaceKHR?(context.owner.instance, surface, nil)
        destroyed = true
    }

    deinit {
        assert(destroyed, "VulkanSwapchain must be explicitly destroyed via destroy(in:) before VulkanContext deinits")
    }

    private mutating func recreate(
        context: inout VulkanContext,
        desiredExtent: SurfaceSize
    ) throws(VulkanError) {
        context.finishGPUWork()

        guard
            let getCaps = context.owner.instanceTable.pointee.vkGetPhysicalDeviceSurfaceCapabilitiesKHR,
            let getFormats = context.owner.instanceTable.pointee.vkGetPhysicalDeviceSurfaceFormatsKHR,
            let createSwapchain = context.owner.deviceTable.pointee.vkCreateSwapchainKHR,
            let getSwapchainImages = context.owner.deviceTable.pointee.vkGetSwapchainImagesKHR
        else {
            throw .missingProc("Swapchain KHR procs")
        }

        var caps = VkSurfaceCapabilitiesKHR()
        let capsResult = getCaps(context.owner.physicalDevice, surface, &caps)
        guard capsResult == VK_SUCCESS else {
            throw .vulkanCallFailed(call: "vkGetPhysicalDeviceSurfaceCapabilitiesKHR", result: capsResult)
        }

        var formatCount: UInt32 = 0
        _ = getFormats(context.owner.physicalDevice, surface, &formatCount, nil)
        guard formatCount > 0 else {
            throw .noSupportedSwapchainFormat
        }
        var formats = Array(repeating: VkSurfaceFormatKHR(), count: Int(formatCount))
        _ = formats.withUnsafeMutableBufferPointer { buf in
            getFormats(context.owner.physicalDevice, surface, &formatCount, buf.baseAddress)
        }

        let preferred: [(VkFormat, SKColorType)] = [
            (VK_FORMAT_B8G8R8A8_UNORM, .bgra8888),
            (VK_FORMAT_R8G8B8A8_UNORM, .rgba8888),
            (VK_FORMAT_R8G8B8A8_SRGB, .srgba8888),
        ]
        var chosenFormat: VkSurfaceFormatKHR?
        var chosenColorType: SKColorType = .bgra8888
        pickFormat: for (vkFmt, skFmt) in preferred {
            for candidate in formats where candidate.format == vkFmt {
                chosenFormat = candidate
                chosenColorType = skFmt
                break pickFormat
            }
        }
        guard let chosen = chosenFormat else {
            throw .noSupportedSwapchainFormat
        }

        let clampedExtent: VkExtent2D
        if caps.currentExtent.width != UInt32.max && caps.currentExtent.height != UInt32.max {
            clampedExtent = caps.currentExtent
        } else {
            let w = min(max(UInt32(desiredExtent.width), caps.minImageExtent.width), caps.maxImageExtent.width)
            let h = min(max(UInt32(desiredExtent.height), caps.minImageExtent.height), caps.maxImageExtent.height)
            clampedExtent = VkExtent2D(width: w, height: h)
        }
        guard clampedExtent.width > 0, clampedExtent.height > 0 else {
            return
        }

        var imageCount = caps.minImageCount + 1
        if caps.maxImageCount > 0 && imageCount > caps.maxImageCount {
            imageCount = caps.maxImageCount
        }

        let desiredUsage =
            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT.rawValue |
            VK_IMAGE_USAGE_TRANSFER_SRC_BIT.rawValue |
            VK_IMAGE_USAGE_TRANSFER_DST_BIT.rawValue |
            VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT.rawValue
        let usage = desiredUsage & caps.supportedUsageFlags

        let compositeAlpha: VkCompositeAlphaFlagBitsKHR =
            (caps.supportedCompositeAlpha & VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR.rawValue) != 0
            ? VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR
            : VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR

        let oldSwapchain = swapchain
        var createInfo = VkSwapchainCreateInfoKHR()
        createInfo.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR
        createInfo.surface = surface
        createInfo.minImageCount = imageCount
        createInfo.imageFormat = chosen.format
        createInfo.imageColorSpace = chosen.colorSpace
        createInfo.imageExtent = clampedExtent
        createInfo.imageArrayLayers = 1
        createInfo.imageUsage = usage
        createInfo.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE
        createInfo.preTransform = caps.currentTransform
        createInfo.compositeAlpha = compositeAlpha
        createInfo.presentMode = VK_PRESENT_MODE_FIFO_KHR
        createInfo.clipped = VK_TRUE
        createInfo.oldSwapchain = oldSwapchain

        var newSwapchain: VkSwapchainKHR?
        let createResult = createSwapchain(context.owner.device, &createInfo, nil, &newSwapchain)
        guard createResult == VK_SUCCESS, let newSwapchain else {
            throw .vulkanCallFailed(call: "vkCreateSwapchainKHR", result: createResult)
        }

        destroyImageResources(in: context.owner)
        if let oldSwapchain {
            context.owner.deviceTable.pointee.vkDestroySwapchainKHR?(context.owner.device, oldSwapchain, nil)
        }

        var actualImageCount: UInt32 = 0
        _ = getSwapchainImages(context.owner.device, newSwapchain, &actualImageCount, nil)
        var rawImages = Array<VkImage?>(repeating: nil, count: Int(actualImageCount))
        _ = rawImages.withUnsafeMutableBufferPointer { buf in
            getSwapchainImages(context.owner.device, newSwapchain, &actualImageCount, buf.baseAddress)
        }

        let newImages = rawImages.compactMap { $0 }
        var newSemaphores: [VkSemaphore] = []
        newSemaphores.reserveCapacity(newImages.count)
        for _ in 0..<newImages.count {
            newSemaphores.append(try Self.createSemaphore(in: context.owner))
        }

        self.swapchain = newSwapchain
        self.images = newImages
        self.renderFinishedSemaphores = newSemaphores
        self.format = chosen.format
        self.colorType = chosenColorType
        self.usage = usage
        self.extent = SurfaceSize(width: Int32(clampedExtent.width), height: Int32(clampedExtent.height))
        self.needsRecreate = false
    }

    private mutating func destroyImageResources(in owner: borrowing VulkanDeviceOwner) {
        for sem in renderFinishedSemaphores {
            owner.deviceTable.pointee.vkDestroySemaphore?(owner.device, sem, nil)
        }
        renderFinishedSemaphores.removeAll(keepingCapacity: true)
        images.removeAll(keepingCapacity: true)
    }

    private static func createSemaphore(in owner: borrowing VulkanDeviceOwner) throws(VulkanError) -> VkSemaphore {
        guard let createSem = owner.deviceTable.pointee.vkCreateSemaphore else {
            throw .missingProc("vkCreateSemaphore")
        }
        var info = VkSemaphoreCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO
        var sem: VkSemaphore?
        let result = createSem(owner.device, &info, nil, &sem)
        guard result == VK_SUCCESS, let sem else {
            throw .vulkanCallFailed(call: "vkCreateSemaphore", result: result)
        }
        return sem
    }
}
#endif
