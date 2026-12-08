import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Low-latency ScreenCaptureKit wrapper (`queueDepth = 3` for zero-copy prev-frame retention, `.userInteractive` QoS).
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "terminal-app.capture", qos: .userInteractive)
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onStop: ((Error) -> Void)?

    func start(filter: SCContentFilter, config: SCStreamConfiguration) async throws {
        await stop()
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func update(filter: SCContentFilter?, config: SCStreamConfiguration) async {
        guard let stream else { return }
        do {
            if let filter { try await stream.updateContentFilter(filter) }
            try await stream.updateConfiguration(config)
        } catch {
            log("capture update failed: \(error)")
        }
    }

    func stop() async {
        if let s = stream {
            stream = nil
            try? await s.stopCapture()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        onFrame?(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        onStop?(error)
    }

    static func config(width: Int, height: Int, fps: Int, sourceRect: CGRect?) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = max(2, width)
        c.height = max(2, height)
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.sRGB
        c.showsCursor = false
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        // The renderer holds up to 3 (previous frame for the diff, the one being drawn, the next
        // one waiting): 2 more keep ScreenCaptureKit from stalling for a free buffer.
        c.queueDepth = 5
        c.capturesAudio = false
        c.ignoreShadowsSingleWindow = true
        c.includeChildWindows = true
        c.backgroundColor = .clear
        if let sourceRect { c.sourceRect = sourceRect }
        return c
    }
}

/// Drops intermediate frames while the renderer is busy, always presenting the freshest CVPixelBuffer.
final class FramePump {
    let queue = DispatchQueue(label: "terminal-app.render", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: CVPixelBuffer?
    private var busy = false
    private(set) var last: CVPixelBuffer?
    private let render: (CVPixelBuffer) -> Void
    /// At least this long between renders (0: as fast as frames come); the newest frame always
    /// gets drawn, after the wait.
    private var minInterval: TimeInterval = 0
    private var lastRenderAt: TimeInterval = 0

    func setMinInterval(_ s: TimeInterval) {
        lock.lock()
        minInterval = s
        lock.unlock()
    }

    init(render: @escaping (CVPixelBuffer) -> Void) { self.render = render }

    func setLast(_ pb: CVPixelBuffer) {
        lock.lock()
        last = pb
        lock.unlock()
    }

    func submit(_ pb: CVPixelBuffer) {
        lock.lock()
        pending = pb
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()
        queue.async { self.drain() }
    }

    /// One frame per turn on the render queue, so work queued behind it (a reset after a resize, a
    /// screenshot, a mode change) never waits for frames to stop coming.
    private func drain() {
        lock.lock()
        guard let pb = pending else { busy = false; lock.unlock(); return }
        let wait = minInterval - (ProcessInfo.processInfo.systemUptime - lastRenderAt)
        if wait > 0 {
            // Throttled: come back then and draw whatever is newest by that time.
            lock.unlock()
            queue.asyncAfter(deadline: .now() + wait) { self.drain() }
            return
        }
        pending = nil
        lock.unlock()
        last = pb
        lastRenderAt = ProcessInfo.processInfo.systemUptime
        render(pb)
        queue.async { self.drain() }
    }
}
