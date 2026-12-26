import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Compression
import CryptoKit
import Combine
import PDFKit

// MARK: - Dil Desteği
fileprivate enum AppLang: String, CaseIterable {
    case tr
    case en

    var next: AppLang { self == .tr ? .en : .tr }
}

fileprivate func L(_ lang: AppLang, tr: String, en: String) -> String {
    lang == .tr ? tr : en
}

// MARK: - Paket Modelleri
struct LumenPacket: Codable, Identifiable {
    var id: String { "\(type)-\(index)" }
    let type: String        // "meta" | "data" | "parity" | "cal"
    let index: Int
    let total: Int
    let filename: String
    let payload: String
    let sha256: String?
    let compressed: Bool
    let encrypted: Bool
}

private struct LegacyDropPacket: Codable {
    let t: String
    let i: Int
    let n: Int
    let f: String
    let h: String?
    let p: String

    func asLumenPacket() -> LumenPacket {
        LumenPacket(
            type: t == "m" ? "meta" : "data",
            index: i,
            total: n,
            filename: f,
            payload: p,
            sha256: h,
            compressed: false,
            encrypted: false
        )
    }
}

enum LogTone {
    case normal
    case ok
    case error
    case success
}

struct LogEntry: Identifiable {
    let id = UUID()
    let timestamp: String
    let tr: String
    let tone: LogTone
}

// MARK: - iPadOS Verici Motoru
@MainActor
final class LumenDropiPadEngine: ObservableObject {
    @Published var packets: [LumenPacket] = []
    @Published var activeQueue: [Int] = []
    @Published var queuePosition: Int = 0
    @Published var sentIndices: Set<Int> = []
    @Published var currentQRImage: UIImage?
    @Published var isStreaming: Bool = false
    @Published var isFinished: Bool = false
    @Published var isReplayMode: Bool = false
    @Published var isCalibrating: Bool = false
    @Published var isExportingGIF: Bool = false
    @Published var countdownValue: Int = 0

    @Published var fps: Double = 10.0
    @Published var chunkSize: Int = 180
    @Published var useCompression: Bool = true
    @Published var useParity: Bool = true
    @Published var useRGBMode: Bool = false
    @Published var loopEnabled: Bool = false
    @Published var countdownEnabled: Bool = false
    @Published var encryptionPassword: String = ""

    @Published var selectedFilename: String = "signal.txt"
    @Published var originalBytes: Int = 0
    @Published var processedBytes: Int = 0
    @Published var parityCount: Int = 0
    @Published var sha256Short: String = "—"
    @Published var sha256Full: String = "—"
    @Published var isEncrypted: Bool = false
    @Published var didCompress: Bool = false
    @Published var consoleLogs: [LogEntry] = []
    @Published var elapsedSeconds: Double = 0.0

    private var timer: Timer?
    private var countdownTimer: Timer?
    private var calibrationTimer: Timer?
    private var rawData: Data?
    private let context = CIContext()
    private let qrFilter = CIFilter.qrCodeGenerator()

    var hasLoadedData: Bool { rawData != nil }

    var hasEncryptionPassword: Bool {
        !encryptionPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var currentPacket: LumenPacket? {
        guard activeQueue.indices.contains(queuePosition) else { return nil }
        let idx = activeQueue[queuePosition]
        return packets.indices.contains(idx) ? packets[idx] : nil
    }

    var currentDisplayFrameNumber: Int {
        activeQueue.isEmpty ? 0 : min(activeQueue.count, queuePosition + 1)
    }

    var progressRatio: Double {
        guard !activeQueue.isEmpty else { return 0 }
        if isFinished { return 1.0 }
        return max(0.0, min(1.0, Double(sentIndices.count) / Double(activeQueue.count)))
    }

    var progressPercent: Int { Int(round(progressRatio * 100.0)) }

    var compressionRatioText: String {
        guard originalBytes > 0, didCompress else { return "0%" }
        let saved = 1.0 - (Double(processedBytes) / Double(originalBytes))
        let pct = Int(round(saved * 100))
        return pct > 0 ? "-\(pct)%" : "0%"
    }

    var currentThroughputKBps: Double {
        let mult = useRGBMode ? 3.0 : 1.0
        return (fps * Double(chunkSize) * mult) / 1024.0
    }

    var remainingSeconds: Int {
        guard !activeQueue.isEmpty else { return 0 }
        let step = useRGBMode ? 3.0 : 1.0
        let left = Double(max(0, activeQueue.count - currentDisplayFrameNumber))
        return Int(ceil(left / max(1.0, fps * step)))
    }

    func addLog(_ tr: String, tone: LogTone = .normal) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        consoleLogs.append(LogEntry(timestamp: formatter.string(from: Date()), tr: tr, tone: tone))
        if consoleLogs.count > 80 { consoleLogs.removeFirst(consoleLogs.count - 80) }
    }

    func prepare(text: String, filename: String? = nil) {
        let name = (filename ?? selectedFilename).trimmingCharacters(in: .whitespacesAndNewlines)
        prepare(data: Data(text.utf8), filename: name.isEmpty ? "signal.txt" : name)
    }

    func prepare(data: Data, filename: String) {
        stop()
        rawData = data
        let cleaned = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedFilename = cleaned.isEmpty ? "signal.txt" : cleaned
        originalBytes = data.count
        isFinished = false
        isReplayMode = false
        elapsedSeconds = 0.0
        addLog("YÜKLENDİ: \(selectedFilename) (\(data.count) B)")
        rebuildPackets()
    }

    func renameFile(to newName: String) {
        let cleaned = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != selectedFilename else { return }
        let oldName = selectedFilename
        selectedFilename = cleaned
        addLog("AD DEĞİŞTİ: \(oldName) → \(cleaned)")
        rebuildPackets()
    }

    func loadFromClipboard() -> String? {
        if let str = UIPasteboard.general.string, !str.isEmpty, let data = str.data(using: .utf8) {
            prepare(data: data, filename: "clipboard.txt")
            return str
        }
        addLog("PANO BOŞ VEYA METİN YOK", tone: .error)
        return nil
    }

