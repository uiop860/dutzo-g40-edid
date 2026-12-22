import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOAVServiceCopyEDID")
private func IOAVServiceCopyEDID(_ service: CFTypeRef, _ edid: UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn

@_silgen_name("IOAVServiceSetVirtualEDIDMode")
private func IOAVServiceSetVirtualEDIDMode(_ service: CFTypeRef, _ mode: UInt32, _ data: CFData?) -> IOReturn

@_silgen_name("IOAVServiceWriteI2C")
private func IOAVServiceWriteI2C(
    _ service: CFTypeRef,
    _ chipAddress: UInt32,
    _ dataAddress: UInt32,
    _ inputBuffer: UnsafeMutableRawPointer,
    _ inputBufferSize: UInt32
) -> IOReturn

@_silgen_name("IOAVServiceReadI2C")
private func IOAVServiceReadI2C(
    _ service: CFTypeRef,
    _ chipAddress: UInt32,
    _ dataAddress: UInt32,
    _ outputBuffer: UnsafeMutableRawPointer,
    _ outputBufferSize: UInt32
) -> IOReturn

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
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let ts = formatter.string(from: Date())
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
            if let b = DDCBrightness.read(service: item.avService) {
                print("Brightness[\(idx)]: \(b.current)/\(b.max)")
            } else {
                print("Brightness[\(idx)]: unavailable (DDC/CI read failed)")
            }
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
    print("Accessibility (brightness keys): \(AXIsProcessTrusted() ? "granted" : "not granted")")
}

// MARK: - DDC/CI Brightness Control

private enum DDCBrightness {
    private static let chipAddress: UInt32 = 0x37
    private static let dataAddress: UInt32 = 0x51
    private static let vcpBrightness: UInt8 = 0x10

    static func read(service: CFTypeRef) -> (current: Int, max: Int)? {
        var req: [UInt8] = [
            0x82, 0x01, vcpBrightness,
            0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ vcpBrightness,
        ]
        var resp = [UInt8](repeating: 0, count: 12)

        for _ in 0..<3 {
            let w = IOAVServiceWriteI2C(service, chipAddress, dataAddress, &req, UInt32(req.count))
            if w != kIOReturnSuccess {
                usleep(20_000)
                continue
            }
            usleep(40_000)
            let r = IOAVServiceReadI2C(service, chipAddress, 0x00, &resp, UInt32(resp.count))
            if r == kIOReturnSuccess && resp[2] == 0x02 && resp[3] == 0x00 && resp[4] == vcpBrightness {
                let maxVal = Int((UInt16(resp[6]) << 8) | UInt16(resp[7]))
                let curVal = Int((UInt16(resp[8]) << 8) | UInt16(resp[9]))
                if maxVal > 0 {
                    return (current: min(curVal, maxVal), max: maxVal)
                }
            }
            usleep(20_000)
        }
        return nil
    }

    @discardableResult
    static func write(service: CFTypeRef, value: Int, max maxVal: Int = 100) -> Bool {
        let clamped = max(0, min(value, maxVal))
        let hi = UInt8((clamped >> 8) & 0xFF)
        let lo = UInt8(clamped & 0xFF)
        let checksum: UInt8 = 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ vcpBrightness ^ hi ^ lo
        var packet: [UInt8] = [0x84, 0x03, vcpBrightness, hi, lo, checksum]

        for _ in 0..<2 {
            let w = IOAVServiceWriteI2C(service, chipAddress, dataAddress, &packet, UInt32(packet.count))
            if w == kIOReturnSuccess {
                return true
            }
            usleep(20_000)
        }
        return false
    }
}

