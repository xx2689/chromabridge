import Foundation
import AppKit
import CoreGraphics
import Darwin
import Compression

/// Ultra-low-latency UDP side-channel for native cursor position + shape sync.
/// Protocol (port = video TCP port + 1, default 48101):
///   Windows -> Mac: "CBHI" + ver(1) + flags(0)  (every 1.5s, outbound so no Windows Firewall rule needed)
///   Mac -> Windows:
///     Position (16B): 'C','B','P', visible(0|1), seq(u32 BE), xNorm(u16 BE), yNorm(u16 BE), shapeID(u32 BE)
///     Shape (16B+Z):  'C','B','S', flags(1=raw_deflate), shapeID(u32 BE), w(u16 BE), h(u16 BE), hotX(i16 BE), hotY(i16 BE), payload
final class CursorServer {
    private static let clientTimeoutSec: CFAbsoluteTime = 6.0
    private static let activePollIntervalUs: useconds_t = 4_000   // 250 Hz while cursor is on virtual display
    private static let idlePollIntervalUs: useconds_t = 25_000    // 40 Hz while cursor is on other displays
    private static let maxCursorDim: Int = 48

    private let bindHost: String
    private let port: UInt16
    private let displayID: CGDirectDisplayID
    private let onActiveChanged: (Bool) -> Void

    private var sockFD: Int32 = -1
    private var running = false
    private var parked = false
    private let lock = NSLock()
    private var clientAddr: sockaddr_in?
    private var lastHelloTime: CFAbsoluteTime = 0
    private var clientActive = false
    private var forceResendShape = false

    private var recvThread: Thread?
    private var pollThread: Thread?

    private var seq: UInt32 = 0
    private var lastVisible: UInt8 = 2
    private var lastXNorm: UInt16 = 0
    private var lastYNorm: UInt16 = 0
    private var lastShapeID: UInt32 = 0
    private var lastShapePacket: Data?

    init(bindHost: String = "0.0.0.0", port: UInt16, displayID: CGDirectDisplayID, onActiveChanged: @escaping (Bool) -> Void) {
        self.bindHost = bindHost
        self.port = port
        self.displayID = displayID
        self.onActiveChanged = onActiveChanged
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "CursorServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "UDP socket() failed: \(errno)"])
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var serviceType: Int32 = NET_SERVICE_TYPE_VI
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &serviceType, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if bindHost == "0.0.0.0" || bindHost.isEmpty {
            addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        } else {
            var parsed = in_addr()
            guard inet_pton(AF_INET, bindHost, &parsed) == 1 else {
                close(fd)
                throw NSError(domain: "CursorServer", code: 22, userInfo: [NSLocalizedDescriptionKey: "Invalid UDP bind IP: \(bindHost)"])
            }
            addr.sin_addr = parsed
        }

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let e = errno
            close(fd)
            throw NSError(domain: "CursorServer", code: Int(e), userInfo: [NSLocalizedDescriptionKey: "UDP bind(\(bindHost):\(port)) failed: \(e)"])
        }

        sockFD = fd
        running = true

        let rt = Thread { [weak self] in self?.recvLoop() }
        rt.name = "ChromaBridge.CursorRecv"
        recvThread = rt
        rt.start()

