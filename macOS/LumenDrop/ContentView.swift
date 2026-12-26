import SwiftUI
import UniformTypeIdentifiers
import PDFKit

enum AppLanguage: String {
    case tr = "TR"
    case en = "EN"
}

struct ContentView: View {
    @StateObject private var engine = LumenDropEngine()
    @AppStorage("lumendrop_lang") private var langRaw: String = AppLanguage.tr.rawValue
    @State private var pulse = false
    @State private var replayInput = ""
    @State private var editableFilename = ""
    @State private var isDropTargeted = false
    @State private var isZenMode = false
    @State private var showPreviewSheet = false
    @State private var showAboutSheet = false
    @FocusState private var isInputFocused: Bool
    
    private var lang: AppLanguage {
        AppLanguage(rawValue: langRaw) ?? .tr
    }
    
    private func t(_ tr: String, _ en: String) -> String {
        lang == .tr ? tr : en
    }
    
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            
            if isZenMode {
                zenOverlay
            } else {
                PixelGridBackground(color: Color.white.opacity(0.04))
                    .ignoresSafeArea()
                
                VStack(spacing: 14) {
                    topBar
                    
                    HStack(spacing: 14) {
                        telemetryConsole
                            .frame(width: 260)
                        
                        qrStage
                        
                        controlConsole
                            .frame(width: 280)
                    }
                    .frame(maxHeight: .infinity)
                }
                .padding(18)
            }
            
            if isDropTargeted {
                ZStack {
                    Color.black.opacity(0.82).ignoresSafeArea()
                    VStack(spacing: 10) {
                        Text("[ + ]")
                            .font(.system(size: 32, weight: .black, design: .monospaced))
                            .foregroundColor(.white)
                        Text(t("DOSYAYI BURAYA BIRAK", "DROP FILE TO TRANSMIT"))
                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                    .padding(40)
                    .overlay(Rectangle().stroke(Color.white, style: StrokeStyle(lineWidth: 2, dash: [8, 6])))
                }
            }
            
            hiddenShortcuts
        }
        .preferredColorScheme(.dark)
        .onTapGesture {
            isInputFocused = false
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .sheet(isPresented: $showPreviewSheet) {
            previewModal
        }
        .sheet(isPresented: $showAboutSheet) {
            aboutModal
        }
        .onChange(of: engine.selectedFilename) { _, newName in
            editableFilename = newName
        }
        .onAppear {
            let intro = t(
                "LumenDrop v2 aktif. LZFSE sıkıştırma, XOR parity hata kurtarma, RGB QR 3x, SHA-256 ve AES-256 hazır.",
                "LumenDrop v2 online. LZFSE compression, XOR parity recovery, RGB QR 3x, SHA-256 and AES-256 ready."
            )
            if let data = intro.data(using: .utf8) {
                engine.prepare(data: data, filename: "signal.txt")
                editableFilename = "signal.txt"
            }
        }
    }
    