private func handleBrightnessCLI(arg: String?) -> Bool {
    let services = findTargetServices()
    guard !services.isEmpty else {
        fputs("error: G40-IP120QL not connected\n", stderr)
        return false
    }

    guard let arg else {
        var allOk = true
        for (idx, item) in services.enumerated() {
            if let b = DDCBrightness.read(service: item.avService) {
                if services.count == 1 {
                    print("\(b.current)/\(b.max)")
                } else {
                    print("G40-IP120QL[\(idx)]: \(b.current)/\(b.max)")
                }
            } else {
                fputs("error: failed to read brightness via DDC/CI\n", stderr)
                allOk = false
            }
        }
        return allOk
    }

    let isRelative = arg.hasPrefix("+") || arg.hasPrefix("-")
    guard let parsed = Int(arg) else {
        fputs("error: invalid brightness value '\(arg)' (expected 0-100, +N, or -N)\n", stderr)
        return false
    }

    var allOk = true
    for item in services {
        let currentInfo = DDCBrightness.read(service: item.avService) ?? (current: 50, max: 100)
        let target = isRelative ? (currentInfo.current + parsed) : parsed
        let clamped = max(0, min(target, currentInfo.max))
        if DDCBrightness.write(service: item.avService, value: clamped, max: currentInfo.max) {
            print("\(clamped)/\(currentInfo.max)")
        } else {
            fputs("error: failed to set brightness via DDC/CI\n", stderr)
            allOk = false
        }
    }
    return allOk
}

// MARK: - Top-Right Liquid Glass Brightness HUD

private enum BrightnessSteps {
    static let count = 10

    static func next(from value: Int, direction: Int, fine: Bool, maximum: Int) -> Int {
        let step = fine ? 1 : 100 / count
        // Move to the next whole segment after a fine adjustment or manual change.
        let boundary = direction > 0 ? (value / step + 1) * step : ((value + step - 1) / step - 1) * step
        return min(maximum, max(0, boundary))
    }
}

private final class BrightnessMeter: NSView {
    var level: CGFloat = 0
    var hover: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.scaleBy(x: bounds.width / 308, y: bounds.height / 66)
        context.setFillColor(NSColor.white.cgColor)
        let radius = 6.5 + 1.5 * level
        context.fillEllipse(in: CGRect(x: 36 - radius, y: 33 - radius, width: radius * 2, height: radius * 2))
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(2.5)
        context.setLineCap(.round)
        for i in 0..<8 {
            let angle = CGFloat(i) * .pi / 4
            let length = 11.25 + 4 * level
            context.move(to: CGPoint(x: 36 + 11.25 * cos(angle), y: 33 + 11.25 * sin(angle)))
            context.addLine(to: CGPoint(x: 36 + length * cos(angle), y: 33 + length * sin(angle)))
            context.strokePath()
        }

        let track = CGRect(x: 62, y: 31, width: 214, height: 4)
        let edge = track.minX + track.width * level
        context.saveGState()
        context.addPath(CGPath(roundedRect: track, cornerWidth: 2, cornerHeight: 2, transform: nil))
        context.clip()
        context.setFillColor(NSColor.white.withAlphaComponent(0.13).cgColor)
        context.fill(track)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: track.minX, y: track.minY, width: edge - track.minX, height: track.height))
        for i in 1..<BrightnessSteps.count {
            let x = track.minX + (track.width + 1) * CGFloat(i) / CGFloat(BrightnessSteps.count) - 1
            context.clear(CGRect(x: x, y: track.minY, width: 1, height: track.height))
        }
        context.restoreGState()
        if hover > 0 {
            context.setFillColor(NSColor.white.withAlphaComponent(0.23 * hover).cgColor)
            context.fillEllipse(in: CGRect(x: edge - 8, y: 25, width: 16, height: 16))
        }
    }
}

private final class BrightnessPanel: NSPanel {
    // AppKit dims glass highlights on inactive panels. This undocumented
    // appearance hook keeps them visible without taking keyboard focus.
    @objc func hasKeyAppearance() -> Bool { true }
}

