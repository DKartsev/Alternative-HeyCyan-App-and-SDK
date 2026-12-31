import SwiftUI
import AVFoundation
import Speech
import ImageIO
import CyanBridgeShared

@main
struct CyanBridgeKMPHostApp: App {
    @UIApplicationDelegateAdaptor(CyanBridgeAppDelegate.self) private var appDelegate

    init() {
        Self.keepRequestsOffTheDisk()
        VendorGlassesSetup.register()
        SdkGlassesSetup.register()
        IosSecurityBridgeImpl.register()
        LiteOpenAI.shared.host = Usage.shared
        for (key, fallback) in [("oa.voice", Usage.mini), ("oa.chat", "gpt-4.1-mini")] {
            if Usage.rates[UserDefaults.standard.string(forKey: key) ?? ""] == nil {
                UserDefaults.standard.set(fallback, forKey: key)
            }
        }
        StatusActivityController.register()
    }

    /// iOS writes requests with their headers, the account token among them, to a plain web cache. Nothing here needs
    /// that cache, so it is off for every session, and what earlier versions left there is deleted. First thing at launch.
    private static func keepRequestsOffTheDisk() {
        let files = FileManager.default
        if let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first, let app = Bundle.main.bundleIdentifier {
            let folder = caches.appendingPathComponent(app)
            for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData"] {
                try? files.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)
    }

    @StateObject private var voice = OpenAIVoice()
    @State private var warning = ""
    @State private var showOpenAI = false

    var body: some Scene {
        WindowGroup {
            // Compose handles the keyboard (imePadding) and safe areas (WindowInsets) itself.
            // Letting SwiftUI also shrink the view above the keyboard doubled the offset and
            // pushed the chat composer to the top; it also left a black band under the tab bar.
            ComposeView()
                .ignoresSafeArea()
                .overlay(alignment: .topTrailing) {
                    Button { showOpenAI = true } label: {
                        Image(systemName: "waveform.circle.fill").font(.title).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .teal).padding(6)
                    }.accessibilityLabel("OpenAI и Live Vision").padding(.trailing, 45)
                }
                .overlay(alignment: .bottom) {
                    if !warning.isEmpty {
                        Button(warning) { warning = "" }.padding().background(.regularMaterial, in: Capsule())
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LiteBudget"))) { note in
                    if let level = note.object as? Int {
                        warning = "Расходы OpenAI · " + String(level) + "% лимита"
                        if level >= 100 && voice.active { voice.stop(warning) }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LitePhoto"))) { note in
                    voice.frame(note.object as? Data)
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("OpenAISettings"))) { note in
                    let action = note.object as? String ?? "settings"
                    if action == "off" { voice.endVision(); return }
                    showOpenAI = true
                    if action != "settings" { voice.command(action) }
                }
                .sheet(isPresented: $showOpenAI, onDismiss: { voice.stop() }) { OpenAIPanel(voice: voice) }
                .onOpenURL { url in SdkGlassesSetup.handle(url: url) }
        }
    }
}

final class CyanBridgeAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // iOS takes the overnight summary's handler only before launch ends.
        IosAppHostKt.registerBackgroundTasks()
        // iOS started the app without a window because the glasses sent something ("Hey Cyan") after it had ended the
        // app: Bluetooth must be up again now, before any view. The bridges are registered in CyanBridgeKMPHostApp.init.
        if launchOptions?[.bluetoothCentrals] != nil || application.applicationState == .background {
            IosAppHostKt.restoreGlassesAfterRelaunch()
        }
        return true
    }


}

struct ComposeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        if let destination = ProcessInfo.processInfo.environment["CYANBRIDGE_SCREENSHOT_DESTINATION"],
           !destination.isEmpty {
            return MainViewControllerKt.MainViewControllerForDestination(destination: destination)
        }
        return MainViewControllerKt.MainViewController()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

