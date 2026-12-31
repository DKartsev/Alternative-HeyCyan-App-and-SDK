import SwiftUI
import AVFoundation
import CyanBridgeShared

@main
struct CyanBridgeKMPHostApp: App {
    /// Background model downloads need the app delegate's handleEventsForBackgroundURLSession.
    @UIApplicationDelegateAdaptor(CyanBridgeAppDelegate.self) private var appDelegate

    init() {
        Self.keepRequestsOffTheDisk()
        VendorGlassesSetup.register()
        SdkGlassesSetup.register()
        IosSecurityBridgeImpl.register()
        LocalModelBridgeImpl.register()
        LiteRtModelBridgeImpl.register()
        // The lock-screen status (Live Activity), then the model download session: that one reattaches downloads
        // from an earlier launch, which can update the status at once. After IosSecurityBridgeImpl (the download
        // token is in the Keychain).
        StatusActivityController.register()
        ModelDownloadSession.register()
        // CYANBRIDGE_LITERT_SELFTEST=1: download the catalog's LiteRT models and run each once; the report goes to
        // Documents/litert-selftest.txt and cyanbridge-debug.log.
        if ProcessInfo.processInfo.environment["CYANBRIDGE_LITERT_SELFTEST"] == "1" {
            LiteRtModelBridgeImpl.runSelfTest { report in NSLog("LITERT_SELFTEST %@", report) }
        }
        if let selfTest = ProcessInfo.processInfo.environment["CYANBRIDGE_LOCAL_MODEL_SELFTEST"], !selfTest.isEmpty {
            IosLocalModels.shared.runSelfTest(modelName: selfTest)
        }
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

    @State private var showOpenAI = false

    var body: some Scene {
        WindowGroup {
            // Compose handles the keyboard (imePadding) and safe areas (WindowInsets) itself.
            // Letting SwiftUI also shrink the view above the keyboard doubled the offset and
            // pushed the chat composer to the top; it also left a black band under the tab bar.
            ComposeView()
                .ignoresSafeArea()
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("OpenAISettings"))) { _ in
                    showOpenAI = true
                }
                .sheet(isPresented: $showOpenAI) { OpenAIPanel() }
                .onOpenURL { url in SdkGlassesSetup.handle(url: url) }
        }
    }
}

/// iOS relaunches the app in the background when a model download of the background session ends; the session
/// (ModelDownloadSession) calls the completion handler once it has delivered every event.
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

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        ModelDownloadSession.shared.handleEvents(forSession: identifier, completion: completionHandler)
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
    @StateObject private var voice = OpenAIVoice()
    @AppStorage("oa.enabled") private var enabled = false
    @AppStorage("oa.chat") private var chat = "gpt-4.1-mini"
    @AppStorage("oa.voice") private var model = "gpt-realtime"
    @AppStorage("oa.prompt") private var prompt = ""
    @State private var key = ""
    @State private var saved = IosSecurityBridgeImpl.shared.keychainGet(account: "oa.key") != nil
    @State private var error = ""

    var body: some View {
        NavigationStack {
            Form {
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
                        if !saved { enabled = false }
                    }.disabled(key.isEmpty)
                    if saved {
                        Button("Удалить сохранённый ключ", role: .destructive) {
                            enabled = false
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
                    Toggle("Чат и фото через OpenAI", isOn: $enabled).disabled(!saved && !enabled)
                    Text("В режиме локального ИИ заменяет удалённый сервер. Запросы и выбранные фото передаются OpenAI. API оплачивается отдельно.")
                    Picker("Чат и фото", selection: $chat) {
                        ForEach(["gpt-4.1-mini", "gpt-4.1", "gpt-4o-mini"], id: \.self) { Text($0) }
                    }
                    Picker("Голос", selection: $model) {
                        ForEach(["gpt-realtime", "gpt-realtime-mini", "gpt-realtime-2.1"], id: \.self) { Text($0) }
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
            .navigationTitle("OpenAI")
            .toolbar { Button("Готово") { dismiss() } }
        }
        .onDisappear { voice.stop() }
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
    private var ready = false
    private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false)!
    private let output = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!

    func stop(_ message: String = "Разговор завершён") {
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
            status = "Проверьте ключ и модель"; return
        }
        active = true
        status = "Подключение…"
        transcript = ""
        route = ""
        let id = generation
        Task {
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
                            "audio": ["input": ["format": format, "turn_detection": ["type": "server_vad"]],
                                      "output": ["format": format, "voice": "marin"]]
                        ]
                        if !prompt.isEmpty { config["instructions"] = prompt }
                        send(["type": "session.update", "session": config])
                    case "session.updated":
                        if !ready { try beginAudio(id); ready = true; status = "Говорите" }
                    case "response.output_audio.delta":
                        if let s = event["delta"] as? String, let bytes = Data(base64Encoded: s) { play(bytes, id) }
                    case "response.output_audio_transcript.done":
                        transcript = event["transcript"] as? String ?? ""
                    case "response.done":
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
                guard let self, self.generation == id, self.queued == 0 else { return }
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