    var hiddenShortcuts: some View {
        Group {
            Button("") {
                guard !isInputFocused, !showPreviewSheet, !showAboutSheet else { return }
                if engine.isStreaming || engine.countdownValue > 0 {
                    engine.stop()
                } else {
                    engine.startStreaming()
                }
            }
            .keyboardShortcut(.space, modifiers: [])
            
            Button("") {
                guard !isInputFocused, !showPreviewSheet, !showAboutSheet else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    isZenMode.toggle()
                }
            }
            .keyboardShortcut("z", modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
    }
    
    var previewModal: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t("// DOSYA ÖNİZLEME", "// FILE PREVIEW"))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(white: 0.5))
                    Text(engine.selectedFilename.isEmpty ? "—" : engine.selectedFilename)
                        .font(.system(size: 15, weight: .black, design: .monospaced))
                        .foregroundColor(.white)
                }
                Spacer()
                Button {
                    showPreviewSheet = false
                } label: {
                    Text(t("KAPAT", "CLOSE"))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white)
                        .foregroundColor(.black)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
            }
            
            HStack(spacing: 16) {
                Text("\(t("BOYUT", "SIZE")): \(engine.originalBytes) B")
                Text("\(t("İŞLENMİŞ", "PROCESSED")): \(engine.processedBytes) B")
                Text("SHA-256: \(engine.sha256Short)…")
            }
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(Color(white: 0.65))
            
            Rectangle().fill(Color(white: 0.25)).frame(height: 1)
            
            ZStack {
                Color(white: 0.05)
                
                if let pdfData = engine.previewPDFData {
                    PDFKitView(data: pdfData)
                } else if let text = engine.previewText {
                    ScrollView {
                        Text(text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(Color(white: 0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(14)
                    }
                } else if let img = engine.previewImage {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .padding(20)
                } else {
                    VStack(spacing: 8) {
                        Text(t("[ İKİLİ DOSYA ]", "[ BINARY FILE ]"))
                            .font(.system(size: 14, weight: .black, design: .monospaced))
                            .foregroundColor(.white)
                        Text(t("Bu dosya türü doğrudan metin veya görsel olarak önizlenemiyor.",
                               "This file type cannot be previewed directly as text or image."))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(white: 0.55))
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(Rectangle().stroke(Color(white: 0.28), lineWidth: 1))
        }
        .padding(20)
        .frame(width: engine.isPDF ? 760 : 560, height: engine.isPDF ? 560 : 420)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }
    
    var aboutModal: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t("// HAKKIMIZDA & ÖNERİLER", "// ABOUT & TIPS"))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(white: 0.5))
                    Text("LUMENDROP v2")
                        .font(.system(size: 16, weight: .black, design: .monospaced))
                        .foregroundColor(.white)
                }
                Spacer()
                Button {
                    showAboutSheet = false
                } label: {
                    Text(t("KAPAT", "CLOSE"))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white)
                        .foregroundColor(.black)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
            }
            
            Rectangle().fill(Color(white: 0.25)).frame(height: 1)
            
            VStack(alignment: .leading, spacing: 6) {
                Text(t("// HAKKIMIZDA", "// ABOUT"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.5))
                Text(t("LumenDrop v2, radyo bağlantısı (Wi-Fi/Bluetooth) olmadan yalnızca ekran ve kamera kullanarak dosya aktarımı yapan optik veri vericisidir. Serhat Kuk tarafından geliştirilmiştir.",
                       "LumenDrop v2 is a zero-radio optical file transmitter using only screen and camera. Developed by Serhat Kuk."))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(white: 0.88))
                    .fixedSize(horizontal: false, vertical: true)
            }
            
            VStack(alignment: .leading, spacing: 6) {
                Text(t("// KULLANIM ÖNERİLERİ", "// BEST PRACTICES"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.5))
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("• En stabil ayar: 10–12 FPS, 180 B, RGB kapalı, LZFSE ve XOR açık.",
                           "• Most stable: 10–12 FPS, 180 B, RGB off, LZFSE & XOR on."))
                    Text(t("• RGB QR (3x) testi için: 5–8 FPS ve 60–120 B parça boyutu önerilir.",
                           "• For RGB QR (3x): use 5–8 FPS and 60–120 B chunk size."))
                    Text(t("• Tarama sırasında ekran parlaklığını artırıp TAM EKRAN (Z) modunu açın.",
                           "• Boost screen brightness and enable ZEN mode (Z) while scanning."))
                }
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(Color(white: 0.78))
            }
            
            Rectangle().fill(Color(white: 0.25)).frame(height: 1)
            
            VStack(alignment: .leading, spacing: 8) {
                Text(t("// BAĞLANTILAR", "// LINKS"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.5))
                
                HStack(spacing: 10) {
                    Link(destination: URL(string: "https://github.com/KULLANICI_ADIN")!) {
                        Text("[ GITHUB ↗ ]")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(white: 0.1))
                            .foregroundColor(.white)
                            .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
                    }
                    
                    Link(destination: URL(string: "https://www.linkedin.com/in/KULLANICI_ADIN")!) {
                        Text("[ LINKEDIN ↗ ]")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(white: 0.1))
                            .foregroundColor(.cyan)
                            .overlay(Rectangle().stroke(Color.cyan.opacity(0.6), lineWidth: 1))
                    }
                }
            }
            
            Spacer()
        }
        .padding(20)
        .frame(width: 480, height: 340)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }
    
    var zenOverlay: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            
            VStack(spacing: 22) {
                Spacer()
                
                if let img = engine.currentQRImage {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 520, maxHeight: 520)
                        .padding(32)
                }
                
                PixelProgressBar(
                    current: engine.currentDisplayFrameNumber,
                    total: max(1, engine.activeQueue.count),
                    color: .white,
                    isStreaming: engine.isStreaming,
                    label: engine.isStreaming ? t("SENK ▸", "SYNC ▸") : t("İLERLEME", "PROGRESS")
                )
                .frame(maxWidth: 460)
                
                Spacer()
            }
            
            VStack {
                HStack {
                    Text("\(engine.currentDisplayFrameNumber)/\(engine.activeQueue.count)")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(white: 0.5))
                    Spacer()
                    Button {
                        if engine.isStreaming { engine.stop() } else { engine.startStreaming() }
                    } label: {
                        Text(engine.isStreaming ? t("DURDUR", "STOP") : t("BAŞLAT", "STREAM"))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(engine.isStreaming ? Color(red: 0.90, green: 0.22, blue: 0.22) : Color(white: 0.14))
                            .foregroundColor(.white)
                            .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: engine.isStreaming ? 0 : 1))
                    }
                    .buttonStyle(.plain)
                    
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { isZenMode = false }
                    } label: {
                        Text(t("ÇIK", "EXIT"))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.white)
                            .foregroundColor(.black)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
                }
                .padding(20)
                Spacer()
            }
        }
    }
    
    var topBar: some View {
        HStack(spacing: 10) {
            PixelLogo(color: .white)
                .frame(width: 26, height: 26)
            
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("LUMENDROP")
                        .font(.system(size: 17, weight: .black, design: .monospaced))
                        .foregroundColor(.white)
                    Text("MACOS")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.1))
                        .foregroundColor(Color(white: 0.85))
                        .overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                }
                Text(t("OPTİK VERİ VERİCİSİ • RADYOSUZ", "OPTICAL TRANSMITTER • ZERO RADIO"))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Color(white: 0.5))
            }
            
            Spacer()
            
            HStack(spacing: 0) {
                ForEach(["TR", "EN"], id: \.self) { code in
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { langRaw = code }
                    } label: {
                        Text(code)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .frame(width: 30, height: 26)
                            .background(langRaw == code ? Color.white : Color.black)
                            .foregroundColor(langRaw == code ? .black : Color(white: 0.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
            
            Button {
                isInputFocused = false
                if engine.isCalibrating { engine.stopCalibration() } else { engine.startCalibration() }
            } label: {
                Text(engine.isCalibrating ? t("DUR", "STOP") : t("KALİBRASYON", "CALIBRATE"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(engine.isCalibrating ? Color.yellow : Color.black)
                    .foregroundColor(engine.isCalibrating ? .black : .yellow)
                    .overlay(Rectangle().stroke(Color.yellow.opacity(0.6), lineWidth: 1))
            }
            .buttonStyle(.plain)
            
            Button {
                isInputFocused = false
                _ = engine.loadFromClipboard()
            } label: {
                Text(t("YAPIŞTIR", "PASTE"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(Color.black)
                    .foregroundColor(.white)
                    .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("v", modifiers: .command)
            
            Button {
                isInputFocused = false
                withAnimation(.easeInOut(duration: 0.2)) { isZenMode = true }
            } label: {
                Text(t("TAM EKRAN", "ZEN"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(Color.black)
                    .foregroundColor(.white)
                    .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            }
            .buttonStyle(.plain)
            
            Button {
                isInputFocused = false
                exportGIFPanel()
            } label: {
                Text(engine.isExportingGIF ? t("KAYIT...", "SAVING...") : t("GIF", "GIF"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(Color.black)
                    .foregroundColor(.white)
                    .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(engine.isExportingGIF || engine.activeQueue.isEmpty)
            
            Button {
                isInputFocused = false
                pickFile()
            } label: {
                HStack(spacing: 5) {
                    Text("█")
                    Text(t("DOSYA SEÇ", "LOAD FILE"))
                }
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color.white)
                .foregroundColor(.black)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black)
        .overlay(Rectangle().stroke(Color(white: 0.22), lineWidth: 1.5))
    }
    
    var telemetryConsole: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(t("// PAKET MATRİSİ", "// PACKET MATRIX"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.5))
                Spacer()
                Text("\(engine.packets.count)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.42))
            }
            
            PacketMatrixGrid(
                packets: engine.packets,
                activeQueue: engine.activeQueue,
                currentIndex: engine.currentPacket.flatMap { pkt in engine.packets.firstIndex(where: { $0.id == pkt.id }) },
                sentIndices: engine.sentIndices,
                isReplay: engine.isReplayMode
            )
            
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    Rectangle().fill(Color.white).frame(width: 6, height: 6)
                    Text(t("OK", "OK"))
                }
                HStack(spacing: 3) {
                    Rectangle().fill(Color(red: 1.0, green: 0.84, blue: 0.16)).frame(width: 6, height: 6)
                    Text(t("AKTİF", "LIVE"))
                }
                HStack(spacing: 3) {
                    Rectangle().fill(Color(red: 0.15, green: 0.90, blue: 0.42)).frame(width: 6, height: 6)
                    Text("XOR")
                }
                HStack(spacing: 3) {
                    Rectangle().fill(Color(red: 0.95, green: 0.28, blue: 0.28)).frame(width: 6, height: 6)
                    Text(t("TEK", "REP"))
                }
            }
            .font(.system(size: 8, weight: .bold, design: .monospaced))
            .foregroundColor(Color(white: 0.5))
            
            Rectangle().fill(Color(white: 0.2)).frame(height: 1)
            
            Text(t("// CANLI KONSOL", "// LIVE CONSOLE"))
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(Color(white: 0.5))
            
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(t("HIZ:", "BW:")).foregroundColor(Color(white: 0.5))
                    Spacer()
                    Text(String(format: "%.1f KB/s", engine.currentThroughputKBps)).foregroundColor(.white)
                }
                HStack {
                    Text(t("GEÇEN:", "ELAPSED:")).foregroundColor(Color(white: 0.5))
                    Spacer()
                    Text(String(format: "%.1fs", engine.elapsedSeconds)).foregroundColor(Color(white: 0.8))
                }
                HStack {
                    Text(t("KALAN:", "ETA:")).foregroundColor(Color(white: 0.5))
                    Spacer()
                    Text("\(engine.remainingSeconds)s").foregroundColor(Color(white: 0.8))
                }
            }
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            
            Rectangle().fill(Color(white: 0.2)).frame(height: 1)
            
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(engine.consoleLogs) { entry in
                            HStack(alignment: .top, spacing: 6) {
                                Text(entry.timestamp)
                                    .font(.system(size: 8, design: .monospaced))
                                    .foregroundColor(Color(white: 0.42))
                                Text(lang == .tr ? entry.tr : entry.en)
                                    .font(.system(size: 9.5, weight: entry.tone == .normal ? .regular : .bold, design: .monospaced))
                                    .foregroundColor(logColor(for: entry.tone))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: engine.consoleLogs.count) { _, _ in
                    if let last = engine.consoleLogs.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxHeight: .infinity)
        .background(Color.black)
        .overlay(Rectangle().stroke(Color(white: 0.22), lineWidth: 1.5))
    }
    
    private func logColor(for tone: LogTone) -> Color {
        switch tone {
        case .ok:      return Color(red: 1.0, green: 0.84, blue: 0.16)
        case .error:   return Color(red: 0.95, green: 0.28, blue: 0.28)
        case .success: return Color(red: 0.15, green: 0.90, blue: 0.42)
        case .normal:  return Color(white: 0.75)
        }
    }
    
    var qrStage: some View {
        VStack(spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                        .scaleEffect(engine.isStreaming && pulse ? 1.4 : 1.0)
                        .opacity(engine.isStreaming && pulse ? 0.55 : 1.0)
                        .animation(
                            engine.isStreaming
                                ? .easeInOut(duration: 0.65).repeatForever(autoreverses: true)
                                : .default,
                            value: pulse
                        )
                    
                    Text(statusText)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(statusColor)
                    
                    if engine.useRGBMode && !engine.isCalibrating {
                        Text("[RGB 3x]")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.cyan)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color(white: 0.15))
                    } else if engine.currentPacket?.type == "meta" && !engine.isCalibrating {
                        Text("[PILOT]")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color(white: 0.22))
                    } else if engine.currentPacket?.type == "parity" && !engine.isCalibrating {
                        Text("[XOR]")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(red: 0.15, green: 0.90, blue: 0.42))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color(white: 0.15))
                    }
                    if engine.isReplayMode {
                        Text(t("[TEKRAR]", "[REPLAY]"))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.yellow)
                    }
                }
                .onChange(of: engine.isStreaming) { _, streaming in
                    pulse = streaming
                }
                
                Spacer()
                
                Text("\(t("KARE", "FRAME")) \(engine.currentDisplayFrameNumber)/\(engine.activeQueue.count)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.9))
            }
            
            GeometryReader { geo in
                let boxSize = max(220, min(geo.size.width, geo.size.height) - 12)
                let qrSize = boxSize - 44
                
                ZStack {
                    if engine.countdownValue > 0 {
                        Text("\(engine.countdownValue)")
                            .font(.system(size: qrSize * 0.42, weight: .black, design: .monospaced))
                            .foregroundColor(.white)
                    } else if let img = engine.currentQRImage {
                        Image(nsImage: img)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: qrSize, height: qrSize)
                    } else {
                        Text(t("VERİ YOK", "NO SIGNAL"))
                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(white: 0.45))
                    }
                    
                    PixelCornerBrackets(
                        color: engine.isCalibrating
                            ? .yellow
                            : (engine.isStreaming ? .white : Color(white: 0.35)),
                        size: 18,
                        thickness: 2
                    )
                }
                .frame(width: boxSize, height: boxSize)
                .clipped()
                .background(Color.black)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minHeight: 280)
            
            PixelProgressBar(
                current: engine.currentDisplayFrameNumber,
                total: max(1, engine.activeQueue.count),
                color: .white,
                isStreaming: engine.isStreaming,
                label: engine.isStreaming ? t("SENK ▸", "SYNC ▸") : t("İLERLEME", "PROGRESS")
            )
            
            HStack(spacing: 10) {
                Button {
                    isInputFocused = false
                    withAnimation(.easeInOut(duration: 0.15)) {
                        if engine.isStreaming || engine.countdownValue > 0 {
                            engine.stop()
                        } else {
                            engine.startStreaming()
                        }
                    }
                } label: {
                    Text((engine.isStreaming || engine.countdownValue > 0)
                         ? t("[ ■ DURDUR ]", "[ ■ STOP ]")
                         : (engine.isFinished
                            ? t("[ ↺ TEKRAR YAYINLA ]", "[ ↺ RE-STREAM ]")
                            : t("[ ▶ BAŞLAT ]", "[ ▶ STREAM ]")))
                        .font(.system(size: 13, weight: .black, design: .monospaced))
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background((engine.isStreaming || engine.countdownValue > 0) ? Color(red: 0.90, green: 0.22, blue: 0.22) : Color.white)
                        .foregroundColor((engine.isStreaming || engine.countdownValue > 0) ? .white : .black)
                }
                .buttonStyle(.plain)
                
                if engine.isReplayMode {
                    Button {
                        isInputFocused = false
                        engine.clearReplayMode()
                    } label: {
                        Text(t("TÜMÜ", "ALL"))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .frame(width: 72, height: 40)
                            .background(Color.black)
                            .foregroundColor(.yellow)
                            .overlay(Rectangle().stroke(Color.yellow.opacity(0.6), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                } else if engine.queuePosition > 0 && !engine.isStreaming && !engine.isFinished {
                    Button {
                        isInputFocused = false
                        engine.resetToStart()
                    } label: {
                        Text(t("BAŞA AL", "RESET"))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .frame(width: 82, height: 40)
                            .background(Color.black)
                            .foregroundColor(Color(white: 0.8))
                            .overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .overlay(Rectangle().stroke(Color(white: 0.22), lineWidth: 1.5))
    }
    
    private var statusColor: Color {
        if engine.isCalibrating { return .yellow }
        if engine.countdownValue > 0 { return .yellow }
        if engine.isStreaming { return Color(red: 0.15, green: 0.90, blue: 0.42) }
        if engine.isFinished  { return Color(red: 0.15, green: 0.90, blue: 0.42) }
        return Color(red: 0.95, green: 0.28, blue: 0.28)
    }
    
    private var statusText: String {
        if engine.isCalibrating { return t("KALİBRASYON", "CALIBRATING") }
        if engine.countdownValue > 0 { return t("HAZIRLANIYOR", "ARMING") }
        if engine.isStreaming { return t("YAYINDA", "TRANSMITTING") }
        if engine.isFinished  { return t("TAMAMLANDI", "COMPLETED") }
        return t("BEKLEMEDE", "STANDBY")
    }
    
    var controlConsole: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(t("// YÜKLÜ DOSYA", "// LOADED FILE"))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(white: 0.5))
                    
                    HStack(spacing: 6) {
                        TextField(t("dosya_adi.txt", "filename.txt"), text: $editableFilename)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(6)
                            .background(Color(white: 0.08))
                            .overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))
                            .focused($isInputFocused)
                            .onSubmit {
                                engine.renameFile(to: editableFilename)
                                isInputFocused = false
                            }
                        
                        Button {
                            engine.renameFile(to: editableFilename)
                            isInputFocused = false
                        } label: {
                            Text(t("UYGULA", "SET"))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 7)
                                .background(Color.white)
                                .foregroundColor(.black)
                        }
                        .buttonStyle(.plain)
                        .disabled(editableFilename.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    
                    Text("\(engine.originalBytes) B → \(engine.processedBytes) B (\(engine.compressionRatioText))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(engine.didCompress ? Color(red: 0.15, green: 0.90, blue: 0.42) : Color(white: 0.55))
                    Text("SHA-256: \(engine.sha256Short)…")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(Color(white: 0.55))
                    
                    Button {
                        isInputFocused = false
                        showPreviewSheet = true
                    } label: {
                        Text(t("[ ÖNİZLE ]", "[ PREVIEW ]"))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(Color.black)
                            .foregroundColor(.white)
                            .overlay(Rectangle().stroke(Color(white: 0.4), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(!engine.hasLoadedData)
                }
                
                Rectangle().fill(Color(white: 0.2)).frame(height: 1)
                
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(t("HIZ (FPS)", "SPEED (FPS)"))
                        Spacer()
                        Text("\(Int(engine.fps)) FPS").foregroundColor(.white)
                    }
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.8))
                    
                    PixelSlider(value: $engine.fps, range: 1...24, step: 1) {
                        if engine.isStreaming { engine.startStreaming(bypassCountdown: true) }
                    }
                }
                
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(t("PARÇA BOYUTU", "CHUNK SIZE"))
                        Spacer()
                        Text("\(engine.chunkSize) B").foregroundColor(.white)
                    }
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.8))
                    
                    PixelSlider(
                        value: Binding(
                            get: { Double(engine.chunkSize) },
                            set: { engine.chunkSize = Int($0) }
                        ),
                        range: 60...400,
                        step: 20
                    ) {
                        engine.rebuildPackets()
                    }
                }
                
                Rectangle().fill(Color(white: 0.2)).frame(height: 1)
                
                PixelToggle(
                    isOn: $engine.useCompression,
                    label: t("LZFSE Sıkıştırma", "LZFSE Compression")
                ) { engine.rebuildPackets() }
                
                PixelToggle(
                    isOn: $engine.useParity,
                    label: t("XOR Parity (5+1)", "XOR Parity (5+1)")
                ) { engine.rebuildPackets() }
                
                PixelToggle(
                    isOn: $engine.useRGBMode,
                    label: t("RGB QR (3x Hız)", "RGB QR (3x Speed)")
                ) { engine.refreshCurrentQR() }
                
                PixelToggle(
                    isOn: $engine.loopEnabled,
                    label: t("Döngü (Loop)", "Loop Mode")
                ) {}
                
                PixelToggle(
                    isOn: $engine.countdownEnabled,
                    label: t("3-2-1 Geri Sayım", "3-2-1 Countdown")
                ) {}
                
                VStack(alignment: .leading, spacing: 5) {
                    Text(t("// AES-256 PAROLA (İSTEĞE BAĞLI)", "// AES-256 KEY (OPTIONAL)"))
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(white: 0.5))
                    SecureField(t("Boş = şifresiz", "Empty = unencrypted"), text: $engine.encryptionPassword)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, design: .monospaced))
                        .padding(6)
                        .background(Color(white: 0.08))
                        .overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))
                        .focused($isInputFocused)
                        .onSubmit { isInputFocused = false }
                        .onChange(of: engine.encryptionPassword) { _, _ in engine.rebuildPackets() }
                    if engine.isEncrypted {
                        Text(t("● AES-256-GCM aktif", "● AES-256-GCM active"))
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(red: 0.15, green: 0.90, blue: 0.42))
                    }
                }
                
                Rectangle().fill(Color(white: 0.2)).frame(height: 1)
                
                VStack(alignment: .leading, spacing: 5) {
                    Text(t("// EKSİK KARE TEKRARI", "// SELECTIVE REPLAY"))
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(white: 0.5))
                    HStack(spacing: 6) {
                        TextField(t("Örn: 1, 5, 10-12", "e.g. 1, 5, 10-12"), text: $replayInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .padding(6)
                            .background(Color(white: 0.08))
                            .overlay(Rectangle().stroke(Color(white: 0.3), lineWidth: 1))
                            .focused($isInputFocused)
                            .onSubmit {
                                engine.startSelectiveReplay(input: replayInput)
                                isInputFocused = false
                            }
                        
                        Button {
                            engine.startSelectiveReplay(input: replayInput)
                            isInputFocused = false
                        } label: {
                            Text(t("YAYINLA", "SEND"))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 7)
                                .background(Color.white)
                                .foregroundColor(.black)
                        }
                        .buttonStyle(.plain)
                    }
                }
                
                Rectangle().fill(Color(white: 0.2)).frame(height: 1)
                
                Button {
                    isInputFocused = false
                    showAboutSheet = true
                } label: {
                    Text(t("[ HAKKIMIZDA / ÖNERİLER ]", "[ ABOUT / TIPS ]"))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color(white: 0.08))
                        .foregroundColor(Color(white: 0.85))
                        .overlay(Rectangle().stroke(Color(white: 0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(14)
        }
        .frame(maxHeight: .infinity)
        .background(Color.black)
        .overlay(Rectangle().stroke(Color(white: 0.22), lineWidth: 1.5))
    }
    
    private func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        
        if panel.runModal() == .OK, let url = panel.url,
           let data = try? Data(contentsOf: url) {
            engine.prepare(data: data, filename: url.lastPathComponent)
        }
    }
    
    private func exportGIFPanel() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.nameFieldStringValue = "\(engine.selectedFilename.isEmpty ? "lumendrop" : engine.selectedFilename).gif"
        if panel.runModal() == .OK, let url = panel.url {
            engine.exportGIF(to: url)
        }
    }
    
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil),
                  let fileData = try? Data(contentsOf: url) else { return }
            Task { @MainActor in
                engine.prepare(data: fileData, filename: url.lastPathComponent)
            }
        }
        return true
    }
}

