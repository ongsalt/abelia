#if os(Linux)
import CVolk
import Glibc
import Skia

public enum VulkanError: Error, CustomStringConvertible {
    case volkInitFailed(VkResult)
    case vulkanCallFailed(call: String, result: VkResult)
    case missingProc(String)
    case noSuitableDevice
    case noSupportedSwapchainFormat
    case skiaContextCreationFailed
    case skiaRecorderCreationFailed
    case skiaSurfaceWrapFailed
    case skiaRecordingEmpty
    case skiaInsertFailed(SKGraphiteInsertStatus)

    public var description: String {
        switch self {
        case .volkInitFailed(let r):
            return "volkInitialize failed (\(r.rawValue))"
        case .vulkanCallFailed(let call, let r):
            return "\(call) failed (\(r.rawValue))"
        case .missingProc(let name):
            return "Vulkan function pointer missing: \(name)"
        case .noSuitableDevice:
            return "No suitable Vulkan physical device found for Wayland presentation"
        case .noSupportedSwapchainFormat:
            return "No supported 8-bit RGBA/BGRA swapchain format"
        case .skiaContextCreationFailed:
            return "SKGraphiteContext.vulkan rejected the Vulkan device"
        case .skiaRecorderCreationFailed:
            return "SKGraphiteContext.makeRecorder failed"
        case .skiaSurfaceWrapFailed:
            return "SKSurface.wrapBackendTexture failed"
        case .skiaRecordingEmpty:
            return "SKGraphiteRecorder.snap returned nil"
        case .skiaInsertFailed(let status):
            return "SKGraphiteContext.insertRecording failed (\(status))"
        }
    }
}

/// Helper to pass `[String]` as `const char* const*` without leaking temporary C strings.
func withCStringArray<R, E: Error>(
    _ strings: [String],
    _ body: (UnsafeBufferPointer<UnsafePointer<CChar>?>) throws(E) -> R
) throws(E) -> R {
    let duplicated: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    defer {
        for ptr in duplicated {
            free(ptr)
        }
    }
    let constPtrs: [UnsafePointer<CChar>?] = duplicated.map { $0.map { UnsafePointer($0) } }
    return try constPtrs.withUnsafeBufferPointer(body)
}

func vkMakeApiVersion(_ variant: UInt32, _ major: UInt32, _ minor: UInt32, _ patch: UInt32) -> UInt32 {
    (variant << 29) | (major << 22) | (minor << 12) | patch
}

/// Low-level `~Copyable` Vulkan instance + logical device owner loaded via `volk`.
///
/// Separate from `VulkanContext` so Skia Graphite's `Context`/`Recorder` are guaranteed
/// to be destroyed *before* `vkDestroyDevice` / `vkDestroyInstance` run in `deinit`.
struct VulkanDeviceOwner: ~Copyable {
    let instance: VkInstance
    let instanceTable: UnsafeMutablePointer<VolkInstanceTable>
    let physicalDevice: VkPhysicalDevice
    let device: VkDevice
    let deviceTable: UnsafeMutablePointer<VolkDeviceTable>
    let queue: VkQueue
    let queueFamilyIndex: UInt32
    let deviceName: String
    let apiVersion: UInt32