    func rebuildPackets() {
        guard let data = rawData else { return }
        stop()

        let digest = SHA256.hash(data: data)
        let fullHash = digest.map { String(format: "%02x", $0) }.joined()
        sha256Full = fullHash.uppercased()
        sha256Short = String(fullHash.prefix(12)).uppercased()

        var workingData = data
        var compressedFlag = false
        if useCompression, let comp = compressLZFSE(data), comp.count < data.count {
            workingData = comp
            compressedFlag = true
        }
        didCompress = compressedFlag

        let trimmedPass = encryptionPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        var encryptedFlag = false
        if !trimmedPass.isEmpty, let sealed = encryptAESGCM(workingData, password: trimmedPass) {
            workingData = sealed
            encryptedFlag = true
        }
        isEncrypted = encryptedFlag
        processedBytes = workingData.count

        let chars = Array(workingData.base64EncodedString())
        let step = max(60, min(400, chunkSize))
        let dataCount = max(1, Int(ceil(Double(chars.count) / Double(step))))

        var generated: [LumenPacket] = [
            LumenPacket(
                type: "meta", index: 0, total: dataCount, filename: selectedFilename,
                payload: "PILOT|SIZE:\(originalBytes)|FEC:\(useParity ? "XOR5" : "NONE")|RGB:\(useRGBMode ? "1" : "0")",
                sha256: fullHash, compressed: compressedFlag, encrypted: encryptedFlag
            )
        ]

        var parityGroup: [Data] = []
        var pCount = 0

        for i in 0..<dataCount {
            let start = i * step
            let end = min(start + step, chars.count)
            let chunkStr = String(chars[start..<end])
            generated.append(LumenPacket(
                type: "data", index: i + 1, total: dataCount, filename: selectedFilename,
                payload: chunkStr, sha256: nil, compressed: compressedFlag, encrypted: encryptedFlag
            ))

            if useParity, let chunkBytes = chunkStr.data(using: .utf8) {
                parityGroup.append(chunkBytes)
                if parityGroup.count == 5 || i == dataCount - 1 {
                    pCount += 1
                    generated.append(LumenPacket(
                        type: "parity", index: pCount, total: dataCount, filename: selectedFilename,
                        payload: computeXOR(parityGroup).base64EncodedString(),
                        sha256: nil, compressed: compressedFlag, encrypted: encryptedFlag
                    ))
                    parityGroup.removeAll()
                }
            }
        }

        parityCount = pCount
        packets = generated
        activeQueue = Array(0..<generated.count)
        sentIndices.removeAll()
        queuePosition = 0
        isFinished = false
        isReplayMode = false
        elapsedSeconds = 0.0
        addLog("HAZIR: \(generated.count) KARE • \(step)B • \(useRGBMode ? "RGB-3x" : "MONO")")
        updateCurrentQR()
    }

    private func computeXOR(_ chunks: [Data]) -> Data {
        guard let maxLen = chunks.map(\.count).max(), maxLen > 0 else { return Data() }
        var result = [UInt8](repeating: 0, count: maxLen)
        for chunk in chunks {
            let bytes = [UInt8](chunk)
            for i in 0..<bytes.count { result[i] ^= bytes[i] }
        }
        return Data(result)
    }

    func toggleStream() {
        if isStreaming || countdownValue > 0 || isCalibrating { stop() } else { startStreaming() }
    }

    func startStreaming(bypassCountdown: Bool = false) {
        guard !activeQueue.isEmpty else { return }
        stopCalibration()

        if countdownEnabled && !bypassCountdown && !isStreaming && countdownValue == 0 {
            countdownValue = 3
            addLog("GERİ SAYIM: 3…", tone: .ok)
            countdownTimer?.invalidate()
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
                Task { @MainActor in
                    guard let self else { t.invalidate(); return }
                    if self.countdownValue > 1 {
                        self.countdownValue -= 1
                    } else {
                        t.invalidate()
                        self.countdownTimer = nil
                        self.countdownValue = 0
                        self.startStreaming(bypassCountdown: true)
                    }
                }
            }
            return
        }

        if isFinished || queuePosition >= activeQueue.count - 1 {
            queuePosition = 0
            sentIndices.removeAll()
            isFinished = false
            elapsedSeconds = 0.0
            updateCurrentQR()
        }

        isStreaming = true
        timer?.invalidate()
        addLog("YAYIN BAŞLADI @ \(Int(fps)) FPS", tone: .success)

        let interval = 1.0 / max(1.0, fps)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isStreaming, !self.activeQueue.isEmpty else { return }
                self.elapsedSeconds += interval
                let step = self.useRGBMode ? 3 : 1
                let endIdx = min(self.activeQueue.count, self.queuePosition + step)
                for p in self.queuePosition..<endIdx { self.sentIndices.insert(self.activeQueue[p]) }