private struct OpenAIPanel: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var voice: OpenAIVoice
    @AppStorage("oa.diary") private var diary = false
    @AppStorage("oa.mode") private var mode = 0
    @AppStorage("oa.interval") private var interval = 5
    @AppStorage("oa.idle") private var idle = 5
    @AppStorage("oa.speaker") private var speaker = "marin"
    @AppStorage("oa.chat") private var chat = "gpt-4.1-mini"
    @AppStorage("oa.voice") private var model = Usage.mini
    @AppStorage("oa.prompt") private var prompt = ""
    @State private var key = ""
    @State private var saved = IosSecurityBridgeImpl.shared.keychainGet(account: "oa.key") != nil
    @State private var error = ""

    var body: some View {
        NavigationStack {
            Form {
                NavigationLink("Расходы API") { Costs() }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let report = Usage.shared.report()
                    Text(String(format: "Сеанс $%.4f · День $%.4f · Месяц $%.4f", report.0.total, report.1.total, report.2.total)).font(.caption)
                    if report.4 >= 0.8 { Text(report.4 >= 0.95 ? "Достигнуто 95% бюджета" : "Достигнуто 80% бюджета").foregroundStyle(.orange) }
                }
                Section("Live Vision") {
                    Picker("Режим", selection: $mode) {
                        Text("Экономичный").tag(0)
                        Text("Стандартный").tag(1)
                        Text("По запросу").tag(2)
                    }
                    if mode != 2 {
                        Picker("Интервал", selection: $interval) {
                            ForEach([1,3,5,10,15,30], id: \.self) { Text("\($0) с") }
                        }
                    }
                    Stepper("Пауза до отключения · \(idle) мин", value: $idle, in: 1...30)
                    Button(voice.vision ? "Выключить зрение" : "Включить зрение") {
                        voice.command(voice.vision ? "off" : "vision")
                    }.disabled(!saved || !key.isEmpty)
                    HStack {
                        Button("Что я вижу?") { voice.command("look") }
                        Button("Читать") { voice.command("read") }
                        Button("Перевод") { voice.command("translate") }
                    }.buttonStyle(.borderless).disabled(!saved || !key.isEmpty || voice.busy)
                    Text(voice.cameraStatus).font(.caption)
                    Text("Снимки и звук передаются OpenAI. Интервал зависит от времени ответа очков. Для команд на русском включите распознавание речи iOS.").font(.footnote)
                }
                Section("OpenAI API · Keychain") {
                    SecureField(saved ? "Новый API-ключ" : "API-ключ", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Сохранить ключ") {
                        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace }) else {
                            error = "Проверьте ключ"; return
                        }
                        let store = IosSecurityBridgeImpl.shared
                        error = store.keychainSet(account: "oa.key", value: Data(value.utf8)) ? "" : "Ошибка записи Keychain"
                        key = ""
                        saved = store.keychainGet(account: "oa.key") != nil
                    }.disabled(key.isEmpty)
                    if saved {
                        Button("Удалить сохранённый ключ", role: .destructive) {
                            let store = IosSecurityBridgeImpl.shared
                            store.keychainDelete(account: "oa.key")
                            saved = store.keychainGet(account: "oa.key") != nil
                            error = saved ? "Ошибка удаления" : ""
                            key = ""
                        }
                    }
                    if !error.isEmpty { Text(error).foregroundStyle(.red) }
                }.disabled(voice.active)
                Section("Модели") {
                    Toggle("Разрешить плагину визуального дневника отправлять снимки OpenAI", isOn: $diary)
                    Picker("Чат и фото", selection: $chat) {
                        ForEach(["gpt-4.1-mini", "gpt-4.1"], id: \.self) { Text($0) }
                    }
                    Picker("Realtime", selection: $model) {
                        ForEach([Usage.mini, "gpt-realtime-2.1"], id: \.self) { Text($0) }
                    }
                    Picker("Голос", selection: $speaker) {
                        ForEach(["marin","cedar","coral","alloy","sage"], id: \.self) { Text($0) }
                    }
                    TextField("Системный промпт", text: $prompt, axis: .vertical).lineLimit(2...8)
                }.disabled(voice.active)
                Section("Realtime · микрофон → OpenAI") {
                    Button(voice.active ? "Завершить разговор" : "Начать разговор") {
                        if voice.active { voice.stop() }
                        else { voice.start(model: model, prompt: prompt) }
                    }.disabled(!saved || !key.isEmpty)
                    Text(voice.status)
                    if voice.active { Text(voice.route) }
                    Text(voice.transcript)
                }
            }
            .navigationTitle("CyanBridge Lite")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                if voice.active {
                    HStack {
                        Label(voice.status, systemImage: "mic.fill")
                        if voice.busy || voice.vision { Image(systemName: "camera.fill").foregroundStyle(.green) }
                        Spacer()
                        Button("Стоп") { voice.stop() }
                    }.padding().background(.regularMaterial)
                }
            }
            .toolbar { Button("Готово") { dismiss() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            voice.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
            if voice.active { voice.stop("Аудиосеанс прерван") }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { note in
            if voice.active, (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ==
                AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                voice.stop("Аудиоустройство отключено")
            }
        }
    }
}