private final class BrightnessHUD {
    private var panel: NSPanel?
    private let meter = BrightnessMeter()
    private var pill: NSView!
    private var timer: Timer?
    private var lastPress: TimeInterval = 0
    private var lastFrame: TimeInterval = 0
    private var target: CGFloat = 0
    private var visibility: CGFloat = 0
    private let pillSize = NSSize(width: 308, height: 66)
    private let pad: CGFloat = 16

    func show(value: Int, max maxVal: Int, on screen: NSScreen?) {
        DispatchQueue.main.async { [weak self] in
            self?.present(value: value, max: maxVal, on: screen ?? NSScreen.main)
        }
    }

    private func makePillBackground(frame: NSRect) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .clear
            glass.appearance = NSAppearance(named: .aqua)
            glass.cornerRadius = frame.height / 2
            return glass
        }
        let visual = NSVisualEffectView(frame: frame)
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = frame.height / 2
        visual.layer?.masksToBounds = true
        return visual
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let winSize = NSSize(width: pillSize.width + pad * 2, height: pillSize.height + pad * 2)
        let p = BrightnessPanel(
            contentRect: NSRect(origin: .zero, size: winSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        let root = NSView(frame: NSRect(origin: .zero, size: winSize))
        let pillFrame = NSRect(x: pad, y: pad, width: pillSize.width, height: pillSize.height)
        let bg = makePillBackground(frame: pillFrame)
        pill = bg
        meter.frame = bg.bounds
        meter.autoresizingMask = [.width, .height]
        if #available(macOS 26.0, *), let glass = bg as? NSGlassEffectView {
            glass.contentView = meter
        } else {
            bg.addSubview(meter)
        }

        root.addSubview(bg)
        p.contentView = root
        self.panel = p
        return p
    }

    private func present(value: Int, max maxVal: Int, on screen: NSScreen?) {
        let p = ensurePanel()
        target = maxVal > 0 ? min(1, max(0, CGFloat(value) / CGFloat(maxVal))) : 0
        if let screen {
            let frame = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: frame.maxX - pillSize.width - 5 - pad,
                                     y: frame.maxY - pillSize.height - 14 - pad))
        }
        lastPress = ProcessInfo.processInfo.systemUptime
        guard timer == nil else { return }
        meter.level = target
        lastFrame = lastPress
        p.alphaValue = 0
        p.orderFrontRegardless()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            self?.animate()
        }
    }

    private func animate() {
        guard let panel else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = now - lastFrame
        lastFrame = now
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let mouse = panel.mouseLocationOutsideOfEventStream
        let hovering = pill.frame.contains(mouse)
        if hovering { lastPress = now }
        let hiding = now - lastPress > 1.1
        visibility = min(1, max(0, visibility + dt * (hiding ? -1 / 0.32 : 1 / 0.26)))
        if visibility == 0 {
            panel.orderOut(nil)
            timer?.invalidate()
            timer = nil
            meter.hover = 0
            return
        }

        let progress = 1 - pow(1 - visibility, 3)
        panel.alphaValue = visibility * visibility * (3 - 2 * visibility)
        let inset = reduced ? 0 : 0.5 * (1 - progress)
        let full = NSRect(origin: NSPoint(x: pad, y: pad), size: pillSize)
        pill.frame = full.insetBy(dx: 92 * inset, dy: 8 * inset)
        let oldLevel = meter.level
        let oldHover = meter.hover
        meter.level += (target - meter.level) * (reduced ? 1 : 1 - exp(-dt / 0.045))
        if abs(target - meter.level) < 0.001 { meter.level = target }
        meter.hover = min(1, max(0, oldHover + (hovering ? dt : -dt) / 0.15))
        if oldLevel != meter.level || oldHover != meter.hover || visibility < 1 {
            meter.needsDisplay = true
        }
    }
}

// MARK: - Brightness Key Interception

private final class BrightnessKeyController {
    private static let nxSysDefinedType: UInt32 = 14
    private static let auxControlSubtype: Int16 = 8
    private static let keyBrightnessUp: Int32 = 2
    private static let keyBrightnessDown: Int32 = 3

