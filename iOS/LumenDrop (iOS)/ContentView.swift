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

// MARK: - Paket Modelleri (macOS LumenPacket + Legacy DropPacket)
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
    case ok       // Sarı
    case error    // Kırmızı
    case success  // Yeşil
}

struct LogEntry: Identifiable {
    let id = UUID()
    let timestamp: String
    let tr: String
    let tone: LogTone
}

// MARK: - iOS Verici Motoru (macOS LumenDropEngine uyumlu)
@MainActor
final class LumenDropIOSEngine: ObservableObject {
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

    // Ayarlar
    @Published var fps: Double = 10.0
    @Published var chunkSize: Int = 180
    @Published var useCompression: Bool = true
    @Published var useParity: Bool = true
    @Published var useRGBMode: Bool = false
    @Published var loopEnabled: Bool = false
    @Published var countdownEnabled: Bool = false
    @Published var encryptionPassword: String = ""

    // Dosya İstatistikleri & Telemetri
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
        guard packets.indices.contains(idx) else { return nil }
        return packets[idx]
    }

    var currentDisplayFrameNumber: Int {
        guard !activeQueue.isEmpty else { return 0 }
        return min(activeQueue.count, queuePosition + 1)
    }

    var progressRatio: Double {
        guard !activeQueue.isEmpty else { return 0 }
        if isFinished { return 1.0 }
        return max(0.0, min(1.0, Double(sentIndices.count) / Double(activeQueue.count)))
    }

    var progressPercent: Int {
        Int(round(progressRatio * 100.0))
    }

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
        let ts = formatter.string(from: Date())
        consoleLogs.append(LogEntry(timestamp: ts, tr: tr, tone: tone))
        if consoleLogs.count > 80 {
            consoleLogs.removeFirst(consoleLogs.count - 80)
        }
    }

    func prepare(text: String, filename: String? = nil) {
        let name = (filename ?? selectedFilename).trimmingCharacters(in: .whitespacesAndNewlines)
        prepare(data: Data(text.utf8), filename: name.isEmpty ? "signal.txt" : name)
    }

    func prepare(data: Data, filename: String) {
        stop()
        self.rawData = data
        let cleaned = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        self.selectedFilename = cleaned.isEmpty ? "signal.txt" : cleaned
        self.originalBytes = data.count
        self.isFinished = false
        self.isReplayMode = false
        self.elapsedSeconds = 0.0
        addLog("YÜKLENDİ: \(self.selectedFilename) (\(data.count) B)")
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
        self.sha256Full = fullHash.uppercased()
        self.sha256Short = String(fullHash.prefix(12)).uppercased()

        var workingData = data
        var compressedFlag = false
        if useCompression, let comp = compressLZFSE(data), comp.count < data.count {
            workingData = comp
            compressedFlag = true
        }
        self.didCompress = compressedFlag

        let trimmedPass = encryptionPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        var encryptedFlag = false
        if !trimmedPass.isEmpty, let sealed = encryptAESGCM(workingData, password: trimmedPass) {
            workingData = sealed
            encryptedFlag = true
        }
        self.isEncrypted = encryptedFlag
        self.processedBytes = workingData.count

        let chars = Array(workingData.base64EncodedString())
        let step = max(60, min(400, chunkSize))
        let dataCount = max(1, Int(ceil(Double(chars.count) / Double(step))))

        var generated: [LumenPacket] = []
        var parityGroup: [Data] = []
        var pCount = 0

        generated.append(LumenPacket(
            type: "meta",
            index: 0,
            total: dataCount,
            filename: selectedFilename,
            payload: "PILOT|SIZE:\(originalBytes)|FEC:\(useParity ? "XOR5" : "NONE")|RGB:\(useRGBMode ? "1" : "0")",
            sha256: fullHash,
            compressed: compressedFlag,
            encrypted: encryptedFlag
        ))

        for i in 0..<dataCount {
            let start = i * step
            let end = min(start + step, chars.count)
            let chunkStr = String(chars[start..<end])
            generated.append(LumenPacket(
                type: "data",
                index: i + 1,
                total: dataCount,
                filename: selectedFilename,
                payload: chunkStr,
                sha256: nil,
                compressed: compressedFlag,
                encrypted: encryptedFlag
            ))

            if useParity, let chunkBytes = chunkStr.data(using: .utf8) {
                parityGroup.append(chunkBytes)
                if parityGroup.count == 5 || i == dataCount - 1 {
                    let xorData = computeXOR(parityGroup)
                    pCount += 1
                    generated.append(LumenPacket(
                        type: "parity",
                        index: pCount,
                        total: dataCount,
                        filename: selectedFilename,
                        payload: xorData.base64EncodedString(),
                        sha256: nil,
                        compressed: compressedFlag,
                        encrypted: encryptedFlag
                    ))
                    parityGroup.removeAll()
                }
            }
        }

        self.parityCount = pCount
        self.packets = generated
        self.activeQueue = Array(0..<generated.count)
        self.sentIndices.removeAll()
        self.queuePosition = 0
        self.isFinished = false
        self.isReplayMode = false
        self.elapsedSeconds = 0.0

        let modeTR = useRGBMode ? "RGB-3x" : "MONO"
        addLog("HAZIR: \(generated.count) KARE • \(step)B • \(modeTR) • SIK:\(compressedFlag ? "AÇIK" : "KAPALI") • ŞİF:\(encryptedFlag ? "AES" : "KAPALI")")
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
        if isStreaming || countdownValue > 0 || isCalibrating {
            stop()
        } else {
            startStreaming()
        }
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
                        self.addLog("GERİ SAYIM: \(self.countdownValue)…", tone: .ok)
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
        addLog("YAYIN BAŞLADI @ \(Int(fps)) FPS (\(useRGBMode ? "RGB 3x" : "MONO"))", tone: .success)

        let interval = 1.0 / max(1.0, fps)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isStreaming, !self.activeQueue.isEmpty else { return }

                self.elapsedSeconds += interval
                let step = self.useRGBMode ? 3 : 1
                let endIdx = min(self.activeQueue.count, self.queuePosition + step)

                for p in self.queuePosition..<endIdx {
                    self.sentIndices.insert(self.activeQueue[p])
                }

                if self.useRGBMode {
                    self.addLog("[\(self.queuePosition + 1)-\(endIdx)/\(self.activeQueue.count)] RGB OK", tone: .ok)
                } else if let pkt = self.currentPacket {
                    let tag = pkt.type == "meta" ? "PILOT" : (pkt.type == "parity" ? "XOR" : "\(pkt.payload.count)B")
                    self.addLog(
                        "[\(self.currentDisplayFrameNumber)/\(self.activeQueue.count)] \(tag) OK",
                        tone: pkt.type == "parity" ? .success : .ok
                    )
                }

                if self.queuePosition + step >= self.activeQueue.count {
                    if self.loopEnabled && !self.isReplayMode {
                        self.queuePosition = 0
                        self.sentIndices.removeAll()
                        self.updateCurrentQR()
                        self.addLog("DÖNGÜ: BAŞA SARILDI", tone: .ok)
                    } else {
                        self.stop(logPause: false)
                        self.isFinished = true
                        self.addLog("YAYIN TAMAMLANDI (\(self.activeQueue.count) KARE)", tone: .success)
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
        var stepIdx = 0
        var tick = 0
        addLog("KALİBRASYON BAŞLADI", tone: .ok)

        let showStep: () -> Void = { [weak self] in
            guard let self else { return }
            let speed = steps[stepIdx]
            let pkt = LumenPacket(
                type: "cal",
                index: tick + 1,
                total: 16,
                filename: "CAL",
                payload: "LUMENDROP_CAL|FPS:\(speed)|CHUNK:\(self.chunkSize)|SEQ:\(tick)",
                sha256: nil,
                compressed: false,
                encrypted: false
            )
            if let data = try? JSONEncoder().encode(pkt) {
                self.currentQRImage = self.generateMonochromeQRCode(
                    from: data,
                    scale: 12,
                    context: self.context,
                    filter: self.qrFilter
                )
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
                    self.addLog("KALİBRASYON TAMAMLANDI", tone: .success)
                    return
                }
                stepIdx = min(steps.count - 1, tick / 4)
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
        let validIndices = parsed.compactMap { frameNum -> Int? in
            packets.firstIndex(where: { $0.type == "data" && $0.index == frameNum })
        }
        guard !validIndices.isEmpty else {
            addLog("TEKRAR HATASI: GEÇERSİZ ARALIK", tone: .error)
            return
        }
        stop(logPause: false)
        self.activeQueue = validIndices
        self.sentIndices.removeAll()
        self.queuePosition = 0
        self.isFinished = false
        self.isReplayMode = true
        self.elapsedSeconds = 0.0
        addLog("TEKRAR KUYRUĞU: \(validIndices.count) KARE", tone: .ok)
        updateCurrentQR()
        startStreaming(bypassCountdown: true)
    }

    func clearReplayMode() {
        stop(logPause: false)
        self.activeQueue = Array(0..<packets.count)
        self.sentIndices.removeAll()
        self.queuePosition = 0
        self.isFinished = false
        self.isReplayMode = false
        self.elapsedSeconds = 0.0
        addLog("TEKRAR MODU TEMİZLENDİ")
        updateCurrentQR()
    }

    func stop(logPause: Bool = true) {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownValue = 0
        stopCalibration()
        if isStreaming && logPause {
            addLog("YAYIN DURDURULDU", tone: .error)
        }
        isStreaming = false
        timer?.invalidate()
        timer = nil
    }

    func resetToStart() {
        stop(logPause: false)
        queuePosition = 0
        sentIndices.removeAll()
        isFinished = false
        elapsedSeconds = 0.0
        addLog("1. KAREYE SIFIRLANDI")
        updateCurrentQR()
    }

    func exportGIF() -> URL? {
        guard !activeQueue.isEmpty else {
            addLog("GIF İÇİN PAKET YOK", tone: .error)
            return nil
        }
        isExportingGIF = true
        let baseName = (selectedFilename as NSString).deletingPathExtension
        let safeBase = baseName.replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeBase.isEmpty ? "lumendrop" : safeBase).gif")

        let queueCopy = activeQueue
        let packetsCopy = packets
        let frameDelay = 1.0 / max(1.0, fps)
        let rgbMode = useRGBMode

        addLog("GIF OLUŞTURULUYOR (\(queueCopy.count) KARE)...", tone: .ok)

        let ctx = CIContext()
        let filter = CIFilter.qrCodeGenerator()

        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.gif.identifier as CFString,
            queueCopy.count,
            nil
        ) else {
            isExportingGIF = false
            addLog("GIF KAYIT HATASI", tone: .error)
            return nil
        }

        let fileProps: [String: Any] = [
            kCGImagePropertyGIFDictionary as String: [
                kCGImagePropertyGIFLoopCount as String: 0
            ]
        ]
        let frameProps: [String: Any] = [
            kCGImagePropertyGIFDictionary as String: [
                kCGImagePropertyGIFDelayTime as String: frameDelay
            ]
        ]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)

        var pos = 0
        var written = 0
        while pos < queueCopy.count {
            let img: UIImage?
            if rgbMode {
                let pR = packetsCopy[queueCopy[pos]]
                let pG = (pos + 1 < queueCopy.count) ? packetsCopy[queueCopy[pos + 1]] : nil
                let pB = (pos + 2 < queueCopy.count) ? packetsCopy[queueCopy[pos + 2]] : nil
                img = generateRGBQRCode(red: pR, green: pG, blue: pB, scale: 8, context: ctx, filter: filter)
                pos += 3
            } else {
                let pkt = packetsCopy[queueCopy[pos]]
                if let jsonData = try? JSONEncoder().encode(pkt) {
                    img = generateMonochromeQRCode(from: jsonData, scale: 10, context: ctx, filter: filter)
                } else {
                    img = nil
                }
                pos += 1
            }

            if let cg = img?.cgImage {
                CGImageDestinationAddImage(dest, cg, frameProps as CFDictionary)
                written += 1
            }
        }

        let ok = written > 0 && CGImageDestinationFinalize(dest)
        isExportingGIF = false
        if ok {
            addLog("GIF KAYDEDİLDİ: \(url.lastPathComponent) (\(written) KARE)", tone: .success)
            return url
        } else {
            addLog("GIF TAMAMLANAMADI", tone: .error)
            return nil
        }
    }

    private func parseFrameRanges(_ text: String) -> [Int] {
        var result: [Int] = []
        for part in text.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("-") {
                let bounds = trimmed.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if bounds.count == 2, bounds[0] <= bounds[1] {
                    result.append(contentsOf: bounds[0]...bounds[1])
                }
            } else if let num = Int(trimmed) {
                result.append(num)
            }
        }
        return Array(Set(result)).sorted()
    }

    private func updateCurrentQR() {
        if useRGBMode {
            let pR = activeQueue.indices.contains(queuePosition) ? packets[activeQueue[queuePosition]] : nil
            let pG = activeQueue.indices.contains(queuePosition + 1) ? packets[activeQueue[queuePosition + 1]] : nil
            let pB = activeQueue.indices.contains(queuePosition + 2) ? packets[activeQueue[queuePosition + 2]] : nil
            guard let first = pR else { currentQRImage = nil; return }
            currentQRImage = generateRGBQRCode(red: first, green: pG, blue: pB, scale: 10, context: context, filter: qrFilter)
            return
        }
        guard let pkt = currentPacket,
              let jsonData = try? JSONEncoder().encode(pkt) else {
            currentQRImage = nil
            return
        }
        currentQRImage = generateMonochromeQRCode(from: jsonData, scale: 12, context: context, filter: qrFilter)
    }

    private func generateMonochromeQRCode(from data: Data, scale: CGFloat, context: CIContext, filter: CIFilter) -> UIImage? {
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let rawQR = filter.outputImage else { return nil }
        let colorFilter = CIFilter.falseColor()
        colorFilter.inputImage = rawQR
        colorFilter.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        colorFilter.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let colored = colorFilter.outputImage else { return nil }
        let scaled = colored.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImg)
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
            let addG = CIFilter.additionCompositing()
            addG.inputImage = gImg
            addG.backgroundImage = combined
            if let out = addG.outputImage { combined = out }
        }
        if let bImg = makeColored(blue, r: 0, g: 0, b: 1) {
            let addB = CIFilter.additionCompositing()
            addB.inputImage = bImg
            addB.backgroundImage = combined
            if let out = addB.outputImage { combined = out }
        }
        guard let cgImg = context.createCGImage(combined, from: combined.extent) else { return nil }
        return UIImage(cgImage: cgImg)
    }

    private func compressLZFSE(_ data: Data) -> Data? {
        try? (data as NSData).compressed(using: .lzfse) as Data
    }

    private func encryptAESGCM(_ data: Data, password: String) -> Data? {
        let key = SymmetricKey(data: SHA256.hash(data: Data(password.utf8)))
        guard let sealed = try? AES.GCM.seal(data, using: key) else { return nil }
        return sealed.combined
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

    // Kalibrasyon Analizi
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
        if let lumen = try? JSONDecoder().decode(LumenPacket.self, from: data) {
            packet = lumen
        } else if let legacy = try? JSONDecoder().decode(LegacyDropPacket.self, from: data) {
            packet = legacy.asLumenPacket()
        } else {
            return
        }

        let key = "\(packet.type)-\(packet.index)-\(packet.payload.hashValue)"
        let isNew = seenPacketKeys.insert(key).inserted
        scanCount += 1
        lastRawPreview = String(trimmed.prefix(80))

        switch packet.type {
        case "cal":
            let now = Date().timeIntervalSinceReferenceDate
            if let prev = lastCalTimestamp {
                let delta = now - prev
                if delta > 0.01 && delta < 2.0 {
                    calibrationSamples.append(Int(round(1.0 / delta)))
                }
            }
            lastCalTimestamp = now
            status = "KALİBRASYON QR #\(packet.index)/\(packet.total)"
            if packet.index >= packet.total {
                evaluateCalibration()
            }
        case "meta":
            filename = packet.filename
            if packet.total > 0 { expectedTotal = packet.total }
            if let h = packet.sha256, !h.isEmpty { expectedSHA256 = h.lowercased() }
            isCompressed = packet.compressed
            isEncrypted = packet.encrypted
            status = "PİLOT ALINDI (\(packet.total) KARE)"
        case "data":
            filename = packet.filename
            if packet.total > 0 { expectedTotal = packet.total }
            isCompressed = packet.compressed
            isEncrypted = packet.encrypted
            if receivedChunks[packet.index] == nil {
                receivedChunks[packet.index] = packet.payload
            }
            status = "VERİ #\(packet.index) • \(receivedChunks.count)/\(expectedTotal)"
        case "parity":
            filename = packet.filename
            if packet.total > 0 { expectedTotal = packet.total }
            isCompressed = packet.compressed
            isEncrypted = packet.encrypted
            if parityChunks[packet.index] == nil, let pData = Data(base64Encoded: packet.payload) {
                parityChunks[packet.index] = pData
            }
            status = "XOR #\(packet.index) • \(receivedChunks.count)/\(expectedTotal)"
        default:
            if isNew { status = "PAKET ALINDI" }
        }
    }

    func evaluateCalibration() {
        guard !calibrationSamples.isEmpty else {
            calibrationAdvice = "ÖLÇÜM YOK — MAC'TE KALİBRASYON BAŞLAT"
            return
        }
        let avgFPS = Double(calibrationSamples.reduce(0, +)) / Double(calibrationSamples.count)
        let minFPS = calibrationSamples.min() ?? Int(avgFPS)
        let maxFPS = calibrationSamples.max() ?? Int(avgFPS)

        if avgFPS < 7.0 {
            recommendedFPS = 6
            recommendedChunkSize = 140
            recommendedParity = true
            calibrationAdvice = "BU AYAR İDEAL DEĞİL (ORT \(Int(avgFPS)) FPS, \(minFPS)-\(maxFPS)) → 6 FPS • 140 B • XOR AÇIK"
        } else if avgFPS > 15.0 && (maxFPS - minFPS) > 4 {
            recommendedFPS = 10
            recommendedChunkSize = 160
            recommendedParity = true
            calibrationAdvice = "KARARSIZ OKUMA (\(minFPS)-\(maxFPS) FPS) → 10 FPS • 160 B • MONO • XOR AÇIK"
        } else {
            recommendedFPS = min(14, max(8, round(avgFPS)))
            recommendedChunkSize = 180
            recommendedParity = true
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
            let missingInGroup = indices.filter { receivedChunks[$0] == nil }
            guard missingInGroup.count == 1, let missingIdx = missingInGroup.first else { continue }

            let xorBytes = [UInt8](parityData)
            let presentDatas = indices.compactMap { idx -> [UInt8]? in
                guard idx != missingIdx, let str = receivedChunks[idx], let d = str.data(using: .utf8) else { return nil }
                return [UInt8](d)
            }
            guard presentDatas.count == indices.count - 1 else { continue }

            let maxLen = max(xorBytes.count, presentDatas.map(\.count).max() ?? 0)
            var out = [UInt8](repeating: 0, count: maxLen)
            for i in 0..<xorBytes.count { out[i] ^= xorBytes[i] }
            for bytes in presentDatas {
                for i in 0..<bytes.count { out[i] ^= bytes[i] }
            }

            let trimmed = Data(out).prefix(while: { $0 != 0 })
            if let str = String(data: trimmed, encoding: .utf8), !str.isEmpty {
                receivedChunks[missingIdx] = str
                recovered += 1
            }
        }
        recoveredCount += recovered
    }

    func assemble() {
        recoverMissingWithXOR()
        guard expectedTotal > 0 else { status = "PAKET BEKLENİYOR"; return }
        guard missingIndices.isEmpty else {
            status = "EKSİK KARE: \(missingIndices.map(String.init).joined(separator: ", "))"
            return
        }

        let ordered = (1...expectedTotal).compactMap { receivedChunks[$0] }.joined()
        guard var working = Data(base64Encoded: ordered) else {
            status = "BASE64 BİRLEŞTİRME HATASI"
            return
        }

        if isEncrypted {
            let pass = decryptPassword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pass.isEmpty, let dec = decryptAESGCM(working, password: pass) else {
                status = "AES-256 PAROLA HATALI"
                return
            }
            working = dec
        }

        if isCompressed, let decomp = decompressLZFSE(working) {
            working = decomp
        }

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
        if !decodedText.isEmpty {
            UIPasteboard.general.string = decodedText
            status = "METİN KOPYALANDI"
        } else if let img = previewImage {
            UIPasteboard.general.image = img
            status = "GÖRSEL KOPYALANDI"
        } else if let data = decodedData {
            UIPasteboard.general.string = data.base64EncodedString()
            status = "BASE64 KOPYALANDI"
        }
    }

    func exportFile() -> URL? {
        guard let data = decodedData else { return nil }
        let safeName = filename.replacingOccurrences(of: "/", with: "_")
        let targetName = safeName.isEmpty ? "received.bin" : safeName
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(targetName)
        try? data.write(to: url, options: .atomic)
        status = "KAYDEDİLDİ: \(targetName)"
        return url
    }

    func reset() {
        receivedChunks.removeAll()
        parityChunks.removeAll()
        seenPacketKeys.removeAll()
        expectedTotal = 0
        expectedSHA256 = nil
        decodedText = ""
        decodedData = nil
        previewImage = nil
        previewPDF = nil
        hexPreview = ""
        recoveredCount = 0
        scanCount = 0
        lastRawPreview = ""
        calibrationSamples.removeAll()
        calibrationAdvice = ""
        lastCalTimestamp = nil
        status = cameraActive ? "QR AKIŞI DİNLENİYOR" : "SIFIRLANDI"
    }

    private func decryptAESGCM(_ data: Data, password: String) -> Data? {
        let key = SymmetricKey(data: SHA256.hash(data: Data(password.utf8)))
        guard let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return plain
    }

    private func decompressLZFSE(_ data: Data) -> Data? {
        try? (data as NSData).decompressed(using: .lzfse) as Data
    }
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