                if self.queuePosition + step >= self.activeQueue.count {
                    if self.loopEnabled && !self.isReplayMode {
                        self.queuePosition = 0
                        self.sentIndices.removeAll()
                        self.updateCurrentQR()
                    } else {
                        self.stop(logPause: false)
                        self.isFinished = true
                        self.addLog("YAYIN TAMAMLANDI", tone: .success)
                    }
                } else {
                    self.queuePosition += step
                    self.updateCurrentQR()
                }
            }
        }
    }

    func startCalibration() {
        stop(logPause: false)
        isCalibrating = true
        let steps = [5, 10, 15, 20]
        var tick = 0
        let showStep: () -> Void = { [weak self] in
            guard let self else { return }
            let speed = steps[min(steps.count - 1, tick / 4)]
            let pkt = LumenPacket(
                type: "cal", index: tick + 1, total: 16, filename: "CAL",
                payload: "LUMENDROP_CAL|FPS:\(speed)|CHUNK:\(self.chunkSize)|SEQ:\(tick)",
                sha256: nil, compressed: false, encrypted: false
            )
            if let data = try? JSONEncoder().encode(pkt) {
                self.currentQRImage = self.generateMonochromeQRCode(from: data, scale: 12, context: self.context, filter: self.qrFilter)
            }
        }
        showStep()
        calibrationTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isCalibrating else { return }
                tick += 1
                if tick >= 16 {
                    self.stopCalibration()
                    self.updateCurrentQR()
                    return
                }
                showStep()
            }
        }
    }

    func stopCalibration() {
        isCalibrating = false
        calibrationTimer?.invalidate()
        calibrationTimer = nil
    }

    func startSelectiveReplay(input: String) {
        let parsed = parseFrameRanges(input)
        let valid = parsed.compactMap { num in packets.firstIndex(where: { $0.type == "data" && $0.index == num }) }
        guard !valid.isEmpty else { addLog("TEKRAR HATASI: GEÇERSİZ ARALIK", tone: .error); return }
        stop(logPause: false)
        activeQueue = valid
        sentIndices.removeAll()
        queuePosition = 0
        isFinished = false
        isReplayMode = true
        updateCurrentQR()
        startStreaming(bypassCountdown: true)
    }

    func clearReplayMode() {
        stop(logPause: false)
        activeQueue = Array(0..<packets.count)
        sentIndices.removeAll()
        queuePosition = 0
        isFinished = false
        isReplayMode = false
        updateCurrentQR()
    }

    func stop(logPause: Bool = true) {
        countdownTimer?.invalidate(); countdownTimer = nil; countdownValue = 0
        stopCalibration()
        if isStreaming && logPause { addLog("YAYIN DURDURULDU", tone: .error) }
        isStreaming = false
        timer?.invalidate(); timer = nil
    }

    func resetToStart() {
        stop(logPause: false)
        queuePosition = 0; sentIndices.removeAll(); isFinished = false; elapsedSeconds = 0.0
        updateCurrentQR()
    }

    func exportGIF() -> URL? {
        guard !activeQueue.isEmpty else { return nil }
        isExportingGIF = true
        let base = (selectedFilename as NSString).deletingPathExtension.replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(base.isEmpty ? "lumendrop" : base).gif")
        let queueCopy = activeQueue, packetsCopy = packets, delay = 1.0 / max(1.0, fps), rgbMode = useRGBMode
        let ctx = CIContext(), filter = CIFilter.qrCodeGenerator()
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, queueCopy.count, nil) else {
            isExportingGIF = false; return nil
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFLoopCount as String: 0]] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFDelayTime as String: delay]] as CFDictionary
        var pos = 0, written = 0
        while pos < queueCopy.count {
            let img: UIImage?
            if rgbMode {
                let pR = packetsCopy[queueCopy[pos]]
                let pG = pos + 1 < queueCopy.count ? packetsCopy[queueCopy[pos + 1]] : nil
                let pB = pos + 2 < queueCopy.count ? packetsCopy[queueCopy[pos + 2]] : nil
                img = generateRGBQRCode(red: pR, green: pG, blue: pB, scale: 8, context: ctx, filter: filter)
                pos += 3
            } else {
                let pkt = packetsCopy[queueCopy[pos]]
                img = (try? JSONEncoder().encode(pkt)).flatMap { generateMonochromeQRCode(from: $0, scale: 10, context: ctx, filter: filter) }
                pos += 1
            }
            if let cg = img?.cgImage { CGImageDestinationAddImage(dest, cg, frameProps); written += 1 }
        }
        let ok = written > 0 && CGImageDestinationFinalize(dest)
        isExportingGIF = false
        return ok ? url : nil
    }

    private func parseFrameRanges(_ text: String) -> [Int] {
        var res: [Int] = []
        for part in text.split(separator: ",") {
            let t = part.trimmingCharacters(in: .whitespaces)
            if t.contains("-") {
                let b = t.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if b.count == 2, b[0] <= b[1] { res.append(contentsOf: b[0]...b[1]) }
            } else if let n = Int(t) { res.append(n) }
        }
        return Array(Set(res)).sorted()
    }

    private func updateCurrentQR() {
        if useRGBMode {
            guard activeQueue.indices.contains(queuePosition) else { currentQRImage = nil; return }
            let pR = packets[activeQueue[queuePosition]]
            let pG = activeQueue.indices.contains(queuePosition + 1) ? packets[activeQueue[queuePosition + 1]] : nil
            let pB = activeQueue.indices.contains(queuePosition + 2) ? packets[activeQueue[queuePosition + 2]] : nil
            currentQRImage = generateRGBQRCode(red: pR, green: pG, blue: pB, scale: 10, context: context, filter: qrFilter)
            return
        }
        guard let pkt = currentPacket, let jsonData = try? JSONEncoder().encode(pkt) else { currentQRImage = nil; return }
        currentQRImage = generateMonochromeQRCode(from: jsonData, scale: 12, context: context, filter: qrFilter)
    }

    private func generateMonochromeQRCode(from data: Data, scale: CGFloat, context: CIContext, filter: CIFilter) -> UIImage? {
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let rawQR = filter.outputImage else { return nil }
        let cf = CIFilter.falseColor()
        cf.inputImage = rawQR
        cf.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        cf.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
        let scaled = (cf.outputImage ?? rawQR).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func generateRGBQRCode(red: LumenPacket, green: LumenPacket?, blue: LumenPacket?, scale: CGFloat, context: CIContext, filter: CIFilter) -> UIImage? {
        func makeColored(_ pkt: LumenPacket?, r: CGFloat, g: CGFloat, b: CGFloat) -> CIImage? {
            guard let pkt, let data = try? JSONEncoder().encode(pkt) else { return nil }
            filter.setValue(data, forKey: "inputMessage")
            filter.setValue("L", forKey: "inputCorrectionLevel")
            guard let raw = filter.outputImage else { return nil }
            let cf = CIFilter.falseColor()
            cf.inputImage = raw
            cf.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            cf.color1 = CIColor(red: r, green: g, blue: b, alpha: 1)
            return cf.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        guard let rImg = makeColored(red, r: 1, g: 0, b: 0) else { return nil }
        var combined = rImg
        if let gImg = makeColored(green, r: 0, g: 1, b: 0) {
            let addG = CIFilter.additionCompositing(); addG.inputImage = gImg; addG.backgroundImage = combined
            if let out = addG.outputImage { combined = out }
        }
        if let bImg = makeColored(blue, r: 0, g: 0, b: 1) {
            let addB = CIFilter.additionCompositing(); addB.inputImage = bImg; addB.backgroundImage = combined
            if let out = addB.outputImage { combined = out }
        }
        guard let cg = context.createCGImage(combined, from: combined.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func compressLZFSE(_ data: Data) -> Data? { try? (data as NSData).compressed(using: .lzfse) as Data }

    private func encryptAESGCM(_ data: Data, password: String) -> Data? {
        let key = SymmetricKey(data: SHA256.hash(data: Data(password.utf8)))
        return try? AES.GCM.seal(data, using: key).combined
    }
}

// MARK: - Alıcı (RX)
@MainActor
final class LumenRXModel: ObservableObject {
    @Published var filename: String = "—"
    @Published var expectedTotal: Int = 0
    @Published var receivedChunks: [Int: String] = [:]
    @Published var parityChunks: [Int: Data] = [:]
    @Published var expectedSHA256: String?
    @Published var isCompressed: Bool = false
    @Published var isEncrypted: Bool = false
    @Published var decryptPassword: String = ""
    @Published var decodedText: String = ""
    @Published var decodedData: Data?
    @Published var previewImage: UIImage?
    @Published var previewPDF: PDFDocument?
    @Published var hexPreview: String = ""
    @Published var recoveredCount: Int = 0
    @Published var scanCount: Int = 0
    @Published var cameraActive: Bool = false
    @Published var status: String = "KAMERA BEKLENİYOR"
    @Published var lastRawPreview: String = ""
    @Published var calibrationSamples: [Int] = []
    @Published var calibrationAdvice: String = ""
    @Published var recommendedFPS: Double = 10
    @Published var recommendedChunkSize: Int = 180
    @Published var recommendedParity: Bool = true

    private var lastCalTimestamp: TimeInterval?
    private var seenPacketKeys: Set<String> = []

    func consume(raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return }
        let packet: LumenPacket
        if let lumen = try? JSONDecoder().decode(LumenPacket.self, from: data) { packet = lumen }
        else if let legacy = try? JSONDecoder().decode(LegacyDropPacket.self, from: data) { packet = legacy.asLumenPacket() }
        else { return }

        seenPacketKeys.insert("\(packet.type)-\(packet.index)-\(packet.payload.hashValue)")
        scanCount += 1
        lastRawPreview = String(trimmed.prefix(80))

        switch packet.type {
        case "cal":
            let now = Date().timeIntervalSinceReferenceDate
            if let prev = lastCalTimestamp, (now - prev) > 0.01 && (now - prev) < 2.0 {
                calibrationSamples.append(Int(round(1.0 / (now - prev))))
            }
            lastCalTimestamp = now
            status = "KALİBRASYON QR #\(packet.index)/\(packet.total)"
            if packet.index >= packet.total { evaluateCalibration() }
        case "meta":
            filename = packet.filename
            if packet.total > 0 { expectedTotal = packet.total }
            if let h = packet.sha256, !h.isEmpty { expectedSHA256 = h.lowercased() }
            isCompressed = packet.compressed; isEncrypted = packet.encrypted
            status = "PİLOT ALINDI (\(packet.total) KARE)"
        case "data":
            filename = packet.filename
            if packet.total > 0 { expectedTotal = packet.total }
            isCompressed = packet.compressed; isEncrypted = packet.encrypted
            if receivedChunks[packet.index] == nil { receivedChunks[packet.index] = packet.payload }
            status = "VERİ #\(packet.index) • \(receivedChunks.count)/\(expectedTotal)"
        case "parity":
            filename = packet.filename
            if packet.total > 0 { expectedTotal = packet.total }
            isCompressed = packet.compressed; isEncrypted = packet.encrypted
            if parityChunks[packet.index] == nil, let pData = Data(base64Encoded: packet.payload) { parityChunks[packet.index] = pData }
            status = "XOR #\(packet.index) • \(receivedChunks.count)/\(expectedTotal)"
        default: break
        }
    }

    func evaluateCalibration() {
        guard !calibrationSamples.isEmpty else {
            calibrationAdvice = "ÖLÇÜM YOK — KALİBRASYON BAŞLAT"
            return
        }
        let avgFPS = Double(calibrationSamples.reduce(0, +)) / Double(calibrationSamples.count)
        let minFPS = calibrationSamples.min() ?? Int(avgFPS)
        let maxFPS = calibrationSamples.max() ?? Int(avgFPS)

        if avgFPS < 7.0 {
            recommendedFPS = 6; recommendedChunkSize = 140; recommendedParity = true
            calibrationAdvice = "ORT \(Int(avgFPS)) FPS → 6 FPS • 140 B • XOR AÇIK"
        } else if avgFPS > 15.0 && (maxFPS - minFPS) > 4 {
            recommendedFPS = 10; recommendedChunkSize = 160; recommendedParity = true
            calibrationAdvice = "KARARSIZ (\(minFPS)-\(maxFPS) FPS) → 10 FPS • 160 B • XOR AÇIK"
        } else {
            recommendedFPS = min(14, max(8, round(avgFPS))); recommendedChunkSize = 180; recommendedParity = true
            calibrationAdvice = "İDEAL AYAR: \(Int(recommendedFPS)) FPS • 180 B • XOR AÇIK"
        }
        status = calibrationAdvice
    }

    var missingIndices: [Int] {
        guard expectedTotal > 0 else { return [] }
        return (1...expectedTotal).filter { receivedChunks[$0] == nil }
    }

    fileprivate func missingText(lang: AppLang) -> String {
        guard expectedTotal > 0 else { return "—" }
        let m = missingIndices
        return m.isEmpty ? L(lang, tr: "EKSİK YOK", en: "NONE MISSING") : m.map(String.init).joined(separator: ", ")
    }

    private func recoverMissingWithXOR() {
        guard expectedTotal > 0, !parityChunks.isEmpty else { return }
        var recovered = 0
        for (parityIndex, parityData) in parityChunks {
            let groupEnd = min(expectedTotal, parityIndex * 5)
            let groupStart = max(1, (parityIndex - 1) * 5 + 1)
            let indices = Array(groupStart...groupEnd)
            let missing = indices.filter { receivedChunks[$0] == nil }
            guard missing.count == 1, let missingIdx = missing.first else { continue }
            let present = indices.compactMap { idx -> [UInt8]? in
                guard idx != missingIdx, let s = receivedChunks[idx], let d = s.data(using: .utf8) else { return nil }
                return [UInt8](d)
            }
            guard present.count == indices.count - 1 else { continue }
            let xorBytes = [UInt8](parityData)
            let maxLen = max(xorBytes.count, present.map(\.count).max() ?? 0)
            var out = [UInt8](repeating: 0, count: maxLen)
            for i in 0..<xorBytes.count { out[i] ^= xorBytes[i] }
            for b in present { for i in 0..<b.count { out[i] ^= b[i] } }
            let trimmed = Data(out).prefix(while: { $0 != 0 })
            if let str = String(data: trimmed, encoding: .utf8), !str.isEmpty {
                receivedChunks[missingIdx] = str; recovered += 1
            }
        }
        recoveredCount += recovered
    }

    func assemble() {
        recoverMissingWithXOR()
        guard expectedTotal > 0 else { status = "PAKET BEKLENİYOR"; return }
        guard missingIndices.isEmpty else { status = "EKSİK KARE: \(missingIndices.map(String.init).joined(separator: ", "))"; return }
        let ordered = (1...expectedTotal).compactMap { receivedChunks[$0] }.joined()
        guard var working = Data(base64Encoded: ordered) else { status = "BASE64 HATASI"; return }

        if isEncrypted {
            let pass = decryptPassword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pass.isEmpty, let dec = decryptAESGCM(working, password: pass) else { status = "AES-256 PAROLA HATALI"; return }
            working = dec
        }
        if isCompressed, let decomp = decompressLZFSE(working) { working = decomp }

        let actualHash = SHA256.hash(data: working).map { String(format: "%02x", $0) }.joined()
        let ok = (expectedSHA256 == nil) || (actualHash == expectedSHA256)
        decodedData = working
        previewImage = UIImage(data: working)
        previewPDF = PDFDocument(data: working)
        hexPreview = working.prefix(192).map { String(format: "%02X", $0) }.joined(separator: " ")
        decodedText = (previewImage == nil && previewPDF == nil) ? (String(data: working, encoding: .utf8) ?? "") : ""
        status = ok ? "SHA-256 DOĞRULANDI" : "SHA-256 UYUŞMADI"
    }

    func copyToClipboard() {
        if !decodedText.isEmpty { UIPasteboard.general.string = decodedText; status = "METİN KOPYALANDI" }
        else if let img = previewImage { UIPasteboard.general.image = img; status = "GÖRSEL KOPYALANDI" }
        else if let data = decodedData { UIPasteboard.general.string = data.base64EncodedString(); status = "BASE64 KOPYALANDI" }
    }

    func exportFile() -> URL? {
        guard let data = decodedData else { return nil }
        let safe = filename.replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(safe.isEmpty ? "received.bin" : safe)
        try? data.write(to: url, options: .atomic)
        return url
    }

    func reset() {
        receivedChunks.removeAll(); parityChunks.removeAll(); seenPacketKeys.removeAll()
        expectedTotal = 0; expectedSHA256 = nil; decodedText = ""; decodedData = nil
        previewImage = nil; previewPDF = nil; hexPreview = ""; recoveredCount = 0; scanCount = 0
        lastRawPreview = ""; calibrationSamples.removeAll(); calibrationAdvice = ""; lastCalTimestamp = nil
        status = cameraActive ? "QR AKIŞI DİNLENİYOR" : "SIFIRLANDI"
    }

    private func decryptAESGCM(_ data: Data, password: String) -> Data? {
        let key = SymmetricKey(data: SHA256.hash(data: Data(password.utf8)))
        guard let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }

    private func decompressLZFSE(_ data: Data) -> Data? { try? (data as NSData).decompressed(using: .lzfse) as Data }
}

// MARK: - PDF Önizleme Bileşeni
private struct PDFKitView: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.document = document
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.backgroundColor = UIColor(white: 0.08, alpha: 1.0)
        return pdfView
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document !== document {
            uiView.document = document
        }
    }
}

