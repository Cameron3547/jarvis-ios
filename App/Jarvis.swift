import UIKit
import Combine
import SwiftUI
import AVFoundation
import Security

enum Vault {
    static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "bydai.jarvis",
        kSecAttrAccount as String: "access"
    ]
    static func load() -> String {
        var q = query
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    static func save(_ key: String) -> Bool {
        if key.isEmpty {
            let result = SecItemDelete(query as CFDictionary)
            return result == errSecSuccess || result == errSecItemNotFound
        }
        var values: [String: Any] = [kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status != errSecItemNotFound { return status == errSecSuccess }
        values.merge(query) { a, _ in a }
        return SecItemAdd(values as CFDictionary, nil) == errSecSuccess
    }
}

struct Turn: Decodable {
    let stop: Bool?
    let text: String?
    let reply: String?
    let error: String?
}

struct Problem: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class Assistant: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    @Published var key = Vault.load()
    @Published var active = false
    @Published var status = "ready"
    @Published var route = "check the audio route when you start"
    @Published var input = ""
    @Published var choices: [String:String] = [:]
    @Published var level = 0.0
    @Published var question = ""
    @Published var reply = ""
    private let audio = AVAudioSession.sharedInstance()
    private let synth = AVSpeechSynthesizer()
    private var phrase: AVSpeechUtterance?
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var work: Task<Void,Never>?
    private var expiry: Task<Void,Never>?
    private var run = UUID()
    private var history: [[String:String]] = []
    private var file: URL?
    private var testOnly = false
    private var credential = ""

    func start(test: Bool) {
        guard !active else { return }
        credential = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !test && credential.isEmpty { status = "enter your access key"; return }
        active = true
        testOnly = test
        status = "opening microphone"
        let id = UUID()
        run = id
        audio.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self = self, self.run == id else { return }
                guard granted else { self.end("allow microphone access in settings"); return }
                self.configure(id)
            }
        }
    }

    func configure(_ id: UUID) {
        do {
            try audio.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
            try audio.setActive(true)
            let ports = audio.availableInputs ?? []
            choices = ports.reduce(into: [String:String]()) { $0[$1.uid] = $1.portName }
            let preferred = input.isEmpty ? ports.first(where: { $0.portType == .bluetoothHFP }) : ports.first(where: { $0.uid == input })
            if !input.isEmpty && preferred == nil { throw Problem(message:"selected mic disconnected · choose automatic") }
            try audio.setPreferredInput(preferred)
            updateRoute()
            UIApplication.shared.isIdleTimerDisabled = true
            expiry = Task {
                try? await Task.sleep(nanoseconds: 900_000_000_000)
                if run == id { end("15 minute limit reached") }
            }
            listen(id)
        } catch { end(error.localizedDescription) }
    }

    func updateRoute() {
        let r = audio.currentRoute
        route = "mic · " + r.inputs.map { $0.portName }.joined(separator:", ") + "\noutput · " + r.outputs.map { $0.portName }.joined(separator:", ")
    }

    func clearFile() {
        if let url = file { try? FileManager.default.removeItem(at:url) }
        file = nil
    }

    func end(_ message: String = "mic off") {
        run = UUID()
        work?.cancel()
        expiry?.cancel()
        recorder?.stop()
        recorder = nil
        clearFile()
        player?.stop()
        player = nil
        phrase = nil
        synth.stopSpeaking(at:.immediate)
        try? audio.setActive(false, options:.notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
        level = 0
        active = false
        credential = ""
        status = message
    }

    func listen(_ id: UUID) {
        guard run == id else { return }
        work = Task {
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
                guard run == id else { return }
                updateRoute()
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
                file = url
                let settings: [String:Any] = [AVFormatIDKey:kAudioFormatMPEG4AAC, AVSampleRateKey:16000, AVNumberOfChannelsKey:1, AVEncoderBitRateKey:48000]
                let mic = try AVAudioRecorder(url:url,settings:settings)
                recorder = mic
                mic.isMeteringEnabled = true
                guard mic.record() else { throw Problem(message:"mic could not start") }
                status = testOnly ? "local test · speak for 4 seconds" : "listening"
                var last = 0.0
                var count = 0
                let began = ProcessInfo.processInfo.systemUptime
                while run == id {
                    try await Task.sleep(nanoseconds: 60_000_000)
                    guard run == id else { return }
                    guard mic.isRecording else { throw Problem(message:"mic interrupted · restart") }
                    mic.updateMeters()
                    let db = Double(mic.averagePower(forChannel:0))
                    level = min(1,max(0,(db + 65)/60))
                    let time = ProcessInfo.processInfo.systemUptime - began
                    if db > -40 { last = time; count += 1 }
                    if testOnly { if time >= 4 { break }; continue }
                    if count < 3 && time > 18 { throw Problem(message:"no speech detected · check the mic route") }
                    if (count >= 3 && time - last > 0.7) || time > 24 { break }
                }
                guard run == id else { return }
                mic.stop()
                recorder = nil
                level = 0
                let bytes = try Data(contentsOf:url)
                clearFile()
                if testOnly { try play(bytes); return }
                status = "thinking"
                try await send(bytes,id)
            } catch { if run == id { end(error.localizedDescription) } }
        }
    }
    func send(_ recording: Data,_ id: UUID) async throws {
        var request = URLRequest(url:URL(string:"https://jarvis-personal.bydai.workers.dev/turn")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 40
        request.setValue("Bearer " + credential, forHTTPHeaderField:"Authorization")
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        let payload: [String:Any] = ["audio":recording.base64EncodedString(),"history":history,"speaker":"draco"]
        request.httpBody = try JSONSerialization.data(withJSONObject:payload)
        let (data,response) = try await URLSession.shared.data(for:request)
        guard run == id else { return }
        if (response as? HTTPURLResponse)?.statusCode == 401 { throw Problem(message:"check your jarvis access key") }
        let boundary = response.mimeType == "application/octet-stream" ? data.firstIndex(of:10) : nil
        let header = boundary.map { Data(data.prefix(upTo:$0)) } ?? data
        let result = try JSONDecoder().decode(Turn.self,from:header)
        if let error = result.error { throw Problem(message:error) }
        if result.stop == true { end(); return }
        guard let text = result.text, let answer = result.reply else { throw Problem(message:"no words recognised") }
        question = text
        reply = answer
        history.append(["role":"user","content":text])
        history.append(["role":"assistant","content":answer])
        history = Array(history.suffix(9))
        if let boundary = boundary {
            do { try play(Data(data.dropFirst(boundary + 1))); return }
            catch { player = nil }
        }
        fallback()
    }

    func play(_ bytes: Data) throws {
        let out = try AVAudioPlayer(data:bytes)
        out.delegate = self
        player = out
        status = testOnly ? "local playback" : "replying"
        guard out.play() else { throw Problem(message:"audio could not play") }
        updateRoute()
    }

    func fallback() {
        status = "using iphone voice"
        let line = AVSpeechUtterance(string:reply)
        line.voice = AVSpeechSynthesisVoice(language:"en-GB")
        phrase = line
        synth.delegate = self
        synth.speak(line)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ sender: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard sender === self.player, self.active else { return }
            self.player = nil
            if self.testOnly { self.end(flag ? "local test complete" : "playback failed") }
            else if flag { self.listen(self.run) }
            else { self.fallback() }
        }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard utterance === self.phrase, self.active else { return }
            self.phrase = nil
            self.listen(self.run)
        }
    }
    func forget() {
        end()
        key = ""; question = ""; reply = ""; history = []
        status = Vault.save("") ? "key and chat cleared" : "keychain deletion failed"
    }
}