// MARK: - Kamera Tarayıcı (AVCaptureMetadataOutput - Donma Korumalı)
private final class LumenScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onStateChange: ((Bool, String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "lumendrop.scanner.queue")
    private var metadataOutput: AVCaptureMetadataOutput?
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
        startRunningIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let side = max(view.bounds.width, view.bounds.height)
        previewLayer?.frame = CGRect(
            x: (view.bounds.width - side) * 0.5,
            y: (view.bounds.height - side) * 0.5,
            width: side,
            height: side
        )
        if let conn = previewLayer?.connection, conn.isVideoRotationAngleSupported(90) {
            conn.videoRotationAngle = 90
        }
        CATransaction.commit()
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
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self else { return }
                    ok ? self.configureSession() : self.onStateChange?(false, "KAMERA İZNİ REDDEDİLDİ")
                }
            }
        default:
            onStateChange?(false, "AYARLAR > GİZLİLİK > KAMERA")
        }
        #endif
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self, !self.isMutatingSession else { return }
            if self.configured {
                if !self.session.isRunning { self.session.startRunning() }
                let running = self.session.isRunning
                DispatchQueue.main.async {
                    self.onStateChange?(running, running ? "QR AKIŞI DİNLENİYOR" : "BEKLEMEDE")
                }
                return
            }

            self.isMutatingSession = true
            defer { self.isMutatingSession = false }

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async {
                    self.onStateChange?(false, "ARKA KAMERA AÇILAMADI")
                }
                return
            }

            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(.medium) { self.session.sessionPreset = .medium }
            if self.session.canAddInput(input) { self.session.addInput(input) }

            let output = AVCaptureMetadataOutput()
            if self.session.canAddOutput(output) {
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                if output.availableMetadataObjectTypes.contains(.qr) {
                    output.metadataObjectTypes = [.qr]
                }
                self.metadataOutput = output
            }
            self.session.commitConfiguration()
            self.configured = true

            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: self.session)
                layer.videoGravity = .resizeAspectFill
                let side = max(self.view.bounds.width, self.view.bounds.height)
                layer.frame = CGRect(
                    x: (self.view.bounds.width - side) * 0.5,
                    y: (self.view.bounds.height - side) * 0.5,
                    width: side,
                    height: side
                )
                self.view.layer.insertSublayer(layer, at: 0)
                self.previewLayer = layer
                self.view.setNeedsLayout()
            }

            self.session.startRunning()
            let running = self.session.isRunning
            DispatchQueue.main.async {
                self.onStateChange?(running, running ? "QR AKIŞI DİNLENİYOR" : "KAMERA BAŞLATILAMADI")
            }
        }
    }

    private func startRunningIfNeeded() {
        configureSession()
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        let now = Date().timeIntervalSinceReferenceDate
        if now - lastEmitTime < 0.03 { return }
        for obj in metadataObjects {
            if let code = obj as? AVMetadataMachineReadableCodeObject,
               code.type == .qr,
               let str = code.stringValue {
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
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Ana Arayüz
struct ContentView: View {
    @State private var lang: AppLang = .tr
    @State private var mode = 0
    @State private var isZen = false
    @State private var showAbout = false
    @StateObject private var tx = LumenDropIOSEngine()
    @StateObject private var rx = LumenRXModel()
    @State private var draftText = "LumenDrop hazır. Mac/iOS QR akışı test ediliyor."
    @State private var replayInput = ""
    @State private var showImporter = false
    @State private var exportedFileURL: URL?
    @State private var showShareSheet = false

    private let liveGreen = Color(red: 0.15, green: 0.90, blue: 0.42)
    private let alertRed = Color(red: 0.90, green: 0.14, blue: 0.11)
    private let warnYellow = Color(red: 1.0, green: 0.84, blue: 0.16)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PixelGrid().ignoresSafeArea()

            if isZen {
                zenView
            } else {
                VStack(spacing: 10) {
                    topBar
                    modeBar
                    ScrollView {
                        VStack(spacing: 10) {
                            transmitPanel
                                .opacity(mode == 0 ? 1 : 0)
                                .frame(height: mode == 0 ? nil : 0)
                                .clipped()

                            receivePanel
                                .opacity(mode == 1 ? 1 : 0)
                                .frame(height: mode == 1 ? nil : 0)
                                .clipped()
                        }
                        .padding(.bottom, 16)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { tx.prepare(text: draftText, filename: "signal.txt") }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result,
               url.startAccessingSecurityScopedResource(),
               let data = try? Data(contentsOf: url) {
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
            Text("LUMENDROP")
                .font(.system(size: 14, weight: .black, design: .monospaced))
                .foregroundColor(.white)
            Text("IOS")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            Spacer()
            Button {
                lang = lang.next
            } label: {
                Text(lang == .tr ? "TR" : "EN")
                    .font(.system(size: 9.5, weight: .black, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .foregroundColor(.white)
                    .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isZen = true }
            } label: {
                Text(L(lang, tr: "TAM EKRAN", en: "ZEN"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .foregroundColor(.white)
                    .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(Color.black)
        .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
    }

    private var modeBar: some View {
        HStack(spacing: 0) {
            modeButton(title: L(lang, tr: "YAYIN (TX)", en: "TX"), tag: 0)
            modeButton(title: L(lang, tr: "ALICI (RX)", en: "RX"), tag: 1)
        }
        .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
    }

    private func modeButton(title: String, tag: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { mode = tag }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .black, design: .monospaced))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(mode == tag ? Color.white : Color.black)
                .foregroundColor(mode == tag ? .black : Color(white: 0.65))
        }
        .buttonStyle(.plain)
    }

    private var transmitPanel: some View {
        VStack(spacing: 10) {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    let pktType = tx.currentPacket?.type
                    let isPilotFrame = pktType == "meta"
                    let isParityFrame = pktType == "parity"
                    let baseState = tx.isCalibrating
                        ? L(lang, tr: "KALİBRASYON", en: "CALIBRATION")
                        : (tx.isStreaming
                            ? L(lang, tr: "YAYINDA", en: "STREAMING")
                            : (tx.countdownValue > 0
                                ? L(lang, tr: "HAZIRLANIYOR", en: "COUNTDOWN")
                                : (tx.isFinished ? L(lang, tr: "TAMAMLANDI", en: "DONE") : L(lang, tr: "BEKLEMEDE", en: "IDLE"))))
                    let stateText = isParityFrame ? "\(baseState) [XOR]" : baseState
                    let stateColor: Color = isParityFrame ? liveGreen : (tx.isStreaming ? liveGreen : ((tx.countdownValue > 0 || tx.isCalibrating) ? warnYellow : alertRed))
                    StatusPulse(title: stateText, color: stateColor)

                    if isPilotFrame {
                        Text("[PILOT]")
                            .font(.system(size: 9, weight: .black, design: .monospaced))
                            .tracking(0.6)
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(white: 0.16))
                            .overlay(Rectangle().stroke(Color(white: 0.45), lineWidth: 1))
                    }

                    Spacer()
                    Text("\(L(lang, tr: "KARE", en: "FRAME")) \(tx.currentDisplayFrameNumber)/\(tx.activeQueue.count) • ~\(tx.remainingSeconds)S")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(white: 0.8))
                }

                ZStack {
                    Color.black
                    if tx.countdownValue > 0 {
                        Text("\(tx.countdownValue)")
                            .font(.system(size: 96, weight: .black, design: .monospaced))
                            .foregroundColor(.white)
                    } else if let img = tx.currentQRImage {
                        Image(uiImage: img)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .padding(18)
                    } else {
                        Text(L(lang, tr: "VERİ YOK", en: "NO DATA"))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(white: 0.45))
                    }
                    CornerBrackets(color: tx.isStreaming ? .white : Color(white: 0.35), arm: 16, thick: 2)
                }
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)

                PixelProgressBar(ratio: tx.progressRatio, percent: tx.progressPercent)

                HStack(spacing: 8) {
                    let isActive = tx.isStreaming || tx.countdownValue > 0
                    Button { tx.toggleStream() } label: {
                        HStack(spacing: 6) {
                            Text(isActive ? "■" : "▶")
                                .font(.system(size: 10, weight: .black, design: .monospaced))
                            Text(isActive
                                ? L(lang, tr: "DURDUR", en: "STOP")
                                : (tx.isFinished ? L(lang, tr: "TEKRAR YAYINLA", en: "REPLAY") : L(lang, tr: "BAŞLAT", en: "START")))
                                .font(.system(size: 11.5, weight: .black, design: .monospaced))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(isActive ? alertRed : Color.white)
                        .foregroundColor(isActive ? .white : .black)
                    }
                    .buttonStyle(.plain)

                    Button {
                        if let url = tx.exportGIF() {
                            exportedFileURL = url
                            showShareSheet = true
                        }
                    } label: {
                        Text(tx.isExportingGIF ? "GIF..." : L(lang, tr: "GIF KAYDET", en: "SAVE GIF"))
                            .font(.system(size: 10.5, weight: .black, design: .monospaced))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Color.white)
                            .foregroundColor(.black)
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 8) {
                    Button { tx.resetToStart() } label: {
                        Text(L(lang, tr: "BAŞA DÖN", en: "RESET"))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Button { tx.startCalibration() } label: {
                        Text(L(lang, tr: "KALİBRASYON", en: "CALIBRATE"))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .foregroundColor(warnYellow)
                            .overlay(Rectangle().stroke(warnYellow.opacity(0.5), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
            .background(Color.black)
            .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))

            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    TextField("signal.txt", text: $tx.selectedFilename)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(7)
                        .background(Color(white: 0.08))
                        .overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))
                    Button { tx.renameFile(to: tx.selectedFilename) } label: {
                        Text(L(lang, tr: "ADLANDIR", en: "RENAME"))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 8)
                            .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                TextEditor(text: $draftText)
                    .font(.system(size: 11, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .frame(height: 70)
                    .padding(4)
                    .background(Color(white: 0.08))
                    .overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))

                HStack(spacing: 8) {
                    Button { tx.prepare(text: draftText) } label: {
                        Text(L(lang, tr: "UYGULA", en: "APPLY"))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Button {
                        if let clip = tx.loadFromClipboard() { draftText = clip }
                    } label: {
                        Text(L(lang, tr: "YAPIŞTIR", en: "PASTE"))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Button { showImporter = true } label: {
                        Text(L(lang, tr: "DOSYA SEÇ", en: "PICK FILE"))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color.white)
                            .foregroundColor(.black)
                    }
                    .buttonStyle(.plain)
                }

                Text("\(tx.originalBytes) B → \(tx.processedBytes) B (\(tx.compressionRatioText)) • XOR:\(tx.parityCount) • \(String(format: "%.1f", tx.currentThroughputKBps)) KB/S")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Color(white: 0.6))

                PixelCheck(isOn: $tx.useCompression, label: L(lang, tr: "LZFSE SIKIŞTIRMA", en: "LZFSE COMPRESSION"), activeColor: liveGreen) { tx.rebuildPackets() }
                PixelCheck(isOn: $tx.useParity, label: "XOR PARITY (5+1)", activeColor: liveGreen) { tx.rebuildPackets() }
                PixelCheck(isOn: $tx.useRGBMode, label: L(lang, tr: "RGB 3X KANAL", en: "RGB 3X CHANNEL"), activeColor: liveGreen) { tx.rebuildPackets() }
                PixelCheck(isOn: $tx.loopEnabled, label: L(lang, tr: "DÖNGÜ (LOOP)", en: "LOOP"), activeColor: liveGreen) {}
                PixelCheck(isOn: $tx.countdownEnabled, label: L(lang, tr: "3-2-1 GERİ SAYIM", en: "3-2-1 COUNTDOWN"), activeColor: liveGreen) {}

                HStack {
                    Text(L(lang, tr: "HIZ (FPS)", en: "SPEED (FPS)"))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                    Spacer()
                    Text("\(Int(tx.fps)) FPS")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                    StepBox(
                        onMinus: {
                            tx.fps = max(1, tx.fps - 1)
                            if tx.isStreaming { tx.startStreaming(bypassCountdown: true) }
                        },
                        onPlus: {
                            tx.fps = min(20, tx.fps + 1)
                            if tx.isStreaming { tx.startStreaming(bypassCountdown: true) }
                        }
                    )
                }

                HStack {
                    Text(L(lang, tr: "PARÇA BOYUTU", en: "CHUNK SIZE"))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                    Spacer()
                    Text("\(tx.chunkSize) B")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                    StepBox(
                        onMinus: {
                            tx.chunkSize = max(60, tx.chunkSize - 10)
                            tx.rebuildPackets()
                        },
                        onPlus: {
                            tx.chunkSize = min(400, tx.chunkSize + 10)
                            tx.rebuildPackets()
                        }
                    )
                }

                Rectangle().fill(Color(white: 0.18)).frame(height: 1)

                VStack(alignment: .leading, spacing: 5) {
                    Text(L(lang, tr: "// AES-256 PAROLA (İSTEĞE BAĞLI)", en: "// AES-256 PASSWORD (OPTIONAL)"))
                        .font(.system(size: 9.5, weight: .black, design: .monospaced))
                        .foregroundColor(Color(white: 0.85))

                    SecureField(L(lang, tr: "Boş = şifresiz", en: "Empty = unencrypted"), text: $tx.encryptionPassword)
                        .font(.system(size: 11, design: .monospaced))
                        .padding(7)
                        .background(Color(white: 0.08))
                        .overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                        .onChange(of: tx.encryptionPassword) { _, _ in tx.rebuildPackets() }

                    if tx.hasEncryptionPassword {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(liveGreen)
                                .frame(width: 7, height: 7)
                            Text(L(lang, tr: "AES-256-GCM AKTİF", en: "AES-256-GCM ACTIVE"))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundColor(liveGreen)
                        }
                    }
                }

                Rectangle().fill(Color(white: 0.18)).frame(height: 1)

                VStack(alignment: .leading, spacing: 6) {
                    Text(L(lang, tr: "// EKSİK KARE TEKRARI", en: "// MISSING FRAME REPLAY"))
                        .font(.system(size: 9.5, weight: .black, design: .monospaced))
                        .foregroundColor(Color(white: 0.85))

                    HStack(spacing: 6) {
                        TextField(L(lang, tr: "Örn: 1-5,9", en: "Ex: 1-5,9"), text: $replayInput)
                            .font(.system(size: 10.5, design: .monospaced))
                            .padding(7)
                            .background(Color(white: 0.08))
                            .overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                        Button { tx.startSelectiveReplay(input: replayInput) } label: {
                            Text(L(lang, tr: "YAYINLA", en: "PUBLISH"))
                                .font(.system(size: 9.5, weight: .black, design: .monospaced))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color.white)
                                .foregroundColor(.black)
                        }
                        .buttonStyle(.plain)
                        if tx.isReplayMode {
                            Button { tx.clearReplayMode() } label: {
                                Text(L(lang, tr: "İPTAL", en: "CLEAR"))
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 8)
                                    .foregroundColor(alertRed)
                                    .overlay(Rectangle().stroke(alertRed.opacity(0.6), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { showAbout.toggle() }
                } label: {
                    Text(L(lang, tr: "[ HAKKIMIZDA / ÖNERİLER ]", en: "[ ABOUT / SUGGESTIONS ]"))
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .foregroundColor(.white)
                        .background(Color(white: 0.07))
                        .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1.2))
                }
                .buttonStyle(.plain)

                if showAbout {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("LUMENDROP • OPTİK QR AKTARIM")
                            .font(.system(size: 9.5, weight: .black, design: .monospaced))
                            .foregroundColor(liveGreen)
                        Text(L(lang,
                            tr: "• Parça boyutu 140-200 B aralığında kamera okuma kararlılığı artar.\n• XOR Parity (5+1) tek kare kaybında otomatik kurtarma sağlar.\n• AES-256-GCM için iki uçta aynı parolayı kullanın.",
                            en: "• Chunk size around 140-200 B improves camera lock.\n• XOR Parity (5+1) recovers a single dropped frame.\n• Use matching passwords on TX and RX for AES-256-GCM."))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Color(white: 0.75))
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(white: 0.05))
                    .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1))
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L(lang, tr: "// PAKET MATRİSİ (\(tx.packets.count))", en: "// PACKET MATRIX (\(tx.packets.count))"))
                            .font(.system(size: 9, weight: .black, design: .monospaced))
                            .foregroundColor(Color(white: 0.7))
                        Spacer()
                        Text("%\(tx.progressPercent)")
                            .font(.system(size: 9.5, weight: .black, design: .monospaced))
                            .foregroundColor(liveGreen)
                    }
                    PacketStrip(
                        packets: tx.packets,
                        current: tx.currentPacket.flatMap { p in tx.packets.firstIndex(where: { $0.id == p.id }) },
                        sent: tx.sentIndices,
                        parityColor: liveGreen
                    )
                }
                .padding(.top, 2)

                if !tx.consoleLogs.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(tx.consoleLogs.suffix(6)) { entry in
                            let c: Color = switch entry.tone {
                            case .normal: Color(white: 0.65)
                            case .ok: warnYellow
                            case .error: alertRed
                            case .success: liveGreen
                            }
                            Text("[\(entry.timestamp)] \(entry.tr)")
                                .font(.system(size: 8.8, design: .monospaced))
                                .foregroundColor(c)
                                .lineLimit(1)
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(white: 0.06))
                    .overlay(Rectangle().stroke(Color(white: 0.2), lineWidth: 1))
                }
            }
            .padding(12)
            .background(Color.black)
            .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
        }
    }

    private var receivePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                Color.black
                LumenScannerView(
                    onCode: { raw in rx.consume(raw: raw) },
                    onStateChange: { active, msg in
                        rx.cameraActive = active
                        rx.status = msg
                    }
                )
                CornerBrackets(color: rx.cameraActive ? liveGreen : Color(white: 0.35), arm: 20, thick: 2)
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .clipped()
            .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))

            VStack(alignment: .leading, spacing: 6) {
                StatusPulse(title: rx.status, color: rx.cameraActive ? warnYellow : Color(white: 0.6))
                Text("\(L(lang, tr: "DOSYA", en: "FILE")): \(rx.filename) • \(rx.receivedChunks.count)/\(rx.expectedTotal) • XOR: \(rx.parityChunks.count) • \(L(lang, tr: "TARAMA", en: "SCANS")): \(rx.scanCount)")
                    .font(.system(size: 10, design: .monospaced))
                Text("\(L(lang, tr: "EKSİK", en: "MISSING")): \(rx.missingText(lang: lang)) • \(L(lang, tr: "KURTARILAN", en: "RECOVERED")): \(rx.recoveredCount)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.65))

                if !rx.lastRawPreview.isEmpty {
                    Text("\(L(lang, tr: "SON QR", en: "LAST QR")): \(rx.lastRawPreview)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Color(white: 0.5))
                        .lineLimit(1)
                }

                SecureField(L(lang, tr: "AES-256 PAROLA (VARSA)", en: "AES-256 PASSWORD (IF ANY)"), text: $rx.decryptPassword)
                    .font(.system(size: 11, design: .monospaced))
                    .padding(7)
                    .background(Color(white: 0.08))
                    .overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))

                HStack(spacing: 8) {
                    Button { rx.assemble() } label: {
                        Text(L(lang, tr: "BİRLEŞTİR", en: "ASSEMBLE"))
                            .font(.system(size: 10, weight: .black, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color.white)
                            .foregroundColor(.black)
                    }
                    .buttonStyle(.plain)

                    Button { rx.reset() } label: {
                        Text(L(lang, tr: "SIFIRLA", en: "RESET"))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .foregroundColor(alertRed)
                            .overlay(Rectangle().stroke(alertRed.opacity(0.6), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                if !rx.calibrationAdvice.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(rx.calibrationAdvice)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(rx.calibrationAdvice.contains("İDEAL AYAR") ? liveGreen : warnYellow)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(white: 0.06))
                    .overlay(Rectangle().stroke(warnYellow.opacity(0.5), lineWidth: 1))
                }

                if let data = rx.decodedData {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("\(L(lang, tr: "ÖNİZLEME", en: "PREVIEW")) • \(rx.filename.uppercased())")
                                .font(.system(size: 9.5, weight: .black, design: .monospaced))
                                .foregroundColor(liveGreen)
                            Spacer()
                            Text("\(data.count) B")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundColor(Color(white: 0.7))
                        }

                        if let img = rx.previewImage {
                            VStack(spacing: 6) {
                                Image(uiImage: img)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxHeight: 240)
                                    .frame(maxWidth: .infinity)
                                    .background(Color(white: 0.06))
                                Text("\(Int(img.size.width))×\(Int(img.size.height)) PX")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundColor(Color(white: 0.6))
                            }
                        } else if let pdf = rx.previewPDF {
                            VStack(spacing: 6) {
                                PDFKitView(document: pdf)
                                    .frame(height: 320)
                                    .frame(maxWidth: .infinity)
                                    .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1))
                                Text("\(pdf.pageCount) \(L(lang, tr: "SAYFA", en: "PAGES")) • PDF")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundColor(Color(white: 0.6))
                            }
                        } else if !rx.decodedText.isEmpty {
                            ScrollView {
                                Text(rx.decodedText)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 220)
                        } else {
                            ScrollView {
                                Text(rx.hexPreview)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundColor(Color(white: 0.8))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 140)
                        }

                        HStack(spacing: 8) {
                            Button { rx.copyToClipboard() } label: {
                                Text(L(lang, tr: "PANOYA KOPYALA", en: "COPY"))
                                    .font(.system(size: 10, weight: .black, design: .monospaced))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(Color(white: 0.16))
                                    .foregroundColor(.white)
                                    .overlay(Rectangle().stroke(Color(white: 0.45), lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            Button {
                                if let url = rx.exportFile() {
                                    exportedFileURL = url
                                    showShareSheet = true
                                }
                            } label: {
                                Text(L(lang, tr: "KAYDET / PAYLAŞ", en: "SAVE / SHARE"))
                                    .font(.system(size: 10, weight: .black, design: .monospaced))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(liveGreen)
                                    .foregroundColor(.black)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(Color(white: 0.07))
                    .overlay(Rectangle().stroke(liveGreen.opacity(0.45), lineWidth: 1))
                }
            }
            .padding(12)
            .background(Color.black)
            .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1.5))
        }
    }

    private var zenView: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                if tx.countdownValue > 0 {
                    Text("\(tx.countdownValue)")
                        .font(.system(size: 120, weight: .black, design: .monospaced))
                        .foregroundColor(.white)
                } else if let img = tx.currentQRImage {
                    Image(uiImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(24)
                }

                PixelProgressBar(ratio: tx.progressRatio, percent: tx.progressPercent)
                    .padding(.horizontal, 24)

                HStack(spacing: 12) {
                    let isActive = tx.isStreaming || tx.countdownValue > 0
                    Button { tx.toggleStream() } label: {
                        HStack(spacing: 6) {
                            Text(isActive ? "■" : "▶")
                                .font(.system(size: 10, weight: .black, design: .monospaced))
                            Text(isActive
                                ? L(lang, tr: "DURDUR", en: "STOP")
                                : L(lang, tr: "BAŞLAT", en: "START"))
                                .font(.system(size: 11, weight: .black, design: .monospaced))
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(isActive ? alertRed : Color.white)
                        .foregroundColor(isActive ? .white : .black)
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { isZen = false }
                    } label: {
                        Text(L(lang, tr: "ÇIK", en: "EXIT"))
                            .font(.system(size: 11, weight: .black, design: .monospaced))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Color.black)
                            .foregroundColor(.white)
                            .overlay(Rectangle().stroke(Color.white, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Piksel Bileşenleri
private struct PixelProgressBar: View {
    let ratio: Double
    let percent: Int

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { geo in
                let segments = 28
                let gap: CGFloat = 2
                let segW = max(2, (geo.size.width - CGFloat(segments - 1) * gap) / CGFloat(segments))
                let filled = Int(round(max(0.0, min(1.0, ratio)) * Double(segments)))

                HStack(spacing: gap) {
                    ForEach(0..<segments, id: \.self) { i in
                        Rectangle()
                            .fill(i < filled ? Color.white : Color(white: 0.2))
                            .frame(width: segW, height: geo.size.height)
                    }
                }
            }
            .frame(height: 10)

            Text("%\(percent)")
                .font(.system(size: 9.5, weight: .black, design: .monospaced))
                .foregroundColor(Color(white: 0.85))
                .frame(width: 38, alignment: .trailing)
        }
    }
}

private struct StepBox: View {
    let onMinus: () -> Void
    let onPlus: () -> Void
    var body: some View {
        HStack(spacing: 0) {
            Button(action: onMinus) {
                Text("−")
                    .font(.system(size: 13, weight: .black, design: .monospaced))
                    .frame(width: 30, height: 26)
                    .foregroundColor(.white)
            }
            .buttonStyle(.plain)
            Rectangle().fill(Color(white: 0.25)).frame(width: 1, height: 26)
            Button(action: onPlus) {
                Text("+")
                    .font(.system(size: 13, weight: .black, design: .monospaced))
                    .frame(width: 30, height: 26)
                    .foregroundColor(.white)
            }
            .buttonStyle(.plain)
        }
        .background(Color(white: 0.08))
        .overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
    }
}

private struct StatusPulse: View {
    let title: String
    let color: Color

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.45)) { ctx in
            let tick = Int(ctx.date.timeIntervalSinceReferenceDate / 0.45)
            let expanded = (tick % 2 == 0)

            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .scaleEffect(expanded ? 1.25 : 0.55)
                    .opacity(expanded ? 1.0 : 0.2)
                    .animation(.easeInOut(duration: 0.32), value: expanded)
                Text(title)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(color)
            }
        }
    }
}