struct PacketMatrixGrid: View {
    let packets: [LumenPacket]
    let activeQueue: [Int]
    let currentIndex: Int?
    let sentIndices: Set<Int>
    let isReplay: Bool
    
    var body: some View {
        Canvas { context, size in
            let total = packets.count
            guard total > 0 else { return }
            
            let w = size.width
            let h = size.height
            let aspect = max(0.5, w / max(1, h))
            
            let maxDrawCells = max(1, Int(w * h))
            let displayCount = min(total, maxDrawCells)
            
            let cols = max(1, Int(ceil(sqrt(Double(displayCount) * aspect))))
            let rows = max(1, Int(ceil(Double(displayCount) / Double(cols))))
            
            let gap: CGFloat
            if displayCount > 1500 {
                gap = 0
            } else if displayCount > 400 {
                gap = 0.5
            } else if displayCount > 120 {
                gap = 1.0
            } else {
                gap = 2.0
            }
            
            let cellW = max(0.5, (w - CGFloat(cols - 1) * gap) / CGFloat(cols))
            let cellH = max(0.5, (h - CGFloat(rows - 1) * gap) / CGFloat(rows))
            
            let replaySet = isReplay ? Set(activeQueue) : []
            
            for cellIdx in 0..<displayCount {
                let startIdx = Int((Double(cellIdx) / Double(displayCount)) * Double(total))
                let endIdx = min(total, max(startIdx + 1, Int((Double(cellIdx + 1) / Double(displayCount)) * Double(total))))
                
                var hasActive = false
                var hasReplay = false
                var hasSentParity = false
                var hasSentData = false
                var hasParity = false
                
                for idx in startIdx..<endIdx {
                    let pkt = packets[idx]
                    if currentIndex == idx {
                        hasActive = true
                        break
                    }
                    if isReplay && replaySet.contains(idx) && !sentIndices.contains(idx) {
                        hasReplay = true
                    }
                    if sentIndices.contains(idx) {
                        if pkt.type == "parity" {
                            hasSentParity = true
                        } else {
                            hasSentData = true
                        }
                    } else if pkt.type == "parity" {
                        hasParity = true
                    }
                }
                
                let color: Color
                if hasActive {
                    color = Color(red: 1.0, green: 0.84, blue: 0.16)
                } else if hasReplay {
                    color = Color(red: 0.95, green: 0.28, blue: 0.28)
                } else if hasSentParity {
                    color = Color(red: 0.15, green: 0.90, blue: 0.42)
                } else if hasSentData {
                    color = Color.white
                } else if hasParity {
                    color = Color(red: 0.08, green: 0.30, blue: 0.16)
                } else {
                    color = Color(white: 0.16)
                }
                
                let r = cellIdx / cols
                let c = cellIdx % cols
                let x = CGFloat(c) * (cellW + gap)
                let y = CGFloat(r) * (cellH + gap)
                let rect = CGRect(x: x, y: y, width: cellW, height: cellH)
                
                context.fill(Path(rect), with: .color(color))
            }
        }
        .frame(height: 150)
        .frame(maxWidth: .infinity)
    }
}