@main
struct JarvisApp: App {
    @StateObject private var ai = Assistant()
    @Environment(\.scenePhase) private var scene
    var body: some Scene {
        WindowGroup {
            ScrollView {
                VStack(spacing:20) {
                    Text("bydai   /   jarvis").font(.title2.monospaced()).foregroundStyle(.cyan)
                    Text(ai.status).font(.headline).multilineTextAlignment(.center)
                    Button { if ai.active { ai.end() } else { ai.start(test:false) } } label: {
                        VStack {
                            Image(systemName:ai.active ? "stop.fill" : "waveform").font(.largeTitle)
                            Text(ai.active ? "stop" : "start").font(.headline)
                        }.frame(width:145,height:145).background(.cyan.opacity(0.1),in:Circle())
                        .overlay(Circle().stroke(.cyan,lineWidth:2)).shadow(color:.cyan.opacity(0.4),radius:14)
                    }.tint(.cyan)
                    ProgressView(value:ai.level).tint(.cyan)
                    Text(ai.route).font(.footnote.monospaced()).frame(maxWidth:.infinity,alignment:.leading)
                    if !ai.reply.isEmpty {
                        VStack(alignment:.leading,spacing:8) {
                            Text(ai.question).foregroundStyle(.cyan)
                            Text(ai.reply)
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }
                    GroupBox {
                        Picker("mic",selection:$ai.input) {
                            Text("prefer bluetooth").tag("")
                            ForEach(ai.choices.keys.sorted(),id:\.self) { id in Text(ai.choices[id] ?? id).tag(id) }
                        }
                        Button("test mic · 4 seconds"){ ai.start(test:true) }.buttonStyle(.bordered)
                        SecureField("jarvis access key",text:$ai.key).textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                        HStack {
                            Button("save key"){ ai.status = Vault.save(ai.key.trimmingCharacters(in:.whitespacesAndNewlines)) ? "saved on this iphone" : "keychain unavailable" }
                            Spacer()
                            Button("forget",role:.destructive){ ai.forget() }
                        }.padding(.top,8)
                    }.disabled(ai.active)
                    Text("test stays on this phone. start sends speech and recent chat to your cloudflare worker. keep the app open. say “jarvis stop” or tap stop.").font(.footnote).foregroundStyle(.secondary)
                }.padding(24)
            }
            .background(Color(red:0.025,green:0.055,blue:0.105).ignoresSafeArea())
            .preferredColorScheme(.dark)
            .onChange(of:scene) { state in if state == .background && ai.active { ai.end("mic off · app in background") } }
            .onReceive(NotificationCenter.default.publisher(for:AVAudioSession.interruptionNotification)){ note in
                if ai.active, let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, type == AVAudioSession.InterruptionType.began.rawValue { ai.end("interrupted · tap start") }
            }
            .onReceive(NotificationCenter.default.publisher(for:AVAudioSession.routeChangeNotification)){ note in
                guard ai.active else { return }
                if let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt, reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { ai.end("audio disconnected · tap start") }
                else { ai.updateRoute() }
            }
        }
    }
}
