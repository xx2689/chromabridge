import Foundation
import CoreGraphics
import CoreVideo
import IOSurface

final class DisplayCapture {
    private let displayID: CGDirectDisplayID
    private let width: Int
    private let height: Int
    private let fps: Int
    private let onFrame: (CVPixelBuffer) -> Void
    private var stream: CGDisplayStream?
    private let captureQueue = DispatchQueue(label: "io.chromabridge.capture", qos: .userInteractive)
    private let streamLock = NSLock()
    private let lastFrameLock = NSLock()
    private var lastSurface: IOSurface?
    private var lastPixelBuffer: CVPixelBuffer?
    private var frameCounter: UInt64 = 0
    private var showCursor = true
    private var isStarted = false

    init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, onFrame: @escaping (CVPixelBuffer) -> Void) {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.fps = fps
        self.onFrame = onFrame
    }

    func latestPixelBuffer() -> CVPixelBuffer? {
        lastFrameLock.lock()
        let pb = lastPixelBuffer
        lastFrameLock.unlock()
        return pb
    }

    func setShowCursor(_ enabled: Bool) {
        streamLock.lock()
        defer { streamLock.unlock() }
        guard showCursor != enabled else { return }
        showCursor = enabled
        guard isStarted else { return }
        stream?.stop()
        stream = nil
        do {
            try startStreamLocked()
            fputs("[capture] video cursor \(enabled ? "enabled (fallback)" : "disabled (native UDP cursor active)")\n", stderr)
        } catch {
            fputs("[capture] setShowCursor restart error: \(error.localizedDescription)\n", stderr)
        }
    }

    func start() throws {
        streamLock.lock()
        defer { streamLock.unlock() }
        try startStreamLocked()
        isStarted = true
    }

    private func startStreamLocked() throws {
        // Use minimumFrameTime = 0 so CGDisplayStream delivers every virtual display VSync
        // without rejecting callbacks that arrive <0.5ms early due to OS timer jitter.
        // The virtual display's own refresh rate already paces WindowServer compositing.
        let props: [CFString: Any] = [
            CGDisplayStream.showCursor: (showCursor ? kCFBooleanTrue : kCFBooleanFalse) as Any,
            CGDisplayStream.minimumFrameTime: 0.0,
            CGDisplayStream.queueDepth: 4,
            CGDisplayStream.preserveAspectRatio: kCFBooleanTrue as Any,
            CGDisplayStream.colorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any
        ]

        guard let ds = CGDisplayStream(
            dispatchQueueDisplay: displayID,
            outputWidth: width,
            outputHeight: height,
            pixelFormat: Int32(kCVPixelFormatType_32BGRA),
            properties: props as CFDictionary,
            queue: captureQueue,
            handler: { [weak self] status, _, frameSurface, updateRef in
                guard let self = self, status == .frameComplete, let surface = frameSurface else { return }
                if let update = updateRef {
                    var rectCount: Int = 0
                    _ = update.getRects(.dirtyRects, rectCount: &rectCount)
                    var movedCount: Int = 0
                    _ = update.getRects(.movedRects, rectCount: &movedCount)
                    if rectCount == 0 && movedCount == 0 && self.frameCounter > 0 {
                        return
                    }
                }
                self.handleSurface(surface)
            }
        ) else {
            throw NSError(domain: "DisplayCapture", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGDisplayStream for displayID \(displayID)"])
        }

        let err = ds.start()
        guard err == .success else {
            throw NSError(domain: "DisplayCapture", code: Int(err.rawValue), userInfo: [NSLocalizedDescriptionKey: "CGDisplayStream.start() failed (\(err.rawValue))"])
        }
        self.stream = ds
    }

    private func handleSurface(_ surface: IOSurface) {
        IOSurfaceIncrementUseCount(surface)
        var pbUnmanaged: Unmanaged<CVPixelBuffer>?
        let st = CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &pbUnmanaged)
        guard st == kCVReturnSuccess, let pb = pbUnmanaged?.takeRetainedValue() else {
            IOSurfaceDecrementUseCount(surface)
            return
        }

        frameCounter += 1
        if frameCounter == 1 {
            fputs("[capture] first zero-copy IOSurface frame: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))\n", stderr)
        }

        var oldSurface: IOSurface?
        lastFrameLock.lock()
        oldSurface = lastSurface
        lastSurface = surface
        lastPixelBuffer = pb
        lastFrameLock.unlock()

        onFrame(pb)

        if let old = oldSurface {
            IOSurfaceDecrementUseCount(old)
        }
    }

    func stop() {
        streamLock.lock()
        isStarted = false
        stream?.stop()
        stream = nil
        streamLock.unlock()
        lastFrameLock.lock()
        let old = lastSurface
        lastSurface = nil
        lastPixelBuffer = nil
        lastFrameLock.unlock()
        if let s = old {
            IOSurfaceDecrementUseCount(s)
        }
    }
}