// MARK: - Kamera Tarayıcı (Yön Düzeltmeli)
private final class LumenScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onStateChange: ((Bool, String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "lumendrop.ipad.scanner.queue")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var configured = false
    private var isMutatingSession = false
    private var lastEmitTime: TimeInterval = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRuntimeError(_:)),
            name: AVCaptureSession.runtimeErrorNotification,
            object: session
        )
        requestAndConfigure()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        requestAndConfigure()
        view.setNeedsLayout()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer?.frame = view.bounds
        applyVideoRotation()
        CATransaction.commit()
    }

    private func applyVideoRotation() {
        guard let conn = previewLayer?.connection else { return }
        let angle: CGFloat
        if let orientation = view.window?.windowScene?.interfaceOrientation {
            switch orientation {
            case .portrait: angle = 90
            case .landscapeLeft: angle = 180
            case .landscapeRight: angle = 0
            case .portraitUpsideDown: angle = 270
            default: angle = 0
            }
        } else {
            angle = 0
        }
        if conn.isVideoRotationAngleSupported(angle) {
            conn.videoRotationAngle = angle
        }
    }

    @objc private func handleRuntimeError(_ note: Notification) {
        let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(false, "KAMERA HATASI: \(err?.code ?? -1)")
        }
    }

    private func requestAndConfigure() {
        #if targetEnvironment(simulator)
        onStateChange?(false, "SİMÜLATÖRDE KAMERA YOK")
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self else { return }
                    ok ? self.configureSession() : self.onStateChange?(false, "KAMERA İZNİ YOK")
                }
            }
        default: onStateChange?(false, "AYARLAR > GİZLİLİK > KAMERA")
        }
        #endif
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self, !self.isMutatingSession else { return }
            if self.configured {
                if !self.session.isRunning { self.session.startRunning() }
                let run = self.session.isRunning
                DispatchQueue.main.async {
                    self.onStateChange?(run, run ? "QR AKIŞI DİNLENİYOR" : "BEKLEMEDE")
                    self.view.setNeedsLayout()
                }
                return
            }

            self.isMutatingSession = true
            defer { self.isMutatingSession = false }

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async { self.onStateChange?(false, "KAMERA AÇILAMADI") }
                return
            }

            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(.medium) { self.session.sessionPreset = .medium }
            if self.session.canAddInput(input) { self.session.addInput(input) }
            let output = AVCaptureMetadataOutput()
            if self.session.canAddOutput(output) {
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
            }
            self.session.commitConfiguration()
            self.configured = true

            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: self.session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = self.view.bounds
                self.view.layer.insertSublayer(layer, at: 0)
                self.previewLayer = layer
                self.view.setNeedsLayout()
            }

            self.session.startRunning()
            let run = self.session.isRunning
            DispatchQueue.main.async { self.onStateChange?(run, run ? "QR AKIŞI DİNLENİYOR" : "BAŞLATILAMADI") }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        let now = Date().timeIntervalSinceReferenceDate
        if now - lastEmitTime < 0.03 { return }
        for obj in metadataObjects {
            if let code = obj as? AVMetadataMachineReadableCodeObject, code.type == .qr, let str = code.stringValue {
                lastEmitTime = now
                onCode?(str)
            }
        }
    }
}