    init(waylandDisplay: OpaquePointer, enableValidation: Bool) throws(VulkanError) {
        let initResult = volkInitialize()
        guard initResult == VK_SUCCESS else {
            throw .volkInitFailed(initResult)
        }

        let apiVersion = vkMakeApiVersion(0, 1, 1, 0)

        let extensions = [
            "VK_KHR_surface",
            "VK_KHR_wayland_surface",
        ]
        var layers: [String] = []
        if enableValidation && Self.hasInstanceLayer("VK_LAYER_KHRONOS_validation") {
            layers.append("VK_LAYER_KHRONOS_validation")
        }

        var instance: VkInstance?
        let createInstanceResult: VkResult = "Abelia".withCString { appName in
            withCStringArray(extensions) { extBuf in
                withCStringArray(layers) { layerBuf in
                    var appInfo = VkApplicationInfo()
                    appInfo.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO
                    appInfo.pApplicationName = appName
                    appInfo.apiVersion = apiVersion

                    return withUnsafePointer(to: appInfo) { appInfoPtr in
                        var info = VkInstanceCreateInfo()
                        info.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO
                        info.pApplicationInfo = appInfoPtr
                        info.enabledExtensionCount = UInt32(extBuf.count)
                        info.ppEnabledExtensionNames = extBuf.baseAddress
                        info.enabledLayerCount = UInt32(layerBuf.count)
                        info.ppEnabledLayerNames = layerBuf.baseAddress
                        return abelia_volk_create_instance(&info, nil, &instance)
                    }
                }
            }
        }
        guard createInstanceResult == VK_SUCCESS, let instance else {
            throw .vulkanCallFailed(call: "vkCreateInstance", result: createInstanceResult)
        }

        let instanceTable = calloc(1, MemoryLayout<VolkInstanceTable>.size)!
            .assumingMemoryBound(to: VolkInstanceTable.self)
        volkLoadInstanceTable(instanceTable, instance)

        guard
            let enumPhys = instanceTable.pointee.vkEnumeratePhysicalDevices,
            let getProps = instanceTable.pointee.vkGetPhysicalDeviceProperties,
            let getQueues = instanceTable.pointee.vkGetPhysicalDeviceQueueFamilyProperties,
            let getWaylandSupport = instanceTable.pointee.vkGetPhysicalDeviceWaylandPresentationSupportKHR,
            let createDevice = instanceTable.pointee.vkCreateDevice,
            let destroyInstance = instanceTable.pointee.vkDestroyInstance
        else {
            instanceTable.pointee.vkDestroyInstance?(instance, nil)
            free(instanceTable)
            throw .missingProc("VolkInstanceTable core/Wayland procs")
        }

        // Enumerate physical devices and prefer hardware GPUs over CPU (Lavapipe).
        var deviceCount: UInt32 = 0
        _ = enumPhys(instance, &deviceCount, nil)
        guard deviceCount > 0 else {
            destroyInstance(instance, nil)
            free(instanceTable)
            throw .noSuitableDevice
        }
        var physicalDevices = Array<VkPhysicalDevice?>(repeating: nil, count: Int(deviceCount))
        _ = physicalDevices.withUnsafeMutableBufferPointer { buf in
            enumPhys(instance, &deviceCount, buf.baseAddress)
        }

        var chosenPhys: VkPhysicalDevice?
        var chosenQueueFamily: UInt32 = 0
        var chosenName = "Unknown Vulkan Device"

        search: for pass in 0..<2 {
            for candidate in physicalDevices {
                guard let candidate else { continue }
                var props = VkPhysicalDeviceProperties()
                getProps(candidate, &props)

                let isCPU = props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU
                if (pass == 0) == isCPU { continue }
                if props.apiVersion < apiVersion { continue }

                var queueCount: UInt32 = 0
                getQueues(candidate, &queueCount, nil)
                var queueProps = Array(repeating: VkQueueFamilyProperties(), count: Int(queueCount))
                queueProps.withUnsafeMutableBufferPointer { buf in
                    getQueues(candidate, &queueCount, buf.baseAddress)
                }

                for q in 0..<queueCount {
                    let hasGraphics = (queueProps[Int(q)].queueFlags & VK_QUEUE_GRAPHICS_BIT.rawValue) != 0
                    let canPresent = getWaylandSupport(candidate, q, waylandDisplay) == VK_TRUE
                    if hasGraphics && canPresent {
                        chosenPhys = candidate
                        chosenQueueFamily = q
                        chosenName = withUnsafeBytes(of: props.deviceName) { raw in
                            let ptr = raw.bindMemory(to: CChar.self).baseAddress!
                            return String(cString: ptr)
                        }
                        break search
                    }
                }
            }
        }

        guard let physicalDevice = chosenPhys else {
            destroyInstance(instance, nil)
            free(instanceTable)
            throw .noSuitableDevice
        }

        var device: VkDevice?
        var priority: Float = 1.0
        var deviceExtensions = ["VK_KHR_swapchain"]
        if Self.hasDeviceExtension(
            physicalDevice,
            instanceTable: instanceTable,
            name: "VK_KHR_driver_properties"
        ) {
            deviceExtensions.append("VK_KHR_driver_properties")
        }
        let createDeviceResult: VkResult = withCStringArray(deviceExtensions) { extBuf in
            withUnsafePointer(to: &priority) { priorityPtr in
                var queueInfo = VkDeviceQueueCreateInfo()
                queueInfo.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
                queueInfo.queueFamilyIndex = chosenQueueFamily
                queueInfo.queueCount = 1
                queueInfo.pQueuePriorities = priorityPtr

                return withUnsafePointer(to: queueInfo) { queueInfoPtr in
                    var devInfo = VkDeviceCreateInfo()
                    devInfo.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
                    devInfo.queueCreateInfoCount = 1
                    devInfo.pQueueCreateInfos = queueInfoPtr
                    devInfo.enabledExtensionCount = UInt32(extBuf.count)
                    devInfo.ppEnabledExtensionNames = extBuf.baseAddress
                    return createDevice(physicalDevice, &devInfo, nil, &device)
                }
            }
        }
        guard createDeviceResult == VK_SUCCESS, let device else {
            destroyInstance(instance, nil)
            free(instanceTable)
            throw .vulkanCallFailed(call: "vkCreateDevice", result: createDeviceResult)
        }

        let deviceTable = calloc(1, MemoryLayout<VolkDeviceTable>.size)!
            .assumingMemoryBound(to: VolkDeviceTable.self)
        volkLoadDeviceTable(deviceTable, device)

        guard let getQueue = deviceTable.pointee.vkGetDeviceQueue else {
            deviceTable.pointee.vkDestroyDevice?(device, nil)
            free(deviceTable)
            destroyInstance(instance, nil)
            free(instanceTable)
            throw .missingProc("vkGetDeviceQueue")
        }
        var queue: VkQueue?
        getQueue(device, chosenQueueFamily, 0, &queue)
        guard let queue else {
            deviceTable.pointee.vkDestroyDevice?(device, nil)
            free(deviceTable)
            destroyInstance(instance, nil)
            free(instanceTable)
            throw .missingProc("vkGetDeviceQueue returned nil")
        }

        self.instance = instance
        self.instanceTable = instanceTable
        self.physicalDevice = physicalDevice
        self.device = device
        self.deviceTable = deviceTable
        self.queue = queue
        self.queueFamilyIndex = chosenQueueFamily
        self.deviceName = chosenName
        self.apiVersion = apiVersion
    }