    private let ddcQueue = DispatchQueue(label: "com.oliverstaehr.dutzo-g40-edid.ddc")
    private let hud = BrightnessHUD()

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retryTimer: Timer?
    private var warnedAccessibility = false

    private var cachedBrightness: Int?
    private var appliedBrightness: Int?
    private var cachedMax: Int = 100
    private var lastReadTime: Date = .distantPast
    private var rampActive = false

    func start() {
        if installEventTap() {
            log("Brightness key control active (DDC/CI)")
            return
        }
        if !warnedAccessibility {
            warnedAccessibility = true
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            log("Brightness keys inactive: grant Accessibility permission to \(CommandLine.arguments[0]) in System Settings -> Privacy & Security -> Accessibility")
        }
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            if self.installEventTap() {
                timer.invalidate()
                self.retryTimer = nil
                log("Accessibility granted: brightness key control is now active")
            }
        }
    }

    func invalidateCache() {
        ddcQueue.async { [weak self] in
            self?.cachedBrightness = nil
            self?.appliedBrightness = nil
            self?.lastReadTime = .distantPast
        }
    }

    private func installEventTap() -> Bool {
        if eventTap != nil { return true }
        let mask: CGEventMask =
            (1 << Self.nxSysDefinedType)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let controller = Unmanaged<BrightnessKeyController>.fromOpaque(userInfo).takeUnretainedValue()
                return controller.handleEvent(type: type, event: event)
            },
            userInfo: refCon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
        return true
    }

    private func g40ScreenForKeyControl() -> NSScreen? {
        let screens = NSScreen.screens
        let g40Screens = screens.filter { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            let id = CGDirectDisplayID(num.uint32Value)
            return CGDisplayVendorNumber(id) == targetVendorID && CGDisplayModelNumber(id) == targetModelID
        }
        guard !g40Screens.isEmpty else { return nil }
        if screens.count == g40Screens.count {
            return g40Screens.first
        }
        let mouse = NSEvent.mouseLocation
        return g40Screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        var direction: Int = 0
        var isKeyDown = false

        if type.rawValue == Self.nxSysDefinedType,
           let nsEvent = NSEvent(cgEvent: event),
           nsEvent.subtype.rawValue == Self.auxControlSubtype
        {
            let data1 = nsEvent.data1
            let keyCode = Int32((data1 & 0xFFFF0000) >> 16)
            if keyCode == Self.keyBrightnessUp {
                direction = 1
            } else if keyCode == Self.keyBrightnessDown {
                direction = -1
            } else {
                return Unmanaged.passUnretained(event)
            }
            let keyFlags = data1 & 0x0000FFFF
            let keyState = (keyFlags & 0xFF00) >> 8
            isKeyDown = (keyState == 0x0A)
        } else if type == .keyDown || type == .keyUp {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            // 144 = Brightness Up, 145 = Brightness Down, 113 = F15 (ext Up), 107 = F14 (ext Down)
            if keyCode == 144 || keyCode == 113 {
                direction = 1
            } else if keyCode == 145 || keyCode == 107 {
                direction = -1
            } else {
                return Unmanaged.passUnretained(event)
            }
            isKeyDown = (type == .keyDown)
        } else {
            return Unmanaged.passUnretained(event)
        }

        guard let targetScreen = g40ScreenForKeyControl() else {
            return Unmanaged.passUnretained(event)
        }

        if isKeyDown {
            let flags = event.flags
            let fine = flags.contains(.maskAlternate) && flags.contains(.maskShift)
            adjustBrightness(direction: direction, fine: fine, screen: targetScreen)
        }

        // Consume both keyDown and keyUp so macOS doesn't trigger built-in brightness UI.
        return nil
    }

    private func adjustBrightness(direction: Int, fine: Bool, screen: NSScreen) {
        ddcQueue.async { [weak self] in
            guard let self else { return }
            let now = Date()
            if self.cachedBrightness == nil || now.timeIntervalSince(self.lastReadTime) > 15.0 {
                if let svc = findTargetServices().first?.avService,
                   let info = DDCBrightness.read(service: svc)
                {
                    self.cachedBrightness = info.current
                    self.appliedBrightness = info.current
                    self.cachedMax = info.max
                    self.lastReadTime = now
                } else if self.cachedBrightness == nil {
                    self.cachedBrightness = 50
                    self.appliedBrightness = 50
                    self.cachedMax = 100
                }
            }

            let base = self.cachedBrightness ?? 50
            let next = BrightnessSteps.next(from: base, direction: direction, fine: fine, maximum: self.cachedMax)
            self.cachedBrightness = next
            if self.appliedBrightness == nil {
                self.appliedBrightness = base
            }
            self.hud.show(value: next, max: self.cachedMax, on: screen)

            if !self.rampActive {
                self.rampActive = true
                self.stepTowardTarget()
            }
        }
    }

    private func stepTowardTarget() {
        guard let target = cachedBrightness else {
            rampActive = false
            return
        }
        let current = appliedBrightness ?? target
        let diff = target - current
        if diff == 0 {
            rampActive = false
            lastReadTime = Date()
            return
        }

        // Ramp in 1% steps for smooth transitions (2% if far behind during fast repeats).
        let stepSize = abs(diff) > 12 ? 2 : 1
        let next = current + (diff > 0 ? min(stepSize, diff) : max(-stepSize, diff))
        appliedBrightness = next
        let maxVal = cachedMax
        for item in findTargetServices() {
            DDCBrightness.write(service: item.avService, value: next, max: maxVal)
        }
        lastReadTime = Date()

        if next != target {
            ddcQueue.asyncAfter(deadline: .now() + 0.008) { [weak self] in
                self?.stepTowardTarget()
            }
        } else {
            rampActive = false
        }
    }
}

