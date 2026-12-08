import AppKit
import CGVirtualDisplayPrivate
import ScreenCaptureKit

/// An invisible virtual display for one pane, supporting 60Hz or 120Hz (ProMotion) modes.
///
/// Normally backed by a lease from the persistent `DisplayPool` daemon so closing a pane returns
/// the display as a warm spare instead of destroying and recreating `CGVirtualDisplay` instances
/// (each creation leaks ~25 ColorSync requests/min until reboot). Falls back to a local owned
/// `CGVirtualDisplay` only if the pool daemon is unavailable.
final class VirtualDisplay {
    static let vendorID: UInt32 = 0x3758
    static let productID: UInt32 = 0x7466
    /// Display identities: every one macOS has seen keeps a permanent ColorSync profile, so there
    /// are at most 8, reused across panes.
    static let poolSize: UInt32 = 8

    private var lease: DisplayPool.Lease?
    private let ownedDisplay: CGVirtualDisplay?
    private let ownedSlot: Slot?

    private(set) var scale: Int
    private(set) var refreshRate: Int
    let reused: Bool
    var isPooled: Bool { lease != nil }
    var isValid: Bool { lease?.isValid ?? (ownedDisplay != nil) }
    var id: CGDirectDisplayID { lease?.displayID ?? ownedDisplay?.displayID ?? 0 }
    var bounds: CGRect { SkyLight.displayBounds(id) }

    /// A display identity held for as long as this lives (used only by the non-pooled fallback).
    final class Slot {
        let number: UInt32
        private let lock: Int32
        init() { (number, lock) = VirtualDisplay.allocateSlot() }
        deinit { if lock >= 0 { close(lock) } }
    }

    private init(lease: DisplayPool.Lease) {
        self.lease = lease
        self.ownedDisplay = nil
        self.ownedSlot = nil
        self.scale = lease.scale
        self.refreshRate = lease.refreshRate
        self.reused = lease.reused
        log("display \(lease.displayID) \(lease.width)x\(lease.height)@\(lease.scale)x (\(lease.refreshRate)Hz) [pool slot \(lease.slot), \(lease.reused ? "reused" : "created")]")
    }

