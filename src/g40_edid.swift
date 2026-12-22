import AppKit
import CoreGraphics
import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOAVServiceCopyEDID")
private func IOAVServiceCopyEDID(_ service: CFTypeRef, _ edid: UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn

@_silgen_name("IOAVServiceSetVirtualEDIDMode")
private func IOAVServiceSetVirtualEDIDMode(_ service: CFTypeRef, _ mode: UInt32, _ data: CFData?) -> IOReturn

// Dutzo G40-IP120QL EDID header signature: Vendor 0x0e66 (BE), Product 0x0120 (LE)
private let targetSignature: [UInt8] = [0x0E, 0x66, 0x20, 0x01]
private let targetVendorID: UInt32 = 0x0E66
private let targetModelID: UInt32 = 0x0120

private func matchesMonitor(_ edid: Data) -> Bool {
    guard edid.count >= 12 else { return false }
    return Array(edid[8..<12]) == targetSignature
}

private func loadValidatedEDID(at path: String) -> Data {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        fputs("error: failed to read EDID file at \(path)\n", stderr)
        exit(1)
    }
    guard data.count == 384, matchesMonitor(data) else {
        fputs("error: \(path) is not a valid 384-byte Dutzo G40-IP120QL EDID\n", stderr)
        exit(1)
    }
    return data
}

private struct ExternalDisplayService {
    let path: String
    let avService: CFTypeRef
    let currentEDID: Data
}

private func findTargetServices() -> [ExternalDisplayService] {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else {
        return []
    }
    defer { IOObjectRelease(iter) }

    var matches: [ExternalDisplayService] = []
    var service = IOIteratorNext(iter)
    while service != 0 {
        defer {
            IOObjectRelease(service)
            service = IOIteratorNext(iter)
        }
        let location = IORegistryEntryCreateCFProperty(service, "Location" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        guard location == "External",
              let av = IOAVServiceCreateWithService(kCFAllocatorDefault, service)?.takeRetainedValue()
        else { continue }

        var edidRef: Unmanaged<CFData>?
        guard IOAVServiceCopyEDID(av, &edidRef) == kIOReturnSuccess,
              let edid = edidRef?.takeRetainedValue() as Data?,
              matchesMonitor(edid)
        else { continue }

        // A proxy can be recreated during mode changes. Track its location instead of its object ID.
        guard let path = IORegistryEntryCopyPath(service, kIOServicePlane)?.takeRetainedValue() else { continue }
        matches.append(ExternalDisplayService(path: path as String, avService: av, currentEDID: edid))
    }
    return matches
}

private func log(_ message: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(message)")
    fflush(stdout)
}

private final class PatchSession {
    private var handled = Set<String>()
    private var missingSince: [String: TimeInterval] = [:]

    func handle(_ path: String, apply: () -> Bool) -> Bool {
        guard !handled.contains(path) else { return true }
        guard apply() else { return false }
        handled.insert(path)
        return true
    }

    // Require two observations separated by at least two seconds before rearming.
    func observe(_ connected: Set<String>, now: TimeInterval) -> Bool {
        for path in handled {
            if connected.contains(path) {
                missingSince[path] = nil
            } else if let start = missingSince[path] {
                if now - start >= 2 {
                    handled.remove(path)
                    missingSince[path] = nil
                }
            } else {
                missingSince[path] = now
            }
        }
        return !missingSince.isEmpty
    }
}

@discardableResult
private func applyIfNeeded(targetEDID: Data, services: [ExternalDisplayService] = findTargetServices(),
                           session: PatchSession = PatchSession()) -> Bool {
    guard !services.isEmpty else {
        log("G40-IP120QL not connected")
        return true
    }

    var allOk = true
    for item in services {
        let ok = session.handle(item.path) {
            if item.currentEDID == targetEDID {
                log("G40-IP120QL already using patched EDID")
                return true
            }
            let status = IOAVServiceSetVirtualEDIDMode(item.avService, 1, targetEDID as CFData)
            guard status == kIOReturnSuccess else {
                fputs(String(format: "error: IOAVServiceSetVirtualEDIDMode failed (0x%08x)\n", UInt32(bitPattern: status)), stderr)
                return false
            }
            log("Applied patched EDID to G40-IP120QL")
            return true
        }
        if !ok { allOk = false }
    }
    return allOk
}

private func resetEDID() -> Bool {
    let services = findTargetServices()
    guard !services.isEmpty else {
        log("G40-IP120QL not connected")
        return true
    }

    var allOk = true
    for item in services {
        let status = IOAVServiceSetVirtualEDIDMode(item.avService, 0, nil)
        if status == kIOReturnSuccess {
            log("Reset G40-IP120QL to factory EDID")
        } else {
            fputs(String(format: "error: reset failed (0x%08x)\n", UInt32(bitPattern: status)), stderr)
            allOk = false
        }
    }
    return allOk
}

private func printStatus(expectedEDID: Data?) {
    let services = findTargetServices()
    if services.isEmpty {
        print("G40-IP120QL: not connected")
    } else {
        for (idx, item) in services.enumerated() {
            let wCm = item.currentEDID[21]
            let hCm = item.currentEDID[22]
            let state: String
            if let expected = expectedEDID {
                state = (item.currentEDID == expected) ? "patched" : "factory/other"
            } else {
                state = (wCm == 93 && hCm == 39) ? "patched" : "factory"
            }
            print("G40-IP120QL[\(idx)]: EDID=\(state) (size=\(wCm)x\(hCm)cm)")
        }
    }

    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    if CGGetOnlineDisplayList(16, &displays, &count) == .success {
        for d in displays.prefix(Int(count)) where CGDisplayVendorNumber(d) == targetVendorID && CGDisplayModelNumber(d) == targetModelID {
            if let mode = CGDisplayCopyDisplayMode(d) {
                let kind = (mode.pixelWidth > mode.width) ? "HiDPI" : "LoDPI"
                let hz = Int(mode.refreshRate.rounded())
                print("Active mode: \(mode.width)x\(mode.height) (\(mode.pixelWidth)x\(mode.pixelHeight) \(kind)) @\(hz)Hz")
            }
        }
    }
}

private final class DisplayWatcher {
    private let targetEDID: Data
    private let session = PatchSession()
    private var pendingCheck: DispatchWorkItem?
    private var notifyPort: IONotificationPortRef?
    private var matchedIter: io_iterator_t = 0

    init(targetEDID: Data) {
        self.targetEDID = targetEDID
    }

    private func checkDisplays() {
        let services = findTargetServices()
        if session.observe(Set(services.map(\.path)), now: ProcessInfo.processInfo.systemUptime) {
            scheduleCheck(reason: "confirm disconnect", delay: 2)
        }
        applyIfNeeded(targetEDID: targetEDID, services: services, session: session)
    }

    func scheduleCheck(reason: String, delay: TimeInterval = 1.0) {
        pendingCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            log("Checking display (\(reason))")
            self.checkDisplays()
        }
        pendingCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func registerIOKitNotification(context: UnsafeMutableRawPointer) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            IONotificationPortGetRunLoopSource(port).takeUnretainedValue(),
            .defaultMode
        )

        let callback: IOServiceMatchingCallback = { refCon, iter in
            var service = IOIteratorNext(iter)
            while service != 0 {
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            guard let refCon else { return }
            let watcher = Unmanaged<DisplayWatcher>.fromOpaque(refCon).takeUnretainedValue()
            watcher.scheduleCheck(reason: "IOKit DCPAVServiceProxy matched", delay: 1.5)
        }

        let kr = IOServiceAddMatchingNotification(
            port,
            kIOMatchedNotification,
            IOServiceMatching("DCPAVServiceProxy"),
            callback,
            context,
            &matchedIter
        )
        if kr == KERN_SUCCESS {
            // Drain initial iterator to arm future hotplug notifications.
            var service = IOIteratorNext(matchedIter)
            while service != 0 {
                IOObjectRelease(service)
                service = IOIteratorNext(matchedIter)
            }
        }
    }

    func start() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        checkDisplays()

        let context = Unmanaged.passUnretained(self).toOpaque()
        registerIOKitNotification(context: context)

        CGDisplayRegisterReconfigurationCallback({ _, flags, userInfo in
            guard let userInfo else { return }
            // Wait for post-reconfiguration notifications rather than beginConfigurationFlag.
            if flags.contains(.beginConfigurationFlag) { return }
            let watcher = Unmanaged<DisplayWatcher>.fromOpaque(userInfo).takeUnretainedValue()
            DispatchQueue.main.async { watcher.scheduleCheck(reason: "display reconfiguration") }
        }, context)

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleCheck(reason: "screens did wake", delay: 1.5)
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleCheck(reason: "system did wake", delay: 2.0)
        }

        log("Watching for G40-IP120QL display changes")
        app.run()
        exit(0)
    }
}

