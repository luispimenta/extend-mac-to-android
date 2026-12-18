import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// Captura um display, codifica em HEVC e envia quadros pelo socket.
/// Só mantém poucos quadros em trânsito: se o tablet atrasar, pula quadros em vez de acumular latência.
final class Streamer: NSObject, SCStreamOutput, SCStreamDelegate {
    private let fd: Int32, width: Int, height: Int
    private let queue = DispatchQueue(label: "extendmac.stream", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "extendmac.send", qos: .userInteractive)
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var pending: CVPixelBuffer?
    private var seq: UInt32 = 0, acked: UInt32 = 0
    private var sentAt: [UInt32: CFAbsoluteTime] = [:]
    private var latencies: [Double] = []
    private var bytes = 0, lastReport = CFAbsoluteTimeGetCurrent()
    private var stopped = false
    private let maxInFlight: UInt32 = 4
    var onFailure: ((String) -> Void)?

    init(fd: Int32, width: Int, height: Int) {
        self.fd = fd; self.width = width; self.height = height
    }

    func start(displayID: CGDirectDisplayID) async throws {
        try makeEncoder()
        // O display recém-criado pode demorar um instante para aparecer no ScreenCaptureKit.
        var target: SCDisplay?
        for _ in 0..<30 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            target = content.displays.first { $0.displayID == displayID }
            if target != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let target else { throw Failure("display virtual não apareceu para captura") }
        let c = SCStreamConfiguration()
        c.width = width; c.height = height
        c.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorSpaceName = CGColorSpace.sRGB
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.showsCursor = true
        c.scalesToFit = true
        c.queueDepth = 6
        let s = SCStream(filter: SCContentFilter(display: target, excludingWindows: []), configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        let alreadyStopped = queue.sync { () -> Bool in
            if !stopped { stream = s }
            return stopped
        }
        if alreadyStopped { try? await s.stopCapture() }
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            pending = nil
            if let s = stream { s.stopCapture { _ in } }
            stream = nil
            if let e = encoder { VTCompressionSessionInvalidate(e) }
            encoder = nil
        }
        sendQueue.sync {}   // garante que ninguém mais escreve no fd
    }

    /// Chamado quando o tablet confirma que exibiu o quadro `n`.
    func ack(_ n: UInt32) {
        queue.async { [self] in
            guard n > acked, n <= seq else { return }
            acked = n
            let now = CFAbsoluteTimeGetCurrent()
            if let t = sentAt[n] { latencies.append((now - t) * 1000) }
            sentAt = sentAt.filter { $0.key > n }
            if now - lastReport > 10, !latencies.isEmpty {
                let l = latencies.sorted()
                log(String(format: "%.0f fps, %.1f Mbps, latência mediana %.0f ms, p95 %.0f ms",
                           Double(l.count) / (now - lastReport), Double(bytes) * 8 / 1e6 / (now - lastReport),
                           l[l.count / 2], l[min(l.count - 1, l.count * 95 / 100)]))
                latencies = []; bytes = 0; lastReport = now
            }
            if let p = pending { pending = nil; encode(p) }
        }
    }

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, type == .screen, let px = sb.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        if seq - acked >= maxInFlight { pending = px } else { pending = nil; encode(px) }
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        onFailure?("captura parou: \(error.localizedDescription)")
    }

    private func makeEncoder() throws {
        var e: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &e)
        guard st == noErr, let e else { throw Failure("encoder HEVC falhou (\(st))") }
        let props: [(CFString, Any)] = [
            (kVTCompressionPropertyKey_RealTime, true),
            (kVTCompressionPropertyKey_AllowFrameReordering, false),
            (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel),
            (kVTCompressionPropertyKey_ExpectedFrameRate, 60),
            (kVTCompressionPropertyKey_AverageBitRate, 60_000_000),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, 36_000),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
        for (k, v) in props {
            let r = VTSessionSetProperty(e, key: k, value: v as CFTypeRef)
            if r != noErr { log("encoder: \(k) não aceito (\(r))") }
        }
        VTCompressionSessionPrepareToEncodeFrames(e)
        encoder = e
    }

    private func encode(_ px: CVPixelBuffer) {
        guard let encoder, !stopped else { return }
        seq += 1
        let n = seq
        sentAt[n] = CFAbsoluteTimeGetCurrent()
        let props = n == 1 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let st = VTCompressionSessionEncodeFrame(encoder, imageBuffer: px,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), duration: .invalid,
            frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard let self else { return }
            guard status == noErr, let sb, let data = Self.annexB(sb) else {
                self.ack(n)   // quadro perdido: libera a vaga
                return
            }
            self.sendQueue.async { self.send(data, n) }
        }
        if st != noErr { ack(n) }
    }

    private func send(_ payload: Data, _ n: UInt32) {
        var out = Data(capacity: payload.count + 8)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: n.bigEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        let size = out.count
        queue.async { self.bytes += size }
        out.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let w = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                if w < 0 && errno == EINTR { continue }
                if w <= 0 { shutdown(fd, SHUT_RDWR); return }
                off += w
            }
        }
    }

    /// Converte o formato da Apple (tamanho + NAL) para Annex B, com VPS/SPS/PPS antes dos keyframes.
    private static func annexB(_ sb: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let start: [UInt8] = [0, 0, 0, 1]
        var out = Data()
        let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]])?.first
        if !(att?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false), let f = CMSampleBufferGetFormatDescription(sb) {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?; var len = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p,
                    parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let p { out.append(contentsOf: start); out.append(p, count: len) }
            }
        }
        let total = CMBlockBufferGetDataLength(block)
        var raw = [UInt8](repeating: 0, count: total)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: &raw) == noErr else { return nil }
        var i = 0
        while i + 4 <= total {
            let len = Int(raw[i]) << 24 | Int(raw[i+1]) << 16 | Int(raw[i+2]) << 8 | Int(raw[i+3])
            guard len > 0, i + 4 + len <= total else { return nil }
            out.append(contentsOf: start)
            out.append(contentsOf: raw[(i+4)..<(i+4+len)])
            i += 4 + len
        }
        return out
    }
}