    func waitIdle() {
        _ = deviceTable.pointee.vkDeviceWaitIdle?(device)
    }

    deinit {
        _ = deviceTable.pointee.vkDeviceWaitIdle?(device)
        deviceTable.pointee.vkDestroyDevice?(device, nil)
        free(deviceTable)
        instanceTable.pointee.vkDestroyInstance?(instance, nil)
        free(instanceTable)
    }

    private static func hasInstanceLayer(_ target: String) -> Bool {
        var count: UInt32 = 0
        guard abelia_volk_enumerate_instance_layer_properties(&count, nil) == VK_SUCCESS, count > 0 else {
            return false
        }
        var layers = Array(repeating: VkLayerProperties(), count: Int(count))
        guard layers.withUnsafeMutableBufferPointer({ buf in
            abelia_volk_enumerate_instance_layer_properties(&count, buf.baseAddress)
        }) == VK_SUCCESS else {
            return false
        }
        return layers.contains { layer in
            withUnsafeBytes(of: layer.layerName) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!) == target
            }
        }
    }

    private static func hasDeviceExtension(
        _ physicalDevice: VkPhysicalDevice,
        instanceTable: UnsafeMutablePointer<VolkInstanceTable>,
        name target: String
    ) -> Bool {
        guard let enumExts = instanceTable.pointee.vkEnumerateDeviceExtensionProperties else {
            return false
        }
        var count: UInt32 = 0
        guard enumExts(physicalDevice, nil, &count, nil) == VK_SUCCESS, count > 0 else {
            return false
        }
        var exts = Array(repeating: VkExtensionProperties(), count: Int(count))
        guard exts.withUnsafeMutableBufferPointer({ buf in
            enumExts(physicalDevice, nil, &count, buf.baseAddress)
        }) == VK_SUCCESS else {
            return false
        }
        return exts.contains { ext in
            withUnsafeBytes(of: ext.extensionName) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!) == target
            }
        }
    }
}