struct PixelSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    var onChange: () -> Void = {}
    
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let ratio = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            let fillW = max(8, w * CGFloat(ratio))
            
            ZStack(alignment: .leading) {
                Rectangle().fill(Color(white: 0.14)).frame(height: 12)
                Rectangle().fill(Color.white).frame(width: fillW, height: 12)
                Rectangle().stroke(Color(white: 0.35), lineWidth: 1).frame(height: 12)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let pct = min(1.0, max(0.0, Double(g.location.x / max(1, w))))
                        let raw = range.lowerBound + pct * (range.upperBound - range.lowerBound)
                        let stepped = (raw / step).rounded() * step
                        let clamped = min(range.upperBound, max(range.lowerBound, stepped))
                        if clamped != value {
                            value = clamped
                            onChange()
                        }
                    }
            )
        }
        .frame(height: 12)
    }
}

struct PixelToggle: View {
    @Binding var isOn: Bool
    let label: String
    var onChange: () -> Void = {}
    
    var body: some View {
        Button {
            isOn.toggle()
            onChange()
        } label: {
            HStack(spacing: 8) {
                Text(isOn ? "[X]" : "[ ]")
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .foregroundColor(isOn ? Color(red: 0.15, green: 0.90, blue: 0.42) : Color(white: 0.5))
                Text(label)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(isOn ? .white : Color(white: 0.65))
                Spacer()
            }
        }
        .buttonStyle(.plain)
    }
}