private struct LumenScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onStateChange: (Bool, String) -> Void
    func makeUIViewController(context: Context) -> LumenScannerVC {
        let vc = LumenScannerVC()
        vc.onCode = onCode
        vc.onStateChange = onStateChange
        return vc
    }
    func updateUIViewController(_ uiViewController: LumenScannerVC, context: Context) {
        uiViewController.onCode = onCode
        uiViewController.onStateChange = onStateChange
        uiViewController.view.setNeedsLayout()
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - iPadOS Ana Arayüz
struct ContentView: View {
    @State private var lang: AppLang = .tr
    @State private var mode = 0
    @State private var isZen = false
    @StateObject private var tx = LumenDropiPadEngine()
    @StateObject private var rx = LumenRXModel()
    @State private var draftText = "LumenDrop iPadOS hazır. Sağlı-sollu split aktif."
    @State private var replayInput = ""
    @State private var showImporter = false
    @State private var exportedFileURL: URL?
    @State private var showShareSheet = false

    private let liveGreen = Color(red: 0.15, green: 0.90, blue: 0.42)
    private let alertRed = Color(red: 0.90, green: 0.14, blue: 0.11)
    private let warnYellow = Color(red: 1.0, green: 0.84, blue: 0.16)

    var body: some View {
        GeometryReader { proxy in
            let useSideBySide = proxy.size.width >= 760
            let leftWidth = max(320, min(proxy.size.width * 0.46, proxy.size.height - 140))

            ZStack {
                Color.black.ignoresSafeArea()
                PixelGrid().ignoresSafeArea()

                if isZen {
                    zenView
                } else {
                    VStack(spacing: 10) {
                        topBar
                        modeBar

                        if mode == 0 {
                            transmitPanel(useSideBySide: useSideBySide, leftWidth: leftWidth)
                        } else {
                            receivePanel(useSideBySide: useSideBySide, leftWidth: leftWidth)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { tx.prepare(text: draftText, filename: "signal.txt") }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result, url.startAccessingSecurityScopedResource(), let data = try? Data(contentsOf: url) {
                defer { url.stopAccessingSecurityScopedResource() }
                tx.prepare(data: data, filename: url.lastPathComponent)
            }
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = exportedFileURL { ActivityView(items: [url]) }
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            PixelLogo().frame(width: 20, height: 20)
            Text("LUMENDROP").font(.system(size: 14, weight: .black, design: .monospaced)).foregroundColor(.white)
            Text("IPADOS")
                .font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(.white)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            Spacer()
            Button { lang = lang.next } label: {
                Text(lang == .tr ? "TR" : "EN")
                    .font(.system(size: 9.5, weight: .black, design: .monospaced)).foregroundColor(.white)
                    .padding(.horizontal, 7).padding(.vertical, 5)
                    .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            }.buttonStyle(.plain)
            Button { withAnimation { isZen = true } } label: {
                Text(L(lang, tr: "TAM EKRAN", en: "ZEN"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundColor(.white)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            }.buttonStyle(.plain)
        }
        .padding(10).background(Color.black).overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
    }

    private var modeBar: some View {
        HStack(spacing: 0) {
            modeButton(title: L(lang, tr: "YAYIN (TX)", en: "TX"), tag: 0)
            modeButton(title: L(lang, tr: "ALICI (RX)", en: "RX"), tag: 1)
        }
        .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
    }

    private func modeButton(title: String, tag: Int) -> some View {
        Button { withAnimation(.easeInOut(duration: 0.16)) { mode = tag } } label: {
            Text(title)
                .font(.system(size: 11, weight: .black, design: .monospaced))
                .frame(maxWidth: .infinity).padding(.vertical, 9)
                .background(mode == tag ? Color.white : Color.black)
                .foregroundColor(mode == tag ? .black : Color(white: 0.65))
        }.buttonStyle(.plain)
    }

    private func transmitPanel(useSideBySide: Bool, leftWidth: CGFloat) -> some View {
        Group {
            if useSideBySide {
                HStack(alignment: .top, spacing: 12) {
                    txLeftQRCard.frame(width: leftWidth)
                    ScrollView { txRightConsoleAndHeatmapCard }.frame(maxWidth: .infinity)
                }
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        txLeftQRCard
                        txRightConsoleAndHeatmapCard
                    }
                }
            }
        }
    }

    private var txLeftQRCard: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                let pktType = tx.currentPacket?.type
                let isPilotFrame = pktType == "meta"
                let isParityFrame = pktType == "parity"
                let baseState = tx.isCalibrating ? "KALİBRASYON" : (tx.isStreaming ? "YAYINDA" : (tx.countdownValue > 0 ? "HAZIRLANIYOR" : (tx.isFinished ? "TAMAMLANDI" : "BEKLEMEDE")))
                let stateText = isParityFrame ? "\(baseState) [XOR]" : baseState
                let stateColor: Color = isParityFrame ? liveGreen : (tx.isStreaming ? liveGreen : ((tx.countdownValue > 0 || tx.isCalibrating) ? warnYellow : alertRed))
                StatusPulse(title: stateText, color: stateColor)

                if isPilotFrame {
                    Text("[PILOT]")
                        .font(.system(size: 9, weight: .black, design: .monospaced)).foregroundColor(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color(white: 0.16)).overlay(Rectangle().stroke(Color(white: 0.45), lineWidth: 1))
                }
                Spacer()
                Text("KARE \(tx.currentDisplayFrameNumber)/\(tx.activeQueue.count) • ~\(tx.remainingSeconds)S")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundColor(Color(white: 0.8))
            }

            ZStack {
                Color.black
                if tx.countdownValue > 0 {
                    Text("\(tx.countdownValue)").font(.system(size: 96, weight: .black, design: .monospaced)).foregroundColor(.white)
                } else if let img = tx.currentQRImage {
                    Image(uiImage: img).interpolation(.none).resizable().scaledToFit().padding(14)
                } else {
                    Text("VERİ YOK").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundColor(Color(white: 0.45))
                }
                CornerBrackets(color: tx.isStreaming ? .white : Color(white: 0.35), arm: 16, thick: 2)
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: .infinity)

            PixelProgressBar(ratio: tx.progressRatio, percent: tx.progressPercent)

            HStack(spacing: 8) {
                let isActive = tx.isStreaming || tx.countdownValue > 0
                Button { tx.toggleStream() } label: {
                    Text(isActive ? "■ DURDUR" : (tx.isFinished ? "▶ TEKRAR" : "▶ BAŞLAT"))
                        .font(.system(size: 11.5, weight: .black, design: .monospaced))
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(isActive ? alertRed : Color.white)
                        .foregroundColor(isActive ? .white : .black)
                }.buttonStyle(.plain)

                Button {
                    if let url = tx.exportGIF() { exportedFileURL = url; showShareSheet = true }
                } label: {
                    Text(tx.isExportingGIF ? "GIF..." : "GIF KAYDET")
                        .font(.system(size: 10.5, weight: .black, design: .monospaced))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(Color.white).foregroundColor(.black)
                }.buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                Button { tx.resetToStart() } label: {
                    Text("BAŞA DÖN").font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundColor(.white)
                        .frame(maxWidth: .infinity).padding(.vertical, 7).overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                }.buttonStyle(.plain)
                Button { tx.startCalibration() } label: {
                    Text("KALİBRASYON").font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundColor(warnYellow)
                        .frame(maxWidth: .infinity).padding(.vertical, 7).overlay(Rectangle().stroke(warnYellow.opacity(0.5), lineWidth: 1))
                }.buttonStyle(.plain)
            }
        }
        .padding(12).background(Color.black).overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
    }

    private var txRightConsoleAndHeatmapCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                TextField("signal.txt", text: $tx.selectedFilename)
                    .font(.system(size: 11, weight: .bold, design: .monospaced)).padding(7)
                    .background(Color(white: 0.08)).overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))
                Button { tx.renameFile(to: tx.selectedFilename) } label: {
                    Text("ADLANDIR").font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundColor(.white)
                        .padding(.horizontal, 9).padding(.vertical, 8).overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
                }.buttonStyle(.plain)
            }

            TextEditor(text: $draftText)
                .font(.system(size: 11, design: .monospaced)).scrollContentBackground(.hidden).frame(height: 64)
                .padding(4).background(Color(white: 0.08)).overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))

            HStack(spacing: 8) {
                Button { tx.prepare(text: draftText) } label: {
                    Text("UYGULA").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(.white)
                        .frame(maxWidth: .infinity).padding(.vertical, 8).overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
                }.buttonStyle(.plain)
                Button { if let c = tx.loadFromClipboard() { draftText = c } } label: {
                    Text("YAPIŞTIR").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(.white)
                        .frame(maxWidth: .infinity).padding(.vertical, 8).overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
                }.buttonStyle(.plain)
                Button { showImporter = true } label: {
                    Text("DOSYA SEÇ").font(.system(size: 10, weight: .bold, design: .monospaced))
                        .frame(maxWidth: .infinity).padding(.vertical, 8).background(Color.white).foregroundColor(.black)
                }.buttonStyle(.plain)
            }

            Text("\(tx.originalBytes) B → \(tx.processedBytes) B (\(tx.compressionRatioText)) • XOR:\(tx.parityCount) • \(String(format: "%.1f", tx.currentThroughputKBps)) KB/S")
                .font(.system(size: 9, design: .monospaced)).foregroundColor(Color(white: 0.6))

            PixelCheck(isOn: $tx.useCompression, label: "LZFSE SIKIŞTIRMA", activeColor: liveGreen) { tx.rebuildPackets() }
            PixelCheck(isOn: $tx.useParity, label: "XOR PARITY (5+1)", activeColor: liveGreen) { tx.rebuildPackets() }
            PixelCheck(isOn: $tx.useRGBMode, label: "RGB 3X KANAL", activeColor: liveGreen) { tx.rebuildPackets() }
            PixelCheck(isOn: $tx.loopEnabled, label: "DÖNGÜ (LOOP)", activeColor: liveGreen) {}
            PixelCheck(isOn: $tx.countdownEnabled, label: "3-2-1 GERİ SAYIM", activeColor: liveGreen) {}

            HStack {
                Text("HIZ (FPS)").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(.white)
                Spacer()
                Text("\(Int(tx.fps)) FPS").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(.white)
                StepBox(
                    onMinus: { tx.fps = max(1, tx.fps - 1); if tx.isStreaming { tx.startStreaming(bypassCountdown: true) } },
                    onPlus: { tx.fps = min(20, tx.fps + 1); if tx.isStreaming { tx.startStreaming(bypassCountdown: true) } }
                )
            }

            HStack {
                Text("PARÇA BOYUTU").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(.white)
                Spacer()
                Text("\(tx.chunkSize) B").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(.white)
                StepBox(
                    onMinus: { tx.chunkSize = max(60, tx.chunkSize - 10); tx.rebuildPackets() },
                    onPlus: { tx.chunkSize = min(400, tx.chunkSize + 10); tx.rebuildPackets() }
                )
            }

            SecureField("AES-256 Parola (Boş = şifresiz)", text: $tx.encryptionPassword)
                .font(.system(size: 11, design: .monospaced)).padding(7)
                .background(Color(white: 0.08)).overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                .onChange(of: tx.encryptionPassword) { _, _ in tx.rebuildPackets() }

            HStack(spacing: 6) {
                TextField("Eksik kare: 1-5,9", text: $replayInput)
                    .font(.system(size: 10.5, design: .monospaced)).padding(7)
                    .background(Color(white: 0.08)).overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                Button { tx.startSelectiveReplay(input: replayInput) } label: {
                    Text("YAYINLA").font(.system(size: 9.5, weight: .black, design: .monospaced))
                        .padding(.horizontal, 12).padding(.vertical, 8).background(Color.white).foregroundColor(.black)
                }.buttonStyle(.plain)
                if tx.isReplayMode {
                    Button { tx.clearReplayMode() } label: {
                        Text("İPTAL").font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundColor(alertRed)
                            .padding(.horizontal, 8).padding(.vertical, 8).overlay(Rectangle().stroke(alertRed.opacity(0.6), lineWidth: 1))
                    }.buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("// ISI HARİTASI / PAKET MATRİSİ (\(tx.packets.count))")
                        .font(.system(size: 9, weight: .black, design: .monospaced)).foregroundColor(Color(white: 0.7))
                    Spacer()
                    Text("%\(tx.progressPercent)").font(.system(size: 9.5, weight: .black, design: .monospaced)).foregroundColor(liveGreen)
                }
                PacketStrip(
                    packets: tx.packets,
                    current: tx.currentPacket.flatMap { p in tx.packets.firstIndex(where: { $0.id == p.id }) },
                    sent: tx.sentIndices,
                    parityColor: liveGreen
                )
            }

            if !tx.consoleLogs.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(tx.consoleLogs.suffix(8)) { entry in
                        let c: Color = switch entry.tone {
                        case .normal: Color(white: 0.65)
                        case .ok: warnYellow
                        case .error: alertRed
                        case .success: liveGreen
                        }
                        Text("[\(entry.timestamp)] \(entry.tr)")
                            .font(.system(size: 8.8, design: .monospaced)).foregroundColor(c).lineLimit(1)
                    }
                }
                .padding(7).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.06)).overlay(Rectangle().stroke(Color(white: 0.2), lineWidth: 1))
            }
        }
        .padding(12).background(Color.black).overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
    }

    private func receivePanel(useSideBySide: Bool, leftWidth: CGFloat) -> some View {
        Group {
            if useSideBySide {
                HStack(alignment: .top, spacing: 12) {
                    rxCameraCard.frame(width: leftWidth)
                    ScrollView { rxControlsAndPreviewCard }.frame(maxWidth: .infinity)
                }
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        rxCameraCard
                        rxControlsAndPreviewCard
                    }
                }
            }
        }
    }

    private var rxCameraCard: some View {
        ZStack {
            Color.black
            LumenScannerView(
                onCode: { raw in rx.consume(raw: raw) },
                onStateChange: { active, msg in rx.cameraActive = active; rx.status = msg }
            )
            CornerBrackets(color: rx.cameraActive ? liveGreen : Color(white: 0.35), arm: 20, thick: 2)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: .infinity).clipped()
        .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
    }

    private var rxControlsAndPreviewCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            StatusPulse(title: rx.status, color: rx.cameraActive ? warnYellow : Color(white: 0.6))
            Text("DOSYA: \(rx.filename) • \(rx.receivedChunks.count)/\(rx.expectedTotal) • XOR: \(rx.parityChunks.count) • TARAMA: \(rx.scanCount)")
                .font(.system(size: 10, design: .monospaced)).foregroundColor(.white)
            Text("EKSİK: \(rx.missingText(lang: lang)) • KURTARILAN: \(rx.recoveredCount)")
                .font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(Color(white: 0.65))

            SecureField("AES-256 Parola (varsa)", text: $rx.decryptPassword)
                .font(.system(size: 11, design: .monospaced)).padding(7)
                .background(Color(white: 0.08)).overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))

            HStack(spacing: 8) {
                Button { rx.assemble() } label: {
                    Text("BİRLEŞTİR").font(.system(size: 10, weight: .black, design: .monospaced))
                        .frame(maxWidth: .infinity).padding(.vertical, 9).background(Color.white).foregroundColor(.black)
                }.buttonStyle(.plain)
                Button { rx.reset() } label: {
                    Text("SIFIRLA").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(alertRed)
                        .padding(.horizontal, 14).padding(.vertical, 9).overlay(Rectangle().stroke(alertRed.opacity(0.6), lineWidth: 1))
                }.buttonStyle(.plain)
            }

            if !rx.calibrationAdvice.isEmpty {
                Text(rx.calibrationAdvice)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(rx.calibrationAdvice.contains("İDEAL AYAR") ? liveGreen : warnYellow)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(white: 0.06))
                    .overlay(Rectangle().stroke(warnYellow.opacity(0.5), lineWidth: 1))
            }
            
            if let data = rx.decodedData {
                VStack(alignment: .leading, spacing: 8) {
                    Text("ÖNİZLEME • \(rx.filename.uppercased()) (\(data.count) B)")
                        .font(.system(size: 9.5, weight: .black, design: .monospaced)).foregroundColor(liveGreen)
                    if let img = rx.previewImage {
                        Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 240)
                    } else if let pdf = rx.previewPDF {
                        VStack(spacing: 6) {
                            PDFKitView(document: pdf)
                                .frame(height: 360)
                                .frame(maxWidth: .infinity)
                                .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1))
                            Text("\(pdf.pageCount) \(L(lang, tr: "SAYFA", en: "PAGES")) • PDF")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(Color(white: 0.6))
                        }
                    } else if !rx.decodedText.isEmpty {
                        Text(rx.decodedText).font(.system(size: 10.5, design: .monospaced)).foregroundColor(.white)
                    } else {
                        Text(rx.hexPreview).font(.system(size: 9.5, design: .monospaced)).foregroundColor(Color(white: 0.8))
                    }
                    HStack(spacing: 8) {
                        Button { rx.copyToClipboard() } label: {
                            Text("PANOYA KOPYALA").font(.system(size: 10, weight: .black, design: .monospaced)).foregroundColor(.white)
                                .frame(maxWidth: .infinity).padding(.vertical, 9).background(Color(white: 0.16))
                        }.buttonStyle(.plain)
                        Button {
                            if let url = rx.exportFile() { exportedFileURL = url; showShareSheet = true }
                        } label: {
                            Text("KAYDET / PAYLAŞ").font(.system(size: 10, weight: .black, design: .monospaced))
                                .frame(maxWidth: .infinity).padding(.vertical, 9).background(liveGreen).foregroundColor(.black)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(10).background(Color(white: 0.07)).overlay(Rectangle().stroke(liveGreen.opacity(0.45), lineWidth: 1))
            }
        }
        .padding(12).background(Color.black).overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
    }

    private var zenView: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                if let img = tx.currentQRImage {
                    Image(uiImage: img).interpolation(.none).resizable().scaledToFit().padding(24)
                }
                PixelProgressBar(ratio: tx.progressRatio, percent: tx.progressPercent).padding(.horizontal, 24)
                HStack(spacing: 12) {
                    Button { tx.toggleStream() } label: {
                        Text(tx.isStreaming ? "DURDUR" : "BAŞLAT")
                            .font(.system(size: 11, weight: .black, design: .monospaced))
                            .padding(.horizontal, 18).padding(.vertical, 9).background(Color.white).foregroundColor(.black)
                    }.buttonStyle(.plain)
                    Button { withAnimation { isZen = false } } label: {
                        Text("ÇIK")
                            .font(.system(size: 11, weight: .black, design: .monospaced)).foregroundColor(.white)
                            .padding(.horizontal, 18).padding(.vertical, 9).overlay(Rectangle().stroke(Color.white, lineWidth: 1.5))
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Piksel Bileşenleri
private struct PixelProgressBar: View {
    let ratio: Double; let percent: Int
    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { geo in
                let segments = 28, gap: CGFloat = 2
                let segW = max(2, (geo.size.width - CGFloat(segments - 1) * gap) / CGFloat(segments))
                let filled = Int(round(max(0, min(1, ratio)) * Double(segments)))
                HStack(spacing: gap) {
                    ForEach(0..<segments, id: \.self) { i in
                        Rectangle().fill(i < filled ? Color.white : Color(white: 0.2)).frame(width: segW, height: geo.size.height)
                    }
                }
            }.frame(height: 10)
            Text("%\(percent)").font(.system(size: 9.5, weight: .black, design: .monospaced)).foregroundColor(Color(white: 0.85)).frame(width: 38, alignment: .trailing)
        }
    }
}