private struct PixelCheck: View {
    @Binding var isOn: Bool
    let label: String
    let activeColor: Color
    var action: () -> Void
    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.12)) { isOn.toggle() }
            action()
        } label: {
            HStack(spacing: 8) {
                Text(isOn ? "[X]" : "[ ]")
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .foregroundColor(isOn ? activeColor : Color(white: 0.5))
                Text(label)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(isOn ? .white : Color(white: 0.65))
                Spacer()
            }
        }
        .buttonStyle(.plain)
    }
}

private struct PacketStrip: View {
    let packets: [LumenPacket]
    let current: Int?
    let sent: Set<Int>
    let parityColor: Color

    private let cols = 24
    private let gap: CGFloat = 2
    private let cellHeight: CGFloat = 10

    var body: some View {
        let count = packets.count
        let rows = max(1, Int(ceil(Double(max(1, count)) / Double(cols))))
        let totalHeight = CGFloat(rows) * cellHeight + CGFloat(max(0, rows - 1)) * gap

        Canvas { ctx, size in
            guard count > 0 else { return }
            let w = max(3, (size.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
            for i in 0..<count {
                let c = i % cols
                let r = i / cols
                let rect = CGRect(
                    x: CGFloat(c) * (w + gap),
                    y: CGFloat(r) * (cellHeight + gap),
                    width: w,
                    height: cellHeight
                )
                let color: Color
                if current == i {
                    color = Color(red: 1.0, green: 0.84, blue: 0.16)
                } else if packets[i].type == "parity" {
                    color = parityColor
                } else if sent.contains(i) {
                    color = .white
                } else {
                    color = Color(white: 0.18)
                }
                ctx.fill(Path(rect), with: .color(color))
            }
        }
        .frame(height: totalHeight)
    }
}

private struct CornerBrackets: View {
    let color: Color
    let arm: CGFloat
    let thick: CGFloat
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            Path { p in
                p.move(to: CGPoint(x: 0, y: arm)); p.addLine(to: .zero); p.addLine(to: CGPoint(x: arm, y: 0))
                p.move(to: CGPoint(x: w - arm, y: 0)); p.addLine(to: CGPoint(x: w, y: 0)); p.addLine(to: CGPoint(x: w, y: arm))
                p.move(to: CGPoint(x: 0, y: h - arm)); p.addLine(to: CGPoint(x: 0, y: h)); p.addLine(to: CGPoint(x: arm, y: h))
                p.move(to: CGPoint(x: w - arm, y: h)); p.addLine(to: CGPoint(x: w, y: h)); p.addLine(to: CGPoint(x: w, y: h - arm))
            }
            .stroke(color, lineWidth: thick)
        }
    }
}

private struct PixelLogo: View {
    private let grid = [[1,1,0,1,1],[1,0,1,0,1],[0,1,1,1,0],[1,0,1,0,1],[1,1,0,1,1]]
    var body: some View {
        VStack(spacing: 1) {
            ForEach(0..<5, id: \.self) { r in
                HStack(spacing: 1) {
                    ForEach(0..<5, id: \.self) { c in
                        Rectangle().fill(grid[r][c] == 1 ? Color.white : Color.clear)
                    }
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
                var p = Path(); p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(p, with: .color(Color.white.opacity(0.04)), lineWidth: 0.5)
                x += step
            }
            var y: CGFloat = 0
            while y < size.height {
                var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(p, with: .color(Color.white.opacity(0.04)), lineWidth: 0.5)
                y += step
            }
        }
    }
}