/// Shared Vulkan + Skia Graphite GPU context (`~Copyable` RAII).
///
/// Guarantees teardown order:
/// 1. Drain Graphite GPU work
/// 2. Destroy `SKGraphiteRecorder` and `SKGraphiteContext`
/// 3. `vkDeviceWaitIdle` -> `vkDestroyDevice` -> `vkDestroyInstance`
public struct VulkanContext: ~Copyable {
    var owner: VulkanDeviceOwner
    var graphiteContext: SKGraphiteContext
    var graphiteRecorder: SKGraphiteRecorder

    public var deviceName: String { owner.deviceName }
    public var queueFamilyIndex: UInt32 { owner.queueFamilyIndex }

    public init(waylandDisplay: OpaquePointer, enableValidation: Bool = false) throws(VulkanError) {
        let owner = try VulkanDeviceOwner(
            waylandDisplay: waylandDisplay,
            enableValidation: enableValidation
        )

        guard let getInstanceProcAddr = abelia_volk_get_instance_proc_addr() else {
            throw .missingProc("vkGetInstanceProcAddr")
        }
        guard let getDeviceProcAddr = owner.instanceTable.pointee.vkGetDeviceProcAddr else {
            throw .missingProc("vkGetDeviceProcAddr")
        }

        let backend = SKGraphiteVulkanBackend(
            instance: owner.instance,
            physicalDevice: owner.physicalDevice,
            device: owner.device,
            queue: owner.queue,
            graphicsQueueIndex: owner.queueFamilyIndex,
            maxAPIVersion: owner.apiVersion,
            getInstanceProcAddr: getInstanceProcAddr,
            getDeviceProcAddr: getDeviceProcAddr
        )

        guard var context = SKGraphiteContext.vulkan(backend) else {
            throw .skiaContextCreationFailed
        }
        guard let recorder = context.makeRecorder() else {
            throw .skiaRecorderCreationFailed
        }

        self.owner = owner
        self.graphiteContext = consume context
        self.graphiteRecorder = consume recorder
    }

    /// Blocks until every submitted Graphite recording and device queue op has completed.
    public mutating func finishGPUWork() {
        var sync = SKGraphiteSubmitInfo()
        sync.fSync = true
        _ = graphiteContext.submit(sync)
        graphiteContext.checkAsyncWorkCompletion()
        owner.waitIdle()
    }

    deinit {
        var ctx = consume graphiteContext
        var sync = SKGraphiteSubmitInfo()
        sync.fSync = true
        _ = ctx.submit(sync)
        ctx.checkAsyncWorkCompletion()
        // Drop Skia Graphite objects BEFORE `owner.deinit` destroys VkDevice/VkInstance.
        _ = consume graphiteRecorder
        _ = consume ctx
        owner.waitIdle()
    }
}
#endif