        let pt = Thread { [weak self] in self?.pollLoop() }
        pt.name = "ChromaBridge.CursorPoll"
        pt.qualityOfService = .userInteractive
        pollThread = pt
        pt.start()
    }

    func setParked(_ isParked: Bool) {
        lock.lock()
        parked = isParked
        let dest = clientAddr
        if isParked {
            clientAddr = nil
            lastHelloTime = 0
            let wasActive = clientActive
            clientActive = false
            lock.unlock()
            if let d = dest {
                sendHide(to: d)
            }
            if wasActive {
                onActiveChanged(false)
            }
            return
        }
        lock.unlock()
    }

    func stop() {
        running = false
        lock.lock()
        let dest = clientAddr
        clientAddr = nil
        clientActive = false
        let fd = sockFD
        sockFD = -1
        lock.unlock()
        if let d = dest, fd >= 0 {
            sendHide(to: d, fdOverride: fd)
        }
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private func recvLoop() {
        var buf = [UInt8](repeating: 0, count: 64)
        while running {
            let fd = sockFD
            if fd < 0 { break }
            var src = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &src) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(fd, &buf, buf.count, 0, $0, &srcLen)
                }
            }
            let now = CFAbsoluteTimeGetCurrent()
            if n >= 5 && buf[0] == 0x43 && buf[1] == 0x42 && buf[2] == 0x48 && buf[3] == 0x49 {
                // "CBHI" hello from Windows cursor receiver
                var notifyActive: Bool? = nil
                lock.lock()
                let isParked = parked
                if !isParked {
                    let isNewPeer = (clientAddr == nil) ||
                        (clientAddr!.sin_addr.s_addr != src.sin_addr.s_addr) ||
                        (clientAddr!.sin_port != src.sin_port)
                    clientAddr = src
                    lastHelloTime = now
                    forceResendShape = true
                    if !clientActive {
                        clientActive = true
                        notifyActive = true
                    }
                    if isNewPeer {
                        lastVisible = 2
                    }
                }
                lock.unlock()
                if let active = notifyActive {
                    fputs("[cursor] native UDP cursor channel connected (port \(port))\n", stderr)
                    onActiveChanged(active)
                }
            } else {
                // Check client timeout
                var notifyInactive = false
                lock.lock()
                if clientActive && (now - lastHelloTime) > CursorServer.clientTimeoutSec {
                    clientActive = false
                    clientAddr = nil
                    notifyInactive = true
                }
                lock.unlock()
                if notifyInactive {
                    fputs("[cursor] UDP cursor channel timed out; falling back to video cursor\n", stderr)
                    onActiveChanged(false)
                }
            }
        }
    }

    private func pollLoop() {
        var tickCount: UInt64 = 0
        while running {
            lock.lock()
            let active = clientActive && !parked
            let dest = clientAddr
            let resendShape = forceResendShape
            if resendShape { forceResendShape = false }
            lock.unlock()

            guard active, let target = dest else {
                usleep(50_000)
                continue
            }

            let bounds = CGDisplayBounds(displayID)
            let loc = CGEvent(source: nil)?.location ?? CGPoint(x: -99999, y: -99999)
            let inside = bounds.width > 0 && bounds.height > 0 &&
                loc.x >= bounds.origin.x && loc.x < bounds.origin.x + bounds.width &&
                loc.y >= bounds.origin.y && loc.y < bounds.origin.y + bounds.height

            let visible: UInt8 = inside ? 1 : 0
            var xNorm: UInt16 = lastXNorm
            var yNorm: UInt16 = lastYNorm
            if inside {
                let rx = min(max((loc.x - bounds.origin.x) / bounds.width, 0.0), 1.0)
                let ry = min(max((loc.y - bounds.origin.y) / bounds.height, 0.0), 1.0)
                xNorm = UInt16(rx * 65535.0)
                yNorm = UInt16(ry * 65535.0)
            }

            // Refresh cursor shape at ~20 Hz while inside virtual display (or immediately on hello / re-entry)
            let needShapeCheck = inside && (resendShape || lastVisible != 1 || (tickCount % 12 == 0))
            if needShapeCheck {
                if let (sid, pkt) = captureSystemCursorShape() {
                    if sid != lastShapeID || resendShape {
                        lastShapeID = sid
                        lastShapePacket = pkt
                        sendUDP(pkt, to: target)
                    }
                } else if resendShape, let pkt = lastShapePacket {
                    sendUDP(pkt, to: target)
                }
            }

            let changed = (visible != lastVisible) || (inside && (xNorm != lastXNorm || yNorm != lastYNorm)) || resendShape
            if changed {
                lastVisible = visible
                lastXNorm = xNorm
                lastYNorm = yNorm
                seq &+= 1
                var pkt = Data(capacity: 16)
                pkt.append(0x43) // 'C'
                pkt.append(0x42) // 'B'
                pkt.append(0x50) // 'P'
                pkt.append(visible)
                var sBE = seq.bigEndian
                var xBE = xNorm.bigEndian
                var yBE = yNorm.bigEndian
                var idBE = lastShapeID.bigEndian
                withUnsafeBytes(of: &sBE) { pkt.append(contentsOf: $0) }
                withUnsafeBytes(of: &xBE) { pkt.append(contentsOf: $0) }
                withUnsafeBytes(of: &yBE) { pkt.append(contentsOf: $0) }
                withUnsafeBytes(of: &idBE) { pkt.append(contentsOf: $0) }
                sendUDP(pkt, to: target)
            }

            tickCount &+= 1
            usleep(inside ? CursorServer.activePollIntervalUs : CursorServer.idlePollIntervalUs)
        }
    }

    private func sendHide(to dest: sockaddr_in, fdOverride: Int32? = nil) {
        seq &+= 1
        var pkt = Data(capacity: 16)
        pkt.append(0x43)
        pkt.append(0x42)
        pkt.append(0x50)
        pkt.append(0)
        var sBE = seq.bigEndian
        var zero16: UInt16 = 0
        var idBE = lastShapeID.bigEndian
        withUnsafeBytes(of: &sBE) { pkt.append(contentsOf: $0) }
        withUnsafeBytes(of: &zero16) { pkt.append(contentsOf: $0) }
        withUnsafeBytes(of: &zero16) { pkt.append(contentsOf: $0) }
        withUnsafeBytes(of: &idBE) { pkt.append(contentsOf: $0) }
        sendUDP(pkt, to: dest, fdOverride: fdOverride)
    }

    private func sendUDP(_ data: Data, to dest: sockaddr_in, fdOverride: Int32? = nil) {
        let fd = fdOverride ?? sockFD
        guard fd >= 0 else { return }
        var dst = dest
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &dst) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = Darwin.sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func captureSystemCursorShape() -> (UInt32, Data)? {
        guard let cur = NSCursor.currentSystem else { return nil }
        let img = cur.image
        let ptSize = img.size
        guard ptSize.width >= 4 && ptSize.height >= 4 else { return nil }

        let scale = min(1.0, Double(CursorServer.maxCursorDim) / max(Double(ptSize.width), Double(ptSize.height)))
        let w = max(1, min(CursorServer.maxCursorDim, Int(round(Double(ptSize.width) * scale))))
        let h = max(1, min(CursorServer.maxCursorDim, Int(round(Double(ptSize.height) * scale))))
        let hotX = Int16(max(0, min(w - 1, Int(round(Double(cur.hotSpot.x) * scale)))))
        let hotY = Int16(max(0, min(h - 1, Int(round(Double(cur.hotSpot.y) * scale)))))

        let bytesPerRow = w * 4
        var bgra = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: &bgra,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        var rect = CGRect(x: 0, y: 0, width: w, height: h)
        guard let cgImg = img.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }
        ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))

        // FNV-1a 32-bit hash over dimensions, hotspot, and pixels
        var hash: UInt32 = 2166136261
        func mix(_ byte: UInt8) {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        mix(UInt8(w & 0xff)); mix(UInt8(h & 0xff))
        mix(UInt8(UInt16(bitPattern: hotX) & 0xff)); mix(UInt8(UInt16(bitPattern: hotY) & 0xff))
        for b in bgra { mix(b) }
        if hash == 0 { hash = 1 }

        // Compress premultiplied BGRA with raw DEFLATE (COMPRESSION_ZLIB = RFC 1951 raw deflate)
        var dstBuf = [UInt8](repeating: 0, count: max(bgra.count + 64, 512))
        let compressedLen = bgra.withUnsafeBytes { srcPtr -> Int in
            guard let srcBase = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return compression_encode_buffer(&dstBuf, dstBuf.count, srcBase, bgra.count, nil, COMPRESSION_ZLIB)
        }

        let flags: UInt8
        let payload: Data
        if compressedLen > 0 && compressedLen < bgra.count {
            flags = 1 // raw DEFLATE (Go compress/flate)
            payload = Data(bytes: dstBuf, count: compressedLen)
        } else {
            flags = 0 // uncompressed BGRA
            payload = Data(bgra)
        }

        var pkt = Data(capacity: 16 + payload.count)
        pkt.append(0x43) // 'C'
        pkt.append(0x42) // 'B'
        pkt.append(0x53) // 'S'
        pkt.append(flags)
        var idBE = hash.bigEndian
        var wBE = UInt16(w).bigEndian
        var hBE = UInt16(h).bigEndian
        var hxBE = hotX.bigEndian
        var hyBE = hotY.bigEndian
        withUnsafeBytes(of: &idBE) { pkt.append(contentsOf: $0) }
        withUnsafeBytes(of: &wBE) { pkt.append(contentsOf: $0) }
        withUnsafeBytes(of: &hBE) { pkt.append(contentsOf: $0) }
        withUnsafeBytes(of: &hxBE) { pkt.append(contentsOf: $0) }
        withUnsafeBytes(of: &hyBE) { pkt.append(contentsOf: $0) }
        pkt.append(payload)

        return (hash, pkt)
    }
}