@MainActor
private final class OpenAIVoice: ObservableObject {
    @Published var active = false
    @Published var status = "Подключите очки по Bluetooth и выберите их для аудио."
    @Published var route = ""
    @Published var transcript = ""
    private var socket: URLSessionWebSocketTask?
    private var engine: AVAudioEngine?
    private var speaker = AVAudioPlayerNode()
    private var generation = UUID()
    private var queued = 0
    @Published var vision = false
    @Published var busy = false
    @Published var cameraStatus = ""
    private let prefs = UserDefaults.standard
    private var lastQuestion = Date()
    private var nextShot = Date()
    private var shotAction = ""
    private var pending = ""
    private var lastPixels: [UInt8]?
    private var lastImage: String?
    private var history = [String]()
    private var ticket: String?
    private var currentModel = Usage.mini
    private var responding = false
    private var suppressUntil = Date.distantPast
    private var speechTask: SFSpeechRecognitionTask?
    private var recognition: SFSpeechAudioBufferRecognitionRequest?
    private var speechIndex = 0
    private var lastRecognition = Date()
    private let synthesizer = AVSpeechSynthesizer()
    private var ready = false
    private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false)!
    private let output = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!

    func stop(_ message: String = "Разговор завершён") {
        endVision()
        if let ticket {
            if responding { Usage.shared.finish(ticket,nil) } else { Usage.shared.release(ticket) }
        }
        ticket = nil
        responding = false
        history.removeAll()
        speechTask?.cancel()
        speechTask = nil
        recognition = nil
        generation = UUID()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            speaker.stop()
            engine.stop()
        }
        engine = nil
        if let previous {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
            self.previous = nil
        }
        queued = 0
        ready = false
        active = false
        status = message
    }

    func start(model: String, prompt: String) {
        guard !active, let data = IosSecurityBridgeImpl.shared.keychainGet(account: "oa.key"),
              let key = String(data: data, encoding: .utf8), !key.isEmpty,
              let url = URL(string: "wss://api.openai.com/v1/realtime?model=\(model)") else {
            pending = ""; status = "Проверьте ключ и модель"; return
        }
        currentModel = model
        Usage.shared.resetSession()
        guard reserveTurn() else { return }
        active = true
        status = "Подключение…"
        transcript = ""
        route = ""
        let id = generation
        Task {
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    SFSpeechRecognizer.requestAuthorization { _ in done.resume() }
                }
            }
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard generation == id else { return }
            guard allowed else { stop("Разрешите доступ к микрофону"); return }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let ws = URLSession.shared.webSocketTask(with: request)
            socket = ws
            ws.resume()
            Task {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                if generation == id && !ready { stop("Нет ответа OpenAI") }
            }
            do {
                while generation == id {
                    let frame = try await ws.receive()
                    guard generation == id else { return }
                    let data: Data
                    switch frame {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: continue
                    }
                    guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    switch event["type"] as? String {
                    case "session.created":
                        let format: [String: Any] = ["type": "audio/pcm", "rate": 24000]
                        var config: [String: Any] = [
                            "type": "realtime", "output_modalities": ["audio"],
                            "audio": ["input": ["format": format, "turn_detection": ["type": "server_vad", "create_response": false, "interrupt_response": false]],
                                      "output": ["format": format, "voice": prefs.string(forKey: "oa.speaker") ?? "marin"]]
                        ]
                        config["max_output_tokens"] = 768
                        config["instructions"] = prompt + " Отвечай кратко на языке пользователя. Используй последний кадр по вопросу. Не комментируй фоновые кадры."
                        send(["type": "session.update", "session": config])
                    case "session.updated":
                        if !ready { try beginAudio(id); ready = true; status = "Говорите"; startLoop(id) }
                    case "input_audio_buffer.speech_started": lastQuestion = Date()
                    case "input_audio_buffer.committed":
                        remember(event["item_id"] as? String)
                        Task {
                            try? await Task.sleep(nanoseconds: 450_000_000)
                            if generation == id && Date() > suppressUntil && shotAction.isEmpty && pending.isEmpty { respond() }
                        }
                    case "response.output_audio.delta":
                        if let s = event["delta"] as? String, let bytes = Data(base64Encoded: s) { play(bytes, id) }
                    case "response.output_audio_transcript.done":
                        transcript = event["transcript"] as? String ?? ""
                    case "response.done":
                        if let response = event["response"] as? Event {
                            if let ticket { Usage.shared.finish(ticket,response["usage"] as? Event) }
                            ticket = nil
                            responding = false
                            for item in response["output"] as? [Event] ?? [] { remember(item["id"] as? String) }
                            guard reserveTurn() else { return }
                        }
                        if let response = event["response"] as? [String: Any], response["status"] as? String == "failed" {
                            stop("OpenAI не смог сформировать ответ. Проверьте модель и лимиты.")
                        }
                    case "error":
                        let info = event["error"] as? [String: Any]
                        stop("OpenAI · " + (info?["code"] as? String ?? "проверьте параметры"))
                    default: break
                    }
                }
            } catch {
                if generation == id { stop("Ошибка подключения или аудио (\((error as NSError).code)). Проверьте ключ, модель и сеть.") }
            }
        }
    }

    private func send(_ event: [String: Any]) {
        guard let ws = socket, let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        ws.send(.string(String(decoding: data, as: UTF8.self))) { [weak self, weak ws] error in
            guard error != nil else { return }
            Task { @MainActor in
                if let ws, self?.socket === ws { self?.stop("Ошибка отправки аудио") }
            }
        }
    }

    private func beginAudio(_ id: UUID) throws {
        let session = AVAudioSession.sharedInstance()
        previous = (session.category, session.mode, session.categoryOptions)
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
        try session.setActive(true)
        if let hfp = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
            try session.setPreferredInput(hfp)
        }
        let audio = AVAudioEngine()
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0,
              let converter = AVAudioConverter(from: format, to: pcm) else {
            throw CocoaError(.featureUnsupported)
        }
        speaker = AVAudioPlayerNode()
        audio.attach(speaker)
        audio.connect(speaker, to: audio.mainMixerNode, format: output)
        input.installTap(onBus: 0, bufferSize: 2048, format: format,
                         block: Self.capture(converter, pcm) { [weak self] data in
            Task { @MainActor in
                guard let self, self.generation == id, self.queued == 0, !self.responding, !self.synthesizer.isSpeaking, self.ready else { return }
                self.recognize(data)
                self.send(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()])
            }
        })
        engine = audio
        try audio.start()
        speaker.play()
        let ports = session.currentRoute
        route = ports.inputs.map(\.portName).joined() + " → " + ports.outputs.map(\.portName).joined()
    }

    // Audio taps run outside the main actor. Supply each input buffer exactly once.
    nonisolated private static func capture(_ converter: AVAudioConverter, _ pcm: AVAudioFormat,
                                            emit: @escaping (Data) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let count = ceil(Double(buffer.frameLength) * 24000 / buffer.format.sampleRate)
            guard let out = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(count) + 32) else { return }
            var consumed = false
            var error: NSError?
            let result = converter.convert(to: out, error: &error) { _, flag in
                if consumed { flag.pointee = .noDataNow; return nil }
                consumed = true
                flag.pointee = .haveData
                return buffer
            }
            if result != .error, out.frameLength > 0, let samples = out.int16ChannelData {
                emit(Data(bytes: samples[0], count: Int(out.frameLength) * 2))
            }
        }
    }

    private func play(_ data: Data, _ id: UUID) {
        let frames = data.count / 2
        guard frames > 0, ready,
              let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(frames)),
              let samples = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for i in 0..<frames {
                let value = bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                samples[0][i] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        queued += 1
        status = "Ответ…"
        speaker.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.queued -= 1
                if self.queued == 0 { self.status = "Говорите" }
            }
        }
    }
}

