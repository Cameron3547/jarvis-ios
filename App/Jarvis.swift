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
            VoiceHome(ai: ai)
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

private let ice = Color(red:0.35,green:0.94,blue:0.95)
private let ink = Color(red:0.025,green:0.044,blue:0.085)

private struct VoiceField: View {
    let active: Bool
    let level: Double
    let processing: Bool
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        TimelineView(.animation(minimumInterval: active ? 1.0/24 : 1.0/10, paused: reduced)) { clock in
            let t = reduced ? 0.0 : clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 628.318530718)
            Canvas { context, size in
                let radius = Double(min(size.width,size.height)) * 0.48
                let power = reduced ? 0 : level
                let speed = active ? (processing ? 2.0 : 1.2) : 0.3
                let phase = speed * t
                context.translateBy(x:size.width/2,y:size.height/2)
                let colour = GraphicsContext.Shading.linearGradient(
                    Gradient(colors:[Color(red:0.34,green:0.42,blue:1),accent,.white,accent]),
                    startPoint:CGPoint(x:-radius,y:radius),endPoint:CGPoint(x:radius,y:-radius))
                for i in 0..<120 {
                    let a = Double(i) * .pi / 60
                    let major = i % 10 == 0
                    let r = major ? 0.94 : 0.979
                    var tick = Path()
                    tick.move(to:CGPoint(x:radius*r*cos(a),y:radius*r*sin(a)))
                    tick.addLine(to:CGPoint(x:radius*cos(a),y:radius*sin(a)))
                    context.stroke(tick,with:.color(accent.opacity(major ? 0.7 : 0.24)),lineWidth:1)
                }
                context.blendMode = .plusLighter
                for ring in 0..<26 {
                    let u = Double(ring)/25
                    var path = Path()
                    for n in 0...128 {
                        let a = Double(n) * .pi / 64
                        let ripple = sin(3*a + phase + 4*u) * (0.065 + 0.08*power)
                        let wave = cos(5*a - phase + 3*u) * 0.035
                        let r = radius * (0.46 + 0.24*u + ripple + wave + power*0.05)
                        let point = CGPoint(x:r*cos(a),y:r*sin(a))
                        if n == 0 { path.move(to:point) } else { path.addLine(to:point) }
                    }
                    path.closeSubpath()
                    context.opacity = ring % 5 == 0 ? 0.64 : 0.23
                    context.stroke(path,with:colour,lineWidth:0.85)
                }
                context.opacity = 1
                for i in 0..<3 {
                    let angle = phase + Double(i)*2.0943951
                    let x = radius * 0.89 * cos(angle)
                    let y = radius * 0.89 * sin(angle)
                    context.fill(Path(ellipseIn:CGRect(x:x-2,y:y-2,width:4,height:4)),with:.color(accent))
                }
            }
        }
        .background(RadialGradient(colors:[accent.opacity(0.06),accent.opacity(0.18),.clear],center:.center,startRadius:5,endRadius:132))
        .overlay {
            Image(systemName: processing ? "ellipsis" : active ? "waveform" : "mic.fill")
                .font(.system(size:31,weight:.medium)).foregroundStyle(.white)
                .shadow(color:accent,radius:10)
        }
        .accessibilityHidden(true)
    }
}