struct PixelLogo: View {
    let color: Color
    private let grid: [[Int]] = [
        [1,1,0,1,1],
        [1,0,1,0,1],
        [0,1,1,1,0],
        [1,0,1,0,1],
        [1,1,0,1,1]
    ]
    
    var body: some View {
        VStack(spacing: 1) {
            ForEach(0..<5, id: \.self) { r in
                HStack(spacing: 1) {
                    ForEach(0..<5, id: \.self) { c in
                        Rectangle().fill(grid[r][c] == 1 ? color : Color.clear)
                    }
                }
            }
        }
    }
}

struct PixelGridBackground: View {
    let color: Color
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 24
            var x: CGFloat = 0
            while x < size.width {
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(path, with: .color(color), lineWidth: 0.5)
                x += step
            }
            var y: CGFloat = 0
            while y < size.height {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(path, with: .color(color), lineWidth: 0.5)
                y += step
            }
        }
    }
}

struct PixelCornerBrackets: View {
    let color: Color
    let size: CGFloat
    let thickness: CGFloat
    
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            Path { p in
                p.move(to: CGPoint(x: 0, y: size)); p.addLine(to: .zero); p.addLine(to: CGPoint(x: size, y: 0))
                p.move(to: CGPoint(x: w - size, y: 0)); p.addLine(to: CGPoint(x: w, y: 0)); p.addLine(to: CGPoint(x: w, y: size))
                p.move(to: CGPoint(x: 0, y: h - size)); p.addLine(to: CGPoint(x: 0, y: h)); p.addLine(to: CGPoint(x: size, y: h))
                p.move(to: CGPoint(x: w - size, y: h)); p.addLine(to: CGPoint(x: w, y: h)); p.addLine(to: CGPoint(x: w, y: h - size))
            }
            .stroke(color, lineWidth: thickness)
        }
    }
}