    private init?(name: String, size: CGSize, scale: Int, refreshRate: Int, slot: Slot) {
        let mw = Int(min(max(size.width.rounded(.up), scale == 2 ? 800 : 320), 3840))
        let mh = Int(min(max(size.height.rounded(.up), scale == 2 ? 600 : 240), 2160))
        self.lease = nil
        self.ownedSlot = slot
        self.scale = scale
        self.refreshRate = refreshRate
        self.reused = false

        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue(label: "terminal-app.virtual-display", qos: .userInteractive)
        desc.name = "Terminal Pane \(slot.number)"
        desc.maxPixelsWide = 7680
        desc.maxPixelsHigh = 4320
        desc.sizeInMillimeters = CGSize(width: 600, height: 340)
        desc.productID = Self.productID
        desc.vendorID = Self.vendorID
        desc.serialNum = slot.number
        desc.terminationHandler = { _, _ in log("virtual display terminated") }
        guard let d = CGVirtualDisplay(descriptor: desc) else { return nil }
        self.ownedDisplay = d

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = scale == 2 ? 1 : 0
        var modes = [CGVirtualDisplayMode(width: UInt32(mw), height: UInt32(mh), refreshRate: Double(refreshRate))]
        if refreshRate != 60 {
            modes.append(CGVirtualDisplayMode(width: UInt32(mw), height: UInt32(mh), refreshRate: 60))
        }
        settings.modes = modes
        guard d.apply(settings) else { log("applySettings failed \(mw)x\(mh)@\(refreshRate)Hz"); return nil }

        let deadline = Date().addingTimeInterval(4)
        while SkyLight.displayBounds(d.displayID).width == 0, Date() < deadline { usleep(10_000) }

        guard let exe = DisplayPool.resolveExecutableURL() else { return nil }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--configure-display", "\(d.displayID)", "\(mw)", "\(mh)", "\(scale)", "\(refreshRate)"]
        do { try p.run() } catch { log("can't run \(exe.path): \(error)"); return nil }

        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        if done.wait(timeout: .now() + 5) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            log("display \(d.displayID): configuring timed out")
            return nil
        }
        guard p.terminationStatus == 0 else {
            log("display \(d.displayID): no \(mw)x\(mh)@\(scale)x mode; bounds \(CGDisplayBounds(d.displayID))")
            return nil
        }
        log("display \(d.displayID) \(mw)x\(mh)@\(scale)x (\(refreshRate)Hz) [local fallback]")
    }

    func release() {
        lease?.release()
        lease = nil
    }

    /// Reconfigures a leased pooled display in place (0 new CGVirtualDisplay creations).
    func reconfigure(size: CGSize, scale: Int, refreshRate: Int) async -> (SCDisplay, SCShareableContent)? {
        guard let lease else { return nil }
        let ok = await Task.detached {
            lease.reconfigure(size: size, scale: scale, refreshRate: refreshRate)
        }.value
        guard ok else { return nil }
        self.scale = lease.scale
        self.refreshRate = lease.refreshRate
        return await Self.waitForSCDisplay(id: lease.displayID)
    }

    fileprivate static func allocateSlot() -> (slot: UInt32, lock: Int32) {
        let dir = DisplayPool.cacheDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for slot: UInt32 in 1...poolSize {
            let fd = open(dir.appendingPathComponent("display-\(slot).lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            if fd < 0 { continue }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); continue }
            let deadline = Date().addingTimeInterval(1.5)
            while onlineSerials().contains(slot), Date() < deadline { usleep(50_000) }
            return (slot, fd)
        }
        return (1, -1)
    }

    static func onlineSerials() -> Set<UInt32> {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(32, &ids, &count)
        return Set(ids.prefix(Int(count)).filter {
            CGDisplayVendorNumber($0) == vendorID && CGDisplayModelNumber($0) == productID
        }.map { CGDisplaySerialNumber($0) })
    }

    /// Configures display mode (preferring target refresh rate, falling back to 60Hz) and places it at the far corner.
    static func configure(_ id: CGDirectDisplayID, width w: Int, height h: Int, scale: Int, refreshRate hz: Int) -> Bool {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if let cur = CGDisplayCopyDisplayMode(id),
               cur.width == w,
               cur.height == h,
               cur.pixelWidth == w * scale,
               (hz <= 60 || Int(cur.refreshRate.rounded()) >= hz) {
                var config: CGDisplayConfigRef?
                guard CGBeginDisplayConfiguration(&config) == .success else { return true }
                let o = corner(excluding: id)
                CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
                CGCompleteDisplayConfiguration(config, .forSession)
                return true
            }
            let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
            let matching = modes.filter { $0.width == w && $0.height == h && $0.pixelWidth == w * scale && $0.isUsableForDesktopGUI() }
            let preferred = matching.first(where: { Int($0.refreshRate.rounded()) >= hz }) ?? matching.first
            if let m = preferred {
                var config: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&config) == .success {
                    CGConfigureDisplayWithDisplayMode(config, id, m, nil)
                    let o = corner(excluding: id)
                    CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
                    CGCompleteDisplayConfiguration(config, .forSession)
                }
            }
            usleep(25_000)
        } while Date() < deadline
        let cur = CGDisplayCopyDisplayMode(id)
        let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
        log("display \(id): wanted \(w)x\(h)@\(scale)x \(hz)Hz; current \(cur.map { "\($0.width)x\($0.height) px \($0.pixelWidth)x\($0.pixelHeight) \($0.refreshRate)Hz" } ?? "none"); " +
            "modes: " + modes.prefix(8).map { "\($0.width)x\($0.height)/\($0.pixelWidth)x\($0.pixelHeight)@\(Int($0.refreshRate))\($0.isUsableForDesktopGUI() ? "" : " (not usable)")" }.joined(separator: ", "))
        return false
    }

    static func make(name: String, size: CGSize, scale: Int, refreshRate: Int) async -> (VirtualDisplay, SCDisplay, SCShareableContent)? {
        let vd: VirtualDisplay
        if let lease = DisplayPool.acquire(size: size, scale: scale, refreshRate: refreshRate) {
            vd = VirtualDisplay(lease: lease)
        } else {
            log("display pool unavailable; falling back to local virtual display")
            let slot = Slot()
            guard let local = VirtualDisplay(name: name, size: size, scale: scale, refreshRate: refreshRate, slot: slot)
                ?? VirtualDisplay(name: name, size: size, scale: scale, refreshRate: 60, slot: slot) else { return nil }
            vd = local
        }
        guard let (d, content) = await waitForSCDisplay(id: vd.id) else {
            vd.release()
            return nil
        }
        return (vd, d, content)
    }

    private static func waitForSCDisplay(id: CGDirectDisplayID) async -> (SCDisplay, SCShareableContent)? {
        for _ in 0..<60 {
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
               let d = content.displays.first(where: { $0.displayID == id }) {
                return (d, content)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return nil
    }

    var menuBarHeight: CGFloat {
        let b = bounds
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in infos where (info[kCGWindowName as String] as? String) == "Menubar" {
            if let d = info[kCGWindowBounds as String],
               let r = CGRect(dictionaryRepresentation: d as! CFDictionary),
               abs(r.minX - b.minX) < 1, abs(r.minY - b.minY) < 1 {
                return r.height
            }
        }
        return 0
    }

    func moveOutOfTheWay() {
        Self.moveOutOfTheWay(id: id)
    }

    static func moveOutOfTheWay(id: CGDirectDisplayID) {
        let o = corner(excluding: id)
        let b = SkyLight.displayBounds(id)
        guard b.width > 0 else { return }
        if abs(b.minX - o.x) < 1, abs(b.minY - o.y) < 1 { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    /// Far diagonal corner past all physical displays and any lower-numbered virtual displays.
    /// Ordering by serial keeps `moveOutOfTheWay()` idempotent when several pooled displays exist.
    private static func corner(excluding id: CGDirectDisplayID) -> CGPoint {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let mySerial = CGDisplayVendorNumber(id) == vendorID ? CGDisplaySerialNumber(id) : UInt32.max
        var maxX: CGFloat = 0, maxY: CGFloat = 0
        for d in ids.prefix(Int(count)) where d != id {
            if CGDisplayVendorNumber(d) == vendorID && CGDisplaySerialNumber(d) >= mySerial { continue }
            let b = SkyLight.displayBounds(d)
            maxX = max(maxX, b.maxX)
            maxY = max(maxY, b.maxY)
        }
        return CGPoint(x: maxX, y: maxY)
    }
}