@MainActor
private struct VoiceHome: View {
    @ObservedObject var ai: Assistant
    @State private var settings = false
    @State private var confirmForget = false
    private var thinking: Bool { ai.status == "thinking" }
    private var accent: Color {
        if thinking { return Color(red:0.77,green:0.60,blue:1) }
        if ai.status == "replying" || ai.status == "using iphone voice" { return Color(red:0.38,green:0.65,blue:1) }
        return ice
    }
    private var needsKey: Bool { ai.key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    private var heading: String {
        if ai.active { return ai.status }
        if !["ready","mic off","saved on this iphone","key and chat cleared"].contains(ai.status) { return "session ended" }
        return needsKey ? "welcome, cammy" : "ready, sir"
    }
    private var caption: String {
        if ai.active { return ai.route }
        if heading == "session ended" { return ai.status }
        if needsKey { return "add your access key to get started" }
        if ["ready","mic off","saved on this iphone"].contains(ai.status) { return "tap below to start a conversation" }
        return ai.status
    }
    private func toggle() {
        if ai.active { ai.end() }
        else if needsKey { settings = true }
        else { ai.start(test:false) }
    }
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:"waveform").font(.title2.bold()).foregroundStyle(ice)
                Text("jarvis").font(.system(size:27,weight:.semibold,design:.rounded))
                Text("bydai").font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button { settings = true } label: {
                    Image(systemName:"slider.horizontal.3").frame(width:46,height:46)
                        .background(.white.opacity(0.08),in:Circle())
                }.disabled(ai.active).accessibilityLabel("audio and settings")
            }.padding(.horizontal,22).padding(.vertical,8)
            GeometryReader { geo in
                ScrollView(showsIndicators:false) {
                    VStack(spacing:14) {
                        Spacer(minLength:4)
                        VoiceField(active:ai.active,level:ai.level,processing:thinking,accent:accent)
                            .frame(height:min(305,max(178,geo.size.height*0.5)))
                        Text(heading).font(.system(.title,design:.rounded,weight:.semibold))
                            .multilineTextAlignment(.center)
                        Text(caption).font(.subheadline).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).lineSpacing(4)
                        if ai.active {
                            ProgressView(value:ai.level).tint(accent).frame(maxWidth:180)
                                .accessibilityLabel("microphone level")
                        }
                        Spacer(minLength:8)
                        if !ai.reply.isEmpty {
                            VStack(alignment:.leading,spacing:12) {
                                Text(ai.question).font(.subheadline).foregroundStyle(.secondary)
                                HStack(alignment:.top,spacing:10) {
                                    Image(systemName:"waveform").foregroundStyle(ice)
                                    Text(ai.reply).lineSpacing(4).textSelection(.enabled)
                                }
                            }.frame(maxWidth:.infinity,alignment:.leading).padding(18)
                            .background(.white.opacity(0.055),in:RoundedRectangle(cornerRadius:22))
                            .overlay(RoundedRectangle(cornerRadius:22).stroke(.white.opacity(0.09)))
                        }
                    }.padding(.horizontal,22).frame(minHeight:geo.size.height)
                }
            }
            Button(action:toggle) {
                Label(ai.active ? "end session" : needsKey ? "set up jarvis" : "start conversation",
                      systemImage:ai.active ? "stop.fill" : needsKey ? "key.fill" : "mic.fill")
                    .font(.headline).frame(maxWidth:.infinity).padding(.vertical,19)
                    .foregroundStyle(ink).background(ai.active ? Color(red:1,green:0.61,blue:0.56) : ice,in:Capsule())
            }.buttonStyle(.plain).padding(.horizontal,22).padding(.vertical,14)
            Text(ai.active ? "say “jarvis stop” to finish" : "keep the app open during a session")
                .font(.footnote).foregroundStyle(.secondary).padding(.bottom,10)
        }
        .background(LinearGradient(colors:[Color(red:0.045,green:0.10,blue:0.16),ink,.black],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
        .tint(ice)
        .sheet(isPresented:$settings) { preferences }
    }

    private var preferences: some View {
        NavigationStack {
            Form {
                Section("audio") {
                    Picker("microphone",selection:$ai.input) {
                        Text("prefer bluetooth").tag("")
                        ForEach(ai.choices.keys.sorted(),id:\.self) { id in Text(ai.choices[id] ?? id).tag(id) }
                    }
                    Button { settings = false; ai.start(test:true) } label: {
                        Label("test mic · 4 seconds",systemImage:"waveform")
                    }
                    Text("the test plays back locally. available microphones appear after the first test.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("access") {
                    SecureField("jarvis access key",text:$ai.key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("save on this iphone") {
                        let clean = ai.key.trimmingCharacters(in:.whitespacesAndNewlines)
                        if Vault.save(clean) { ai.key = clean; ai.status = "saved on this iphone"; settings = false }
                        else { ai.status = "keychain unavailable" }
                    }.disabled(needsKey)
                    if ai.status == "keychain unavailable" { Text(ai.status).foregroundStyle(.orange) }
                    Button("forget key and chat",role:.destructive) { confirmForget = true }
                        .confirmationDialog("clear the saved key and chat?",isPresented:$confirmForget,titleVisibility:.visible) {
                            Button("clear both",role:.destructive) { ai.forget() }
                        }
                }
                Section("privacy") {
                    Text("starting a conversation sends speech and recent chat to your cloudflare worker. the mic switches off when you leave the app.").font(.footnote)
                }
            }.navigationTitle("settings")
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("done"){ settings = false } } }
        }.tint(ice)
    }
}