private struct StepBox: View {
    let onMinus: () -> Void; let onPlus: () -> Void
    var body: some View {
        HStack(spacing: 0) {
            Button(action: onMinus) { Text("−").font(.system(size: 13, weight: .black, design: .monospaced)).frame(width: 30, height: 26).foregroundColor(.white) }.buttonStyle(.plain)
            Rectangle().fill(Color(white: 0.25)).frame(width: 1, height: 26)
            Button(action: onPlus) { Text("+").font(.system(size: 13, weight: .black, design: .monospaced)).frame(width: 30, height: 26).foregroundColor(.white) }.buttonStyle(.plain)
        }
        .background(Color(white: 0.08)).overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
    }
}

private struct StatusPulse: View {
    let title: String; let color: Color
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.45)) { ctx in
            let expanded = (Int(ctx.date.timeIntervalSinceReferenceDate / 0.45) % 2 == 0)
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8).scaleEffect(expanded ? 1.25 : 0.55)
                Text(title).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(color)
            }
        }
    }
}

private struct PixelCheck: View {
    @Binding var isOn: Bool; let label: String; let activeColor: Color; var action: () -> Void
    var body: some View {
        Button { withAnimation(.easeInOut(duration: 0.12)) { isOn.toggle() }; action() } label: {
            HStack(spacing: 8) {
                Text(isOn ? "[X]" : "[ ]").font(.system(size: 11, weight: .black, design: .monospaced)).foregroundColor(isOn ? activeColor : Color(white: 0.5))
                Text(label).font(.system(size: 10.5, weight: .bold, design: .monospaced)).foregroundColor(isOn ? .white : Color(white: 0.65))
                Spacer()
            }
        }.buttonStyle(.plain)
    }
}