struct PixelProgressBar: View {
    let current: Int
    let total: Int
    let color: Color
    var isStreaming: Bool = false
    var label: String = "İLERLEME"
    
    private let blocks = 28
    @State private var blink = false
    
    var body: some View {
        let ratio = total > 0 ? min(1.0, max(0.0, Double(current) / Double(total))) : 0
        let filled = Int(round(ratio * Double(blocks)))
        let percent = Int(round(ratio * 100))
        
        VStack(spacing: 4) {
            HStack {
                Text(label)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.48))
                Spacer()
                Text("\(percent)%")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(color)
            }
            
            HStack(spacing: 2) {
                ForEach(0..<blocks, id: \.self) { i in
                    let isActiveHead = (i == filled - 1) && isStreaming
                    let isFilled = i < filled
                    
                    Rectangle()
                        .fill(
                            isActiveHead
                            ? (blink ? color : color.opacity(0.3))
                            : (isFilled ? color : Color(white: 0.13))
                        )
                        .frame(height: 12)
                        .scaleEffect(y: isActiveHead && blink ? 1.3 : 1.0)
                        .animation(.easeInOut(duration: 0.18), value: blink)
                }
            }
            .padding(3)
            .background(Color.black)
            .overlay(Rectangle().stroke(Color(white: 0.25), lineWidth: 1))
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.35).repeatForever(autoreverses: true)) {
                blink = true
            }
        }
    }
}

struct PDFKitView: NSViewRepresentable {
    let data: Data
    
    func makeNSView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displaysPageBreaks = true
        pdfView.backgroundColor = NSColor(white: 0.08, alpha: 1.0)
        pdfView.document = PDFDocument(data: data)
        return pdfView
    }
    
    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document?.dataRepresentation() != data {
            nsView.document = PDFDocument(data: data)
        }
    }
}