private func printUsage() {
    print("""
    Usage:
      g40-edid apply <patched_edid.bin>
      g40-edid watch <patched_edid.bin>
      g40-edid reset
      g40-edid status [patched_edid.bin]
    """)
}

#if PATCH_SESSION_TEST
private let session = PatchSession()
private var writes = 0
private func check(_ port: String) {
    precondition(session.handle(port) { writes += 1; return true })
}
precondition(!session.handle("A") { false })
check("A")
check("A")
precondition(writes == 1)
precondition(session.observe([], now: 0))
precondition(!session.observe(["A"], now: 1))
check("A")
precondition(writes == 1)
check("B")
precondition(session.observe(["B"], now: 2))
precondition(session.observe(["B"], now: 3))
precondition(!session.observe(["B"], now: 4))
check("A")
check("B")
precondition(writes == 3)
print("Patch session checks: OK")
#else
let args = CommandLine.arguments
guard args.count >= 2 else {
    printUsage()
    exit(1)
}

switch args[1] {
case "apply":
    guard args.count >= 3 else { printUsage(); exit(1) }
    let edid = loadValidatedEDID(at: args[2])
    exit(applyIfNeeded(targetEDID: edid) ? 0 : 2)
case "watch":
    guard args.count >= 3 else { printUsage(); exit(1) }
    let edid = loadValidatedEDID(at: args[2])
    DisplayWatcher(targetEDID: edid).start()
case "reset":
    exit(resetEDID() ? 0 : 2)
case "status":
    let expected = (args.count >= 3) ? loadValidatedEDID(at: args[2]) : nil
    printStatus(expectedEDID: expected)
case "-h", "--help", "help":
    printUsage()
default:
    fputs("error: unknown command '\(args[1])'\n", stderr)
    printUsage()
    exit(1)
}
#endif
