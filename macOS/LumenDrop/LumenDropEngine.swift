import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import Compression
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import AppKit
import Combine
import PDFKit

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
    let en: String
    let tone: LogTone
}

@MainActor
class LumenDropEngine: ObservableObject {
    @Published var packets: [LumenPacket] = []
    @Published var activeQueue: [Int] = []
    @Published var queuePosition: Int = 0
    @Published var sentIndices: Set<Int> = []
    @Published var currentQRImage: NSImage?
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
    @Published var selectedFilename: String = ""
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
    
    var hasLoadedData: Bool {
        rawData != nil
    }
    
    var isPDF: Bool {
        selectedFilename.lowercased().hasSuffix(".pdf")
    }
    
    var previewPDFData: Data? {
        guard isPDF else { return nil }
        return rawData
    }
    
    var previewText: String? {
        guard let data = rawData,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return nil }
        if text.count > 8000 {
            return String(text.prefix(8000)) + "\n\n…"
        }
        return text
    }
    
    var previewImage: NSImage? {
        guard let data = rawData else { return nil }
        return NSImage(data: data)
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
    
    func addLog(tr: String, en: String, tone: LogTone = .normal) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let ts = formatter.string(from: Date())
        consoleLogs.append(LogEntry(timestamp: ts, tr: tr, en: en, tone: tone))
        if consoleLogs.count > 80 {
            consoleLogs.removeFirst(consoleLogs.count - 80)
        }
    }
    
    func prepare(data: Data, filename: String) {
        stop()
        self.rawData = data
        self.selectedFilename = filename
        self.originalBytes = data.count
        self.isFinished = false
        self.isReplayMode = false
        self.elapsedSeconds = 0.0
        addLog(
            tr: "YÜKLENDİ: \(filename) (\(data.count) B)",
            en: "LOAD: \(filename) (\(data.count) B)"
        )
        rebuildPackets()
    }
    
    func renameFile(to newName: String) {
        let cleaned = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != selectedFilename else { return }
        let oldName = selectedFilename
        selectedFilename = cleaned
        addLog(
            tr: "AD DEĞİŞTİ: \(oldName) → \(cleaned)",
            en: "RENAME: \(oldName) → \(cleaned)"
        )
        rebuildPackets()
    }
    
    func loadFromClipboard() -> Bool {
        let pb = NSPasteboard.general
        if let str = pb.string(forType: .string), !str.isEmpty, let data = str.data(using: .utf8) {
            prepare(data: data, filename: "clipboard.txt")
            return true
        }
        addLog(
            tr: "PANO BOŞ VEYA METİN YOK",
            en: "CLIPBOARD EMPTY OR NO TEXT",
            tone: .error
        )
        return false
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
        if useCompression, let comp = compress(data: data), comp.count < data.count {
            workingData = comp
            compressedFlag = true
        }
        self.didCompress = compressedFlag
        
        let trimmedPass = encryptionPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        var encryptedFlag = false
        if !trimmedPass.isEmpty, let sealed = encrypt(data: workingData, password: trimmedPass) {
            workingData = sealed
            encryptedFlag = true
        }
        self.isEncrypted = encryptedFlag
        self.processedBytes = workingData.count
        
        let base64 = workingData.base64EncodedString()
        let chars = Array(base64)
        let step = max(60, chunkSize)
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
        
        let compTR = compressedFlag ? "AÇIK" : "KAPALI"
        let compEN = compressedFlag ? "ON" : "OFF"
        let encTR = encryptedFlag ? "AES" : "KAPALI"
        let encEN = encryptedFlag ? "AES" : "OFF"
        let modeTR = useRGBMode ? "RGB-3x" : "MONO"
        addLog(
            tr: "HAZIR: \(generated.count) KARE • \(modeTR) • SIK:\(compTR) • ŞİF:\(encTR)",
            en: "READY: \(generated.count) FRAMES • \(modeTR) • COMP:\(compEN) • ENC:\(encEN)"
        )
        updateCurrentQR()
    }
    
    func refreshCurrentQR() {
        updateCurrentQR()
    }
    
    private func computeXOR(_ chunks: [Data]) -> Data {
        guard let maxLen = chunks.map(\.count).max(), maxLen > 0 else { return Data() }
        var result = [UInt8](repeating: 0, count: maxLen)
        for chunk in chunks {
            let bytes = [UInt8](chunk)
            for i in 0..<bytes.count {
                result[i] ^= bytes[i]
            }
        }
        return Data(result)
    }
    
    func startStreaming(bypassCountdown: Bool = false) {
        guard !activeQueue.isEmpty else { return }
        stopCalibration()
        
        if countdownEnabled && !bypassCountdown && !isStreaming && countdownValue == 0 {
            countdownValue = 3
            addLog(tr: "GERİ SAYIM: 3…", en: "COUNTDOWN: 3…")
            countdownTimer?.invalidate()
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
                Task { @MainActor in
                    guard let self else { t.invalidate(); return }
                    if self.countdownValue > 1 {
                        self.countdownValue -= 1
                        self.addLog(tr: "GERİ SAYIM: \(self.countdownValue)…", en: "COUNTDOWN: \(self.countdownValue)…")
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
        addLog(
            tr: "YAYIN BAŞLADI @ \(Int(fps)) FPS (\(useRGBMode ? "RGB 3x" : "MONO"))",
            en: "STREAM START @ \(Int(fps)) FPS (\(useRGBMode ? "RGB 3x" : "MONO"))"
        )
        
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
                    self.addLog(
                        tr: "[\(self.queuePosition + 1)-\(endIdx)/\(self.activeQueue.count)] RGB OK",
                        en: "[\(self.queuePosition + 1)-\(endIdx)/\(self.activeQueue.count)] RGB SENT • OK",
                        tone: .ok
                    )
                } else if let pkt = self.currentPacket {
                    let tag = pkt.type == "meta" ? "PILOT" : (pkt.type == "parity" ? "XOR" : "\(pkt.payload.count)B")
                    self.addLog(
                        tr: "[\(self.currentDisplayFrameNumber)/\(self.activeQueue.count)] \(tag) OK",
                        en: "[\(self.currentDisplayFrameNumber)/\(self.activeQueue.count)] \(tag) SENT • OK",
                        tone: pkt.type == "parity" ? .success : .ok
                    )
                }
                
                if self.queuePosition + step >= self.activeQueue.count {
                    if self.loopEnabled && !self.isReplayMode {
                        self.queuePosition = 0
                        self.sentIndices.removeAll()
                        self.updateCurrentQR()
                        self.addLog(tr: "DÖNGÜ: BAŞA SARILDI", en: "LOOP: RESTARTED")
                    } else {
                        self.stop(logPause: false)
                        self.isFinished = true
                        self.addLog(
                            tr: "YAYIN TAMAMLANDI (\(self.activeQueue.count) KARE)",
                            en: "STREAM COMPLETE (\(self.activeQueue.count) FRAMES)",
                            tone: .success
                        )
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
        addLog(tr: "KALİBRASYON BAŞLADI", en: "CALIBRATION STARTED")
        
        func showStep() {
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
                self.currentQRImage = self.generateMonochromeQRCode(from: data)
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
                    self.addLog(
                        tr: "KALİBRASYON TAMAMLANDI",
                        en: "CALIBRATION COMPLETE",
                        tone: .success
                    )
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
            addLog(
                tr: "TEKRAR HATASI: GEÇERSİZ ARALIK",
                en: "REPLAY ERR: INVALID RANGE",
                tone: .error
            )
            return
        }
        
        stop(logPause: false)
        self.activeQueue = validIndices
        self.sentIndices.removeAll()
        self.queuePosition = 0
        self.isFinished = false
        self.isReplayMode = true
        self.elapsedSeconds = 0.0
        addLog(
            tr: "TEKRAR KUYRUĞU: \(validIndices.count) KARE",
            en: "REPLAY QUEUE: \(validIndices.count) FRAMES"
        )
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
        addLog(
            tr: "TEKRAR MODU TEMİZLENDİ",
            en: "REPLAY CLEARED"
        )
        updateCurrentQR()
    }
    
    func stop(logPause: Bool = true) {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownValue = 0
        stopCalibration()
        
        if isStreaming && logPause {
            addLog(
                tr: "YAYIN DURDURULDU",
                en: "STREAM PAUSED",
                tone: .error
            )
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
        addLog(
            tr: "1. KAREYE SIFIRLANDI",
            en: "RESET TO FRAME 1"
        )
        updateCurrentQR()
    }
    
    func exportGIF(to url: URL) {
        guard !activeQueue.isEmpty else { return }
        isExportingGIF = true
        addLog(
            tr: "GIF OLUŞTURULUYOR (\(activeQueue.count) KARE)...",
            en: "EXPORTING GIF (\(activeQueue.count) FRAMES)..."
        )
        
        let queueCopy = activeQueue
        let packetsCopy = packets
        let frameDelay = 1.0 / max(1.0, fps)
        
        Task.detached(priority: .userInitiated) {
            let fileProps: [String: Any] = [
                kCGImagePropertyGIFDictionary as String: [
                    kCGImagePropertyGIFLoopCount as String: 1
                ]
            ]
            let frameProps: [String: Any] = [
                kCGImagePropertyGIFDictionary as String: [
                    kCGImagePropertyGIFDelayTime as String: frameDelay
                ]
            ]
            
            guard let dest = CGImageDestinationCreateWithURL(
                url as CFURL,
                UTType.gif.identifier as CFString,
                queueCopy.count,
                nil
            ) else {
                await MainActor.run {
                    self.isExportingGIF = false
                    self.addLog(
                        tr: "GIF KAYIT HATASI",
                        en: "GIF EXPORT FAILED",
                        tone: .error
                    )
                }
                return
            }
            
            CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
            let localCtx = CIContext()
            let localFilter = CIFilter.qrCodeGenerator()
            let localColor = CIFilter.falseColor()
            
            for idx in queueCopy {
                let pkt = packetsCopy[idx]
                guard let jsonData = try? JSONEncoder().encode(pkt) else { continue }
                localFilter.setValue(jsonData, forKey: "inputMessage")
                localFilter.setValue("L", forKey: "inputCorrectionLevel")
                guard let raw = localFilter.outputImage else { continue }
                
                localColor.inputImage = raw
                localColor.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
                localColor.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
                guard let colored = localColor.outputImage else { continue }
                
                let scaled = colored.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
                if let cgImg = localCtx.createCGImage(scaled, from: scaled.extent) {
                    CGImageDestinationAddImage(dest, cgImg, frameProps as CFDictionary)
                }
            }
            
            let ok = CGImageDestinationFinalize(dest)
            await MainActor.run {
                self.isExportingGIF = false
                if ok {
                    self.addLog(
                        tr: "GIF KAYDEDİLDİ: \(url.lastPathComponent)",
                        en: "GIF SAVED: \(url.lastPathComponent)",
                        tone: .success
                    )
                } else {
                    self.addLog(
                        tr: "GIF TAMAMLANAMADI",
                        en: "GIF FINALIZE FAILED",
                        tone: .error
                    )
                }
            }
        }
    }
    
    private func parseFrameRanges(_ text: String) -> [Int] {
        var result: [Int] = []
        let parts = text.split(separator: ",")
        for part in parts {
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
            
            guard let first = pR else {
                currentQRImage = nil
                return
            }
            currentQRImage = generateRGBQRCode(red: first, green: pG, blue: pB)
            return
        }
        
        guard let pkt = currentPacket,
              let jsonData = try? JSONEncoder().encode(pkt) else {
            currentQRImage = nil
            return
        }
        currentQRImage = generateMonochromeQRCode(from: jsonData)
    }
    
    private func generateMonochromeQRCode(from data: Data) -> NSImage? {
        qrFilter.setValue(data, forKey: "inputMessage")
        qrFilter.setValue("L", forKey: "inputCorrectionLevel")
        
        guard let rawQR = qrFilter.outputImage else { return nil }
        
        let colorFilter = CIFilter.falseColor()
        colorFilter.inputImage = rawQR
        colorFilter.color0 = CIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        colorFilter.color1 = CIColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        
        guard let colored = colorFilter.outputImage else { return nil }
        
        let scaled = colored.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        if let cgImg = context.createCGImage(scaled, from: scaled.extent) {
            return NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
        }
        return nil
    }
    
    private func generateRGBQRCode(red: LumenPacket, green: LumenPacket?, blue: LumenPacket?) -> NSImage? {
        func makeColored(_ pkt: LumenPacket?, r: CGFloat, g: CGFloat, b: CGFloat) -> CIImage? {
            guard let pkt, let data = try? JSONEncoder().encode(pkt) else { return nil }
            qrFilter.setValue(data, forKey: "inputMessage")
            qrFilter.setValue("L", forKey: "inputCorrectionLevel")
            guard let raw = qrFilter.outputImage else { return nil }
            
            let cf = CIFilter.falseColor()
            cf.inputImage = raw
            cf.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            cf.color1 = CIColor(red: r, green: g, blue: b, alpha: 1)
            return cf.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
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
        
        if let cgImg = context.createCGImage(combined, from: combined.extent) {
            return NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
        }
        return nil
    }
    
    private func compress(data: Data) -> Data? {
        return try? (data as NSData).compressed(using: .lzfse) as Data
    }
    
    private func encrypt(data: Data, password: String) -> Data? {
        let keyData = SHA256.hash(data: Data(password.utf8))
        let key = SymmetricKey(data: keyData)
        guard let sealed = try? AES.GCM.seal(data, using: key) else { return nil }
        return sealed.combined
    }
}