private struct PacketStrip: View {
    let packets: [LumenPacket]; let current: Int?; let sent: Set<Int>; let parityColor: Color
    private let cols = 24, gap: CGFloat = 2, cellHeight: CGFloat = 10
    var body: some View {
        let count = packets.count
        let rows = max(1, Int(ceil(Double(max(1, count)) / Double(cols))))
        Canvas { ctx, size in
            let w = max(3, (size.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
            for i in 0..<count {
                let rect = CGRect(x: CGFloat(i % cols) * (w + gap), y: CGFloat(i / cols) * (cellHeight + gap), width: w, height: cellHeight)
                let color: Color = current == i ? Color(red: 1.0, green: 0.84, blue: 0.16) : (packets[i].type == "parity" ? parityColor : (sent.contains(i) ? .white : Color(white: 0.18)))
                ctx.fill(Path(rect), with: .color(color))
            }
        }.frame(height: CGFloat(rows) * cellHeight + CGFloat(max(0, rows - 1)) * gap)
    }
}

private struct CornerBrackets: View {
    let color: Color; let arm: CGFloat; let thick: CGFloat
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            Path { p in
                p.move(to: .init(x: 0, y: arm)); p.addLine(to: .zero); p.addLine(to: .init(x: arm, y: 0))
                p.move(to: .init(x: w - arm, y: 0)); p.addLine(to: .init(x: w, y: 0)); p.addLine(to: .init(x: w, y: arm))
                p.move(to: .init(x: 0, y: h - arm)); p.addLine(to: .init(x: 0, y: h)); p.addLine(to: .init(x: arm, y: h))
                p.move(to: .init(x: w - arm, y: h)); p.addLine(to: .init(x: w, y: h)); p.addLine(to: .init(x: w, y: h - arm))
            }.stroke(color, lineWidth: thick)
        }
    }
}

private struct PixelLogo: View {
    private let grid = [[1,1,0,1,1],[1,0,1,0,1],[0,1,1,1,0],[1,0,1,0,1],[1,1,0,1,1]]
    var body: some View {
        VStack(spacing: 1) {
            ForEach(0..<5, id: \.self) { r in
                HStack(spacing: 1) {
                    ForEach(0..<5, id: \.self) { c in Rectangle().fill(grid[r][c] == 1 ? Color.white : Color.clear) }
                }
            }
        }
    }
}

private struct PixelGrid: View {
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 24
            var x: CGFloat = 0
            while x < size.width {
                var p = Path(); p.move(to: .init(x: x, y: 0)); p.addLine(to: .init(x: x, y: size.height))
                ctx.stroke(p, with: .color(Color.white.opacity(0.04)), lineWidth: 0.5); x += step
            }
            var y: CGFloat = 0
            while y < size.height {
                var p = Path(); p.move(to: .init(x: 0, y: y)); p.addLine(to: .init(x: size.width, y: y))
                ctx.stroke(p, with: .color(Color.white.opacity(0.04)), lineWidth: 0.5); y += step
            }
        }
    }
}