private extension OpenAIVoice {
    func reserveTurn() -> Bool {
        guard let id = Usage.shared.reserve(model: currentModel, size: 4500, image: true) else {
            stop("Бюджет исчерпан или не хватает резерва")
            return false
        }
        ticket = id
        return true
    }

    func respond() {
        guard ready, let ticket, !responding else { return }
        guard Usage.shared.permitted(ticket) else { stop("Лимит расходов"); return }
        responding = true
        send(["type":"response.create"])
    }

    func remember(_ item: String?) {
        guard let item else { return }
        history.append(item)
        while history.count > 6 {
            send(["type":"conversation.item.delete","item_id":history.removeFirst()])
        }
    }

    func announce(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "ru-RU")
        synthesizer.speak(utterance)
    }

    func endVision() {
        if vision { announce("Зрение выключено") }
        vision = false
        busy = false
        pending = ""
        shotAction = ""
        LiteOpenAI.shared.cancelCapture()
        lastPixels = nil
        clearImage()
        cameraStatus = "Камера выключена"
    }

    func clearImage() {
        if let lastImage { send(["type":"conversation.item.delete","item_id":lastImage]) }
        lastImage = nil
    }

    func command(_ action: String) {
        lastQuestion = Date()
        if action == "off" { endVision(); return }
        if !active {
            pending = action
            start(model: prefs.string(forKey: "oa.voice") ?? Usage.mini, prompt: prefs.string(forKey:"oa.prompt") ?? "")
            return
        }
        if action == "talk" { return }
        guard ready else { pending = action; return }
        if action == "vision" {
            if !vision { announce("Зрение включено") }
            vision = true
            nextShot = Date()
            cameraStatus = "Зрение включено"
        } else {
            pending = action
        }
    }

    func startLoop(_ id: UUID) {
        if !pending.isEmpty {
            let action = pending
            pending = ""
            command(action)
        }
        startRecognition(id)
        Task {
            while generation == id {
                if let ticket, !Usage.shared.permitted(ticket) { stop("Лимит расходов"); return }
                let elapsed = Date().timeIntervalSince(lastQuestion)
                if vision && elapsed > Double(max(1,prefs.object(forKey:"oa.idle") as? Int ?? 5)) * 60 {
                    stop("Отключено по таймеру")
                    return
                }
                if Date().timeIntervalSince(lastRecognition) > 50 { startRecognition(id) }
                let periodic = vision && prefs.integer(forKey:"oa.mode") != 2 && Date() >= nextShot
                if !busy && !responding && ticket != nil && (periodic || !pending.isEmpty) {
                    busy = true
                    shotAction = pending
                    pending = ""
                    nextShot = Date().addingTimeInterval(Double(prefs.object(forKey:"oa.interval") as? Int ?? 5))
                    cameraStatus = "Запрашиваю AI-фото…"
                    LiteOpenAI.shared.capture()
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    func frame(_ data: Data?) {
        guard busy, ready, active, ticket != nil else { return }
        defer { busy = false; shotAction = "" }
        let forced = !shotAction.isEmpty
        guard vision || forced else { return }
        let fine = shotAction == "read" || shotAction == "translate"
        guard let data, let source = CGImageSourceCreateWithData(data as CFData,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:fine ? 1600 : 640
              ] as CFDictionary) else {
            cameraStatus = "Нет кадра. Проверьте Bluetooth и готовность камеры."
            nextShot = Date().addingTimeInterval(5)
            return
        }
        var pixels = [UInt8](repeating:0,count:1024)
        pixels.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data:raw.baseAddress,width:32,height:32,bitsPerComponent:8,bytesPerRow:32,
                                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)
            ctx?.draw(image,in:CGRect(x:0,y:0,width:32,height:32))
        }
        if !forced, let lastPixels {
            let change = zip(pixels,lastPixels).reduce(0) { $0 + abs(Int($1.0)-Int($1.1)) }
            if change < (prefs.integer(forKey:"oa.mode") == 0 ? 16 : 4) * pixels.count {
                cameraStatus = "Сцена без изменений · кадр пропущен"
                return
            }
        }
        guard let jpeg = UIImage(cgImage:image).jpegData(compressionQuality:fine ? 0.88 : 0.55) else { return }
        lastPixels = pixels
        clearImage()
        let id = "img_" + UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(20)
        lastImage = String(id)
        var content: [Event] = [["type":"input_image","image_url":"data:image/jpeg;base64,"+jpeg.base64EncodedString()]]
        if forced {
            let text = shotAction == "read" ? "Прочитай видимый текст дословно." :
                shotAction == "translate" ? "Переведи видимый текст на русский." : "Что я вижу? Опиши новый снимок."
            content.append(["type":"input_text","text":text])
        }
        let item: Event = ["type":"message","id":String(id),"role":"user","content":content]
        send(["type":"conversation.item.create","item":item])
        cameraStatus = "Отправлено \(jpeg.count / 1024) КБ · " + Date().formatted(date:.omitted,time:.standard)
        if forced { respond() }
    }

    func startRecognition(_ id: UUID) {
        lastRecognition = Date()
        speechTask?.cancel()
        recognition = nil
        speechIndex = 0
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = SFSpeechRecognizer(locale:Locale(identifier:"ru-RU")),
              recognizer.supportsOnDeviceRecognition else {
            if !route.contains("недоступны") { route += " · команды iOS недоступны" }
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        recognition = request
        speechTask = recognizer.recognitionTask(with: request) { [weak self,weak request] result,error in
            Task { @MainActor in
                guard let self, self.generation == id, let request, self.recognition === request else { return }
                if let result {
                    let segments = result.bestTranscription.segments
                    let text = segments.dropFirst(self.speechIndex).suffix(5).map(\.substring)
                        .joined(separator:" ").lowercased().replacingOccurrences(of:"ё",with:"е")
                        .trimmingCharacters(in:.punctuationCharacters)
                    for (phrase,action) in [("включи зрение","vision"),("выключи зрение","off"),("что я вижу","look"),
                                             ("посмотри еще раз","look"),("прочитай текст","read"),("переведи текст","translate")] {
                        if text.hasSuffix(phrase) {
                            self.speechIndex = segments.count
                            self.suppressUntil = Date().addingTimeInterval(2.5)
                            self.command(action)
                            break
                        }
                    }
                }
                if error != nil || result?.isFinal == true { self.lastRecognition = Date().addingTimeInterval(-48) }
            }
        }
    }

    func recognize(_ data: Data) {
        guard let recognition, let buffer = AVAudioPCMBuffer(pcmFormat:pcm,frameCapacity:AVAudioFrameCount(data.count/2)),
              let samples = buffer.int16ChannelData else { return }
        buffer.frameLength = buffer.frameCapacity
        data.copyBytes(to:UnsafeMutableRawBufferPointer(start:samples[0],count:data.count))
        recognition.append(buffer)
    }
}