private final class DisplayWatcher {
    private let targetEDID: Data
    private let brightnessKeys = BrightnessKeyController()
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

    private func displayDetected(reason: String) {
        // Keep the delayed scan for proxies whose EDID isn't readable at first match.
        // Never debounce the first attempt behind subsequent mode changes.
        log("Checking display immediately (\(reason))")
        checkDisplays()
        scheduleCheck(reason: "verify after \(reason)")
    }

    private func scheduleCheck(reason: String, delay: TimeInterval = 1.0) {
        pendingCheck?.cancel()
        brightnessKeys.invalidateCache()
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
            watcher.displayDetected(reason: "IOKit DCPAVServiceProxy matched")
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
        app.setActivationPolicy(.accessory)

        checkDisplays()

        let context = Unmanaged.passUnretained(self).toOpaque()
        registerIOKitNotification(context: context)

        CGDisplayRegisterReconfigurationCallback({ _, flags, userInfo in
            guard let userInfo else { return }
            // Wait for post-reconfiguration notifications rather than beginConfigurationFlag.
            if flags.contains(.beginConfigurationFlag) { return }
            let watcher = Unmanaged<DisplayWatcher>.fromOpaque(userInfo).takeUnretainedValue()
            DispatchQueue.main.async {
                if flags.contains(.addFlag) {
                    watcher.displayDetected(reason: "display added")
                } else {
                    watcher.scheduleCheck(reason: "display reconfiguration")
                }
            }
        }, context)

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleCheck(reason: "screens did wake", delay: 1.5)
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleCheck(reason: "system did wake", delay: 2.0)
        }

        log("Watching for G40-IP120QL display changes")
        brightnessKeys.start()
        app.run()
        exit(0)
    }
}

private func printUsage() {
    print("""
    Usage:
      g40-edid apply <patched_edid.bin>
      g40-edid watch <patched_edid.bin>
      g40-edid brightness [0-100|+N|-N]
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
case "brightness":
    let valueArg = (args.count >= 3) ? args[2] : nil
    exit(handleBrightnessCLI(arg: valueArg) ? 0 : 2)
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
