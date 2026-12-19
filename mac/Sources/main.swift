// Saysy: speak anywhere on your Mac. With Accessibility your words are typed where you are;
// without it they land on the clipboard, ready for ⌘V.
// Transcription via your Claude Code login, your Codex (ChatGPT) login, Apple on-device speech,
// or a local Whisper model run with MLX (Apple Silicon, opt-in download).
// Build: see install.sh

import Cocoa
import AVFoundation
import Speech
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI
import ScreenCaptureKit
import CoreMedia

// MARK: - Logging

// Saysy keeps no logs. Only a developer build (swiftc -D SAYSY_DEBUG, or SAYSY_DEBUG=1 bash install.sh)
// writes a diagnostic file, and even that never contains what you say: only counts, app names and errors.
#if SAYSY_DEBUG
let logURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("Saysy.log")
}()
let logQueue = DispatchQueue(label: "saysy.log")
func log(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
    logQueue.async {
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.data(using: .utf8)!.write(to: logURL)
        }
    }
}
#else
@inline(__always) func log(_ s: @autoclosure () -> String) {}
#endif

// MARK: - Settings

enum Engine: String, CaseIterable {
    case claude, codex, apple, mlx
    var title: String {
        switch self {
        case .claude: return "Claude (your Claude Code login)"
        case .codex: return "Codex (your ChatGPT login)"
        case .apple: return "Apple on-device (offline)"
        case .mlx: return "Local model"
        }
    }
    /// Shown only where a local backend exists (on the Mac: MLX, Apple Silicon only).
    static var hasMLX: Bool { Local.backend != nil }
}

/// The local models (both under 1B parameters). Nothing is downloaded until you pick one and confirm.
enum LocalModel: String, CaseIterable {
    case whisper, parakeet
    var title: String { self == .whisper ? "Multilingual (recommended)" : "High accuracy English" }
    var detail: String {
        self == .whisper ? "Whisper Turbo, 4-bit. English, Hindi and more."
                         : "Parakeet 0.6B. English only, very accurate."
    }
    var repo: String { self == .whisper ? "mlx-community/whisper-large-v3-turbo-q4" : "mlx-community/parakeet-tdt-0.6b-v3" }
    /// The files Saysy fetches, with their exact sizes (checked when deciding if the model is ready).
    var files: [(String, Int64?)] {
        self == .whisper ? [("config.json", nil), ("weights.npz", 463_664_664)]
                         : [("config.json", nil), ("model.safetensors", 2_508_288_736)]
    }
    var modelBytes: Int64 { files.compactMap { $0.1 }.reduce(0, +) }
    var module: String { self == .whisper ? "mlx_whisper" : "parakeet_mlx" }
    /// mlx-whisper lists PyTorch as a dependency but never imports it to transcribe, so it is left out (saves about 400 MB).
    var packages: String { self == .whisper ? "mlx numpy numba scipy tqdm more-itertools tiktoken huggingface_hub" : "parakeet-mlx" }
    var noDeps: String { self == .whisper ? "mlx-whisper" : "" }
    var supportsHindi: Bool { self == .whisper }
}

enum QuickToggle: String, CaseIterable {
    case threeDouble, threeSingle, fourDouble, keyboard
    var title: String {
        switch self {
        case .threeDouble: return "Three-finger double tap"
        case .threeSingle: return "Three-finger tap"
        case .fourDouble: return "Four-finger double tap"
        case .keyboard: return "Keyboard shortcut only"
        }
    }
    var fingers: Int { switch self { case .fourDouble: return 4; case .keyboard: return 0; default: return 3 } }
    var double: Bool { self != .threeSingle }
}

enum Lang: String, CaseIterable {
    case en, hi
    var title: String { self == .en ? "English" : "Hindi (हिन्दी)" }
    var appleLocale: String { self == .en ? "en-US" : "hi-IN" }
}

struct Settings {
    static var d: UserDefaults { .standard }
    static var engine: Engine {
        get {
            let e = Engine(rawValue: d.string(forKey: "engine") ?? "") ?? .claude
            return e == .mlx && !Engine.hasMLX ? .claude : e   // e.g. settings copied from an Apple Silicon Mac to an Intel one
        }
        set { d.set(newValue.rawValue, forKey: "engine") }
    }
    static var lang: Lang {
        get { Lang(rawValue: d.string(forKey: "lang") ?? "") ?? .en }
        set { d.set(newValue.rawValue, forKey: "lang") }
    }
    /// The trackpad gesture that starts or pauses listening. ⌃⌥D always works as well.
    static var quickToggle: QuickToggle {
        get {
            if let q = QuickToggle(rawValue: d.string(forKey: "quickToggle") ?? "") { return q }
            if d.object(forKey: "trackpadTap") != nil, !d.bool(forKey: "trackpadTap") { return .keyboard } // older switch
            return .threeDouble
        }
        set { d.set(newValue.rawValue, forKey: "quickToggle") }
    }
    /// Type straight into apps (default), or copy every sentence for ⌘V. Only copies when the user picks it.
    static var copyMode: Bool {
        get { d.bool(forKey: "copyMode") }
        set { d.set(newValue, forKey: "copyMode") }
    }
    static var localModel: LocalModel {
        get { LocalModel(rawValue: d.string(forKey: "localModel") ?? "") ?? .whisper }
        set { d.set(newValue.rawValue, forKey: "localModel") }
    }
    static var autoStart: Bool {
        get { d.object(forKey: "autoStart") == nil ? true : d.bool(forKey: "autoStart") }
        set { d.set(newValue, forKey: "autoStart") }
    }
}

/// Whether Saysy has any permission to type into other apps.
func typingAllowed() -> Bool {
    // On macOS 27 this is true once Saysy is in System & App Protection Override, either for the whole
    // Mac or for chosen apps. Whether a given app accepts the text is decided per sentence (see insert).
    return AXIsProcessTrusted()
}

// MARK: - Credentials

enum Creds {
    private static var claudeCache: (token: String, exp: Double)?

    static func shell(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude Code stores its claude.ai OAuth token in the login keychain (macOS) or ~/.claude/.credentials.json.
    static func claudeToken() -> String? {
        let now = Date().timeIntervalSince1970 * 1000
        if let c = claudeCache, c.exp > now + 60_000 { return c.token }
        var json: String? = shell("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"])
        if json == nil {
            let f = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/.credentials.json")
            json = try? String(contentsOf: f, encoding: .utf8)
        }
        guard let j = json, let data = j.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let tok = oauth["accessToken"] as? String, !tok.isEmpty else {
            claudeCache = nil
            return nil   // signed out (Claude Code leaves an empty token behind)
        }
        let exp = (oauth["expiresAt"] as? Double) ?? (now + 3_600_000)
        if exp > 0 && exp < now { log("claude token expired"); claudeCache = nil; return nil }
        claudeCache = (tok, exp)
        return tok
    }
    static func invalidateClaude() { claudeCache = nil }

    /// Whether a usable Claude Code login exists (signed in, not expired).
    static func hasClaudeLogin() -> Bool { claudeToken() != nil }

    static func codexAuth() -> (token: String, account: String?)? {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        guard let data = try? Data(contentsOf: home.appendingPathComponent("auth.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let tok = tokens["access_token"] as? String else { return nil }
        return (tok, tokens["account_id"] as? String)
    }
}

// MARK: - Audio capture (16 kHz mono)

final class AudioCapture {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    var onChunk: ((Data, AVAudioPCMBuffer, Float) -> Void)?
    private(set) var running = false

    func start() throws {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { throw NSError(domain: "Saysy", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input (permission?)"]) }
        converter = AVAudioConverter(from: fmt, to: target)
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buf, _ in self?.process(buf) }
        engine.prepare()
        try engine.start()
        running = true
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
    }

    private func process(_ buf: AVAudioPCMBuffer) {
        guard let conv = converter else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * target.sampleRate / buf.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buf
        }
        let n = Int(out.frameLength)
        guard n > 0, let ch = out.floatChannelData?[0] else { return }
        var data = Data(count: n * 2)
        var sum: Float = 0
        data.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<n {
                let s = max(-1, min(1, ch[i]))
                sum += s * s
                p[i] = Int16(s * 32767)
            }
        }
        let db = 20 * log10(max(sqrt(sum / Float(n)), 1e-7))
        onChunk?(data, out, db)
    }
}

// MARK: - Speech sessions

typealias TextHandler = (_ text: String, _ final: Bool) -> Void
typealias ErrorHandler = (_ message: String) -> Void

/// Live typing for engines that resend the whole phrase so far (Claude's stream, Apple's partial results).
/// The service may still revise what it heard, so a word goes out only once it is not the last word and
/// has come back unchanged in two updates in a row. Everything works in whole words, never characters,
/// so a revised word can never leave half a word behind. Words go out as you speak. Only while the phrase
/// so far could still be a voice command are they held, so Saysy can decide at the end: in a text box
/// only "new line" is held (it presses Return when said on its own), with no text box every command is.
final class StablePrefix {
    /// Whether a text box had focus when the phrase started; nil until Saysy knows, or if it can't tell.
    var fieldFocused: Bool?
    private var sentWords: [String] = []
    private var prev: [String] = []

    private static func norm(_ w: Substring) -> String { String(w.lowercased().filter { $0.isLetter || $0.isNumber }) }
    private static func norm(_ w: String) -> String { norm(Substring(w)) }

    /// Where the untyped words start in `words`: right after the last typed word, looked for near where it
    /// should be. If the service merged or split a word since ("say see" became "Saysy"), the point whose
    /// letters so far best match the letters already typed.
    private func start(_ words: [Substring]) -> Int {
        let n = sentWords.count
        guard let last = sentWords.last.map(Self.norm) else { return 0 }
        for j in [n - 1, max(n - 2, 0), n, max(n - 3, 0), n + 1] where j < words.count && Self.norm(words[j]) == last {
            return j + 1
        }
        let typed = sentWords.reduce(0) { $0 + Self.norm($1).count }
        var best = 0, bestGap = typed, len = 0
        for (i, w) in words.enumerated() {
            len += Self.norm(w).count
            let gap = abs(len - typed)
            if gap < bestGap { best = i + 1; bestGap = gap }
        }
        return best
    }

    /// The newly settled words in `t`, ready to type, or nil if there are none yet.
    func partial(_ t: String, engine: String) -> String? {
        let words = t.split(whereSeparator: { $0.isWhitespace })
        let before = prev
        prev = words.map(String.init)
        if sentWords.isEmpty {
            let said = words.joined(separator: " ")
            let hold = fieldFocused == true ? AppDelegate.couldBeNewline(said) : AppDelegate.couldBeCommand(said)
            if hold { return nil }
        }
        var settled = 0
        while settled + 1 < words.count, settled < before.count, before[settled] == String(words[settled]) { settled += 1 }
        let from = start(words)
        guard settled > from else { return nil }
        let new = words[from..<settled].map(String.init)
        let piece = (sentWords.isEmpty ? "" : " ") + new.joined(separator: " ")
        sentWords += new
        return piece
    }

    /// What is left of the finished phrase `t`, ending with a space, or nil if nothing was typed live.
    func final(_ t: String) -> String? {
        defer { sentWords = []; prev = [] }
        guard !sentWords.isEmpty else { return nil }
        let words = t.split(whereSeparator: { $0.isWhitespace })
        let from = min(start(words), words.count)
        let rest = words[from...].joined(separator: " ")
        return rest.isEmpty ? " " : " " + rest + " "
    }
}

/// Batch engines (Codex, local models) upload each phrase at once, so answers can come back out of order.
/// Each phrase takes a ticket when it ends and its result is handed on only after the ones before it.
enum InOrder {
    private static let q = DispatchQueue(label: "saysy.inorder")
    private static var next = 0, due = 0
    private static var waiting: [Int: () -> Void] = [:]
    static func ticket() -> Int { q.sync { defer { next += 1 }; return next } }
    static func done(_ t: Int, _ work: @escaping () -> Void = {}) {
        q.async {
            waiting[t] = work
            while let w = waiting.removeValue(forKey: due) { due += 1; w() }
        }
    }
}

protocol SpeechSession: AnyObject {
    func feed(_ pcm: Data, _ buf: AVAudioPCMBuffer)
    func finish()
    func cancel()
}

/// Claude Code's /voice speech-to-text stream (uses your claude.ai subscription login).
final class ClaudeSession: NSObject, SpeechSession, URLSessionWebSocketDelegate {
    private let q = DispatchQueue(label: "saysy.claude")
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!
    private var isOpen = false
    private var done = false
    private var pending: [Data] = []
    private var closeWhenOpen = false
    private var keepAlive: DispatchSourceTimer?
    private var current = ""
    private var committed = ""
    private let onText: TextHandler
    private let onError: ErrorHandler
    /// Called with words that are settled while you are still talking. The final call carries the rest plus a space.
    var onLive: ((_ text: String, _ final: Bool) -> Void)?
    private let typer = StablePrefix()
    var fieldFocused: Bool? { get { typer.fieldFocused } set { typer.fieldFocused = newValue } }

    init(token: String, lang: Lang, onText: @escaping TextHandler, onError: @escaping ErrorHandler) {
        self.onText = onText
        self.onError = onError
        super.init()
        let base = ProcessInfo.processInfo.environment["VOICE_STREAM_BASE_URL"] ?? "wss://api.anthropic.com"
        var c = URLComponents(string: base + "/api/ws/speech_to_text/voice_stream")!
        c.queryItems = [
            .init(name: "encoding", value: "linear16"),
            .init(name: "sample_rate", value: "16000"),
            .init(name: "channels", value: "1"),
            .init(name: "endpointing_ms", value: "300"),
            .init(name: "utterance_end_ms", value: "1000"),
            .init(name: "language", value: lang.rawValue),
            .init(name: "use_conversation_engine", value: "true"),   // live text while you speak, like Claude Code
        ]
        var req = URLRequest(url: c.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("cli", forHTTPHeaderField: "x-app")
        req.setValue("claude-cli/2.1.340 (external, cli)", forHTTPHeaderField: "User-Agent")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        let oq = OperationQueue(); oq.underlyingQueue = q; oq.maxConcurrentOperationCount = 1
        session = URLSession(configuration: .default, delegate: self, delegateQueue: oq)
        task = session.webSocketTask(with: req)
        task.resume()
        receive()
    }

    func urlSession(_ s: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol p: String?) {
        isOpen = true
        log("claude: stream open")
        sendJSON(["type": "KeepAlive"])
        for d in pending { task.send(.data(d)) { _ in } }
        pending.removeAll()
        if closeWhenOpen { sendJSON(["type": "CloseStream"]) }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 8, repeating: 8)
        t.setEventHandler { [weak self] in self?.sendJSON(["type": "KeepAlive"]) }
        t.resume()
        keepAlive = t
    }

    func urlSession(_ s: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        log("claude: closed code=\(code.rawValue) reason=\(reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")")
        wrapUp()
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, !done {
            let status = (t.response as? HTTPURLResponse)?.statusCode ?? 0
            log("claude: error status=\(status) \(error.localizedDescription)")
            if status == 401 || status == 403 {
                Creds.invalidateClaude()
                onError("Claude login rejected (\(status)). Open Claude Code once to refresh your login.")
            } else if !isOpen {
                onError("Couldn't reach Claude speech service: \(error.localizedDescription)")
            }
        }
        wrapUp()
    }

    private func receive() {
        task.receive { [self] result in
            switch result {
            case .success(let msg):
                switch msg {
                case .string(let s): handle(s)
                case .data(let d): handle(String(data: d, encoding: .utf8) ?? "")
                @unknown default: break
                }
                if !done { receive() }
            case .failure:
                // Before the stream opens, the task's completion reports why (e.g. 401), so let it handle that.
                q.async { if self.isOpen { self.wrapUp() } }
            }
        }
    }

    private func handle(_ s: String) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any],
              let type = obj["type"] as? String else { log("claude <- unparsed (\(s.count) bytes)"); return }
        log("claude <- \(type)\((obj["data"] as? String).map { " (\($0.count) chars)" } ?? "")")
        switch type {
        case "TranscriptText":
            var t = (obj["data"] as? String) ?? ""
            // The service may resend everything said so far; strip what we already pasted.
            if !committed.isEmpty, t.hasPrefix(committed) { t = String(t.dropFirst(committed.count)) }
            current = t
            live(t)
        case "TranscriptEndpoint":
            commit()
        case "TranscriptError", "error":
            let m = (obj["description"] as? String) ?? (obj["message"] as? String) ?? (obj["error_code"] as? String) ?? "unknown"
            onError("Claude speech error: \(m)")
        default: break
        }
    }

    /// The stream resends the whole utterance so far: type its settled words right away.
    private func live(_ t: String) {
        guard let onLive, let piece = typer.partial(t, engine: "claude") else { return }
        onLive(piece, false)
    }

    private func commit() {
        if let onLive, let rest = typer.final(current) {
            onLive(rest, true)
        } else {
            let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { onText(t, true) }
        }
        committed += current
        current = ""
    }

    private func sendJSON(_ o: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return }
        task.send(.string(s)) { _ in }
    }

    func feed(_ pcm: Data, _ buf: AVAudioPCMBuffer) {
        q.async { [self] in
            guard !done else { return }
            if isOpen { task.send(.data(pcm)) { _ in } } else { pending.append(pcm) }
        }
    }

    func finish() {
        q.async { [self] in
            guard !done else { return }
            // The service sends one final transcript (TranscriptText + TranscriptEndpoint) only after CloseStream.
            if isOpen { sendJSON(["type": "CloseStream"]) } else { closeWhenOpen = true }
            q.asyncAfter(deadline: .now() + 4) { [self] in
                if !done { task.cancel(with: .normalClosure, reason: nil); wrapUp() }
            }
        }
    }

    func cancel() {
        q.async { [self] in current = ""; done = true; cleanup() }
    }

    private func wrapUp() {
        guard !done else { return }
        commit()
        done = true
        cleanup()
    }

    private func cleanup() {
        keepAlive?.cancel(); keepAlive = nil
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }
}

/// Codex / ChatGPT transcribe endpoint (uses your ChatGPT login from ~/.codex/auth.json). One request per utterance.
final class CodexSession: SpeechSession {
    private var audio = Data()
    private let q = DispatchQueue(label: "saysy.codex")
    private let auth: (token: String, account: String?)
    private let lang: Lang
    private let onText: TextHandler
    private let onError: ErrorHandler

    init(auth: (token: String, account: String?), lang: Lang, onText: @escaping TextHandler, onError: @escaping ErrorHandler) {
        self.auth = auth; self.lang = lang; self.onText = onText; self.onError = onError
    }

    func feed(_ pcm: Data, _ buf: AVAudioPCMBuffer) { q.async { self.audio.append(pcm) } }
    func cancel() { q.async { self.audio = Data() } }

    func finish() {
        let ticket = InOrder.ticket()
        q.async { [self] in
            guard audio.count > 16000 * 2 / 3 else { InOrder.done(ticket); return } // < ~0.33 s: ignore
            onText("…", false)
            let wav = Self.wav(audio)
            let boundary = "saysy-\(UUID().uuidString)"
            var body = Data()
            func add(_ s: String) { body.append(s.data(using: .utf8)!) }
            add("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
            body.append(wav)
            add("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n\(lang.rawValue)\r\n--\(boundary)--\r\n")
            var req = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/transcribe")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 30
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(auth.token)", forHTTPHeaderField: "Authorization")
            req.setValue("Codex Desktop", forHTTPHeaderField: "originator")
            req.setValue("Codex Desktop/26.1 (macos; arm64)", forHTTPHeaderField: "User-Agent")
            if let a = auth.account { req.setValue(a, forHTTPHeaderField: "ChatGPT-Account-Id") }
            req.httpBody = body
            URLSession.shared.dataTask(with: req) { data, resp, err in
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let text = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["text"] as? String
                log("codex: status=\(status) err=\(err?.localizedDescription ?? "-") text=\(text?.count ?? -1) chars")
                InOrder.done(ticket) {
                    if let text { self.onText(text.trimmingCharacters(in: .whitespacesAndNewlines), true) }
                    else if status == 401 || status == 403 { self.onError("Codex login rejected (\(status)). Open Codex once to refresh your login.") }
                    else { self.onError("Codex transcription failed (\(status == 0 ? (err?.localizedDescription ?? "network") : String(status)))") }
                }
            }.resume()
        }
    }

    static func wav(_ pcm: Data) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + pcm.count)); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }
}

/// Apple's built-in speech recognizer (on-device where supported). Free, offline fallback.
final class AppleSession: SpeechSession {
    private let req = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var done = false
    private var last = ""
    /// Like Claude: settled words are typed while you talk. Set before any audio arrives.
    var onLive: ((_ text: String, _ final: Bool) -> Void)?
    private let typer = StablePrefix()
    var fieldFocused: Bool? { get { typer.fieldFocused } set { typer.fieldFocused = newValue } }

    init?(lang: Lang, onText: @escaping TextHandler, onError: @escaping ErrorHandler) {
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: lang.appleLocale)), rec.isAvailable else {
            onError("Apple speech recognition isn't available for \(lang.title)")
            return nil
        }
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        if #available(macOS 13, *) { req.addsPunctuation = true }
        task = rec.recognitionTask(with: req) { [self] res, err in
            if let res {
                last = res.bestTranscription.formattedString
                if res.isFinal { if !done { done = true; commit(onText) } }
                else if let onLive, let piece = typer.partial(last, engine: "apple") { onLive(piece, false) }
            }
            if let err, !done {
                done = true
                log("apple: \(err.localizedDescription)")
                if !last.isEmpty { commit(onText) }
            }
        }
    }

    private func commit(_ onText: TextHandler) {
        if let onLive, let rest = typer.final(last) { onLive(rest, true) } else { onText(last, true) }
    }

    func feed(_ pcm: Data, _ buf: AVAudioPCMBuffer) { req.append(buf) }
    func finish() { req.endAudio() }
    func cancel() { done = true; task?.cancel() }
}

// MARK: - Local models (opt-in)

/// A local speech engine for one platform, behind one shape: install a model (model first, then the
/// engine), remove it, and serve it from a small 127.0.0.1 server that keeps it loaded. Every backend's
/// server speaks the same protocol: POST a 16 kHz mono WAV with X-Saysy-Token and X-Language
/// headers, get back {"text": ...}. So the app, the sessions and Settings never change per platform.
///
/// The Mac app ships one backend, MLX, on Apple Silicon. A Windows or Linux build would add one here
/// (whisper.cpp, or faster-whisper with CTranslate2) and return it from `Local.backend`.
protocol LocalBackend: AnyObject {
    var name: String { get }                  // shown in Settings and the download sheet
    func engineDownload(_ m: LocalModel) -> String   // rough size of what the engine still needs
    var installing: Bool { get }
    var progress: String { get }
    var onChange: (() -> Void)? { get set }
    func engineReady(_ m: LocalModel) -> Bool
    func ready(_ m: LocalModel) -> Bool
    func install(_ m: LocalModel)
    func remove(_ m: LocalModel)
    var diskUse: Int64 { get }
    func startServer()
    func stopServer()
    func endpoint(wait: TimeInterval) -> (Int, String)?
}

enum Local {
    static let backend: LocalBackend? = {
        #if os(macOS) && arch(arm64)
        return MLX.shared
        #else
        return nil   // no local backend on this platform yet
        #endif
    }()
}


/// Runs a local model on this Mac with MLX: Whisper Large v3 Turbo (4-bit, about 809M parameters) or
/// Parakeet TDT 0.6B. Nothing is downloaded until you choose one and confirm. Everything lives in
/// ~/Library/Application Support/Saysy/mlx: the models, a private Python environment (the engine),
/// and a tiny server that keeps the chosen model loaded.
/// The server listens on 127.0.0.1 only, on a random port, and answers only requests with a random token.
final class MLX: LocalBackend {
    static let shared = MLX()
    let name = "MLX"
    /// The first model brings the whole engine (about 0.2 GB). A second model only adds its own package.
    func engineDownload(_ m: LocalModel) -> String {
        if engineReady(m) { return "already on this Mac" }
        let venv = FileManager.default.fileExists(atPath: python.path)
        return venv ? "a small add-on, under 0.1 GB" : "about 0.2 GB"
    }
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Saysy/mlx")
    func modelDir(_ m: LocalModel) -> URL { dir.appendingPathComponent("models/" + m.rawValue) }
    var python: URL { dir.appendingPathComponent("venv/bin/python") }

    // install state (main thread)
    private(set) var installing = false
    var progress = ""
    var onChange: (() -> Void)?

    // server state (q)
    private let q = DispatchQueue(label: "saysy.mlx")
    private var server: Process?
    private var serverModel: LocalModel?
    private(set) var port = 0
    private(set) var token = ""

    func engineReady(_ m: LocalModel) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ready-" + m.module).path) }
    func modelReady(_ m: LocalModel) -> Bool {
        m.files.allSatisfy { name, want in
            let size = (try? FileManager.default.attributesOfItem(atPath: modelDir(m).appendingPathComponent(name).path)[.size] as? Int64) ?? -1
            return want == nil ? size > 0 : size == want
        }
    }
    func ready(_ m: LocalModel) -> Bool { engineReady(m) && modelReady(m) }
    var ready: Bool { ready(Settings.localModel) }
    var anyInstalled: Bool { LocalModel.allCases.contains { modelReady($0) } }

    var diskUse: Int64 { Self.size(dir) }
    static func size(_ u: URL) -> Int64 {
        var total: Int64 = 0
        let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isSymbolicLinkKey])
        while let f = e?.nextObject() as? URL {
            let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isSymbolicLinkKey])
            if v?.isSymbolicLink == true { continue }
            total += Int64(v?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
    static func mb(_ b: Int64) -> String { "\(max(0, b) / 1_000_000) MB" }

    // MARK: install / remove

    /// Step 1: the model, straight from Hugging Face. Step 2: the engine, a private Python with the model's
    /// package, set up with uv (found on this Mac, or the official standalone build from GitHub), or python3's venv.
    func install(_ m: LocalModel) {
        guard !installing else { return }
        installing = true; progress = "Step 1 of 2: downloading the model…"; onChange?()
        try? FileManager.default.createDirectory(at: modelDir(m), withIntermediateDirectories: true)
        let script = """
        set -e
        D="$1"; REPO="$2"; M="$3"; MOD="$4"; PKGS="$5"; NODEPS="$6"; shift 6
        BASE="${SAYSY_HF_BASE:-https://huggingface.co}"
        export PATH="$D/bin:$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/Library/Frameworks/Python.framework/Versions/Current/bin:/usr/bin:/bin"
        echo "STEP MODEL"
        for f in "$@"; do
          if [ ! -s "$D/models/$M/$f" ]; then
            curl -fsSL --retry 3 --connect-timeout 15 -C - "$BASE/$REPO/resolve/main/$f" -o "$D/models/$M/$f.part"
            mv "$D/models/$M/$f.part" "$D/models/$M/$f"
          fi
        done
        echo "STEP ENGINE"
        if [ ! -f "$D/ready-$MOD" ]; then
          UV="$(command -v uv || true)"
          if [ -z "$UV" ]; then
            mkdir -p "$D/bin"
            if curl -fsSL "https://github.com/astral-sh/uv/releases/latest/download/uv-aarch64-apple-darwin.tar.gz" -o "$D/uv.tgz"; then
              tar -xzf "$D/uv.tgz" -C "$D/bin" --strip-components 1 && rm -f "$D/uv.tgz" && UV="$D/bin/uv"
            fi
          fi
          if [ -n "$UV" ]; then
            [ -x "$D/venv/bin/python" ] || "$UV" venv -q --python 3.12 "$D/venv" || "$UV" venv -q "$D/venv"
            VIRTUAL_ENV="$D/venv" "$UV" pip install -q $PKGS
            [ -z "$NODEPS" ] || VIRTUAL_ENV="$D/venv" "$UV" pip install -q --no-deps $NODEPS
          else
            [ -x "$D/venv/bin/python" ] || /usr/bin/python3 -m venv "$D/venv"
            "$D/venv/bin/pip" install -q $PKGS
            [ -z "$NODEPS" ] || "$D/venv/bin/pip" install -q --no-deps $NODEPS
          fi
          "$D/venv/bin/python" -c "import $MOD" && touch "$D/ready-$MOD"
        fi
        echo "STEP DONE"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script, "saysy-mlx", dir.path, m.repo, m.rawValue, m.module, m.packages, m.noDeps] + m.files.map { $0.0 }
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        var tail = ""
        var step = "MODEL"
        out.fileHandleForReading.readabilityHandler = { h in
            let s = String(data: h.availableData, encoding: .utf8) ?? ""
            tail = String((tail + s).suffix(600))
            for line in s.split(separator: "\n") where line.hasPrefix("STEP ") {
                let st = String(line.dropFirst(5))
                DispatchQueue.main.async { step = st }
            }
        }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if step == "MODEL" {
                let got = Self.size(self.modelDir(m))
                self.progress = "Step 1 of 2: downloading the model, \(Self.mb(min(got, m.modelBytes))) of \(Self.mb(m.modelBytes))"
            } else if step == "ENGINE" {
                self.progress = "Step 2 of 2: installing the engine, \(Self.mb(Self.size(self.dir.appendingPathComponent("venv"))))"
            }
            self.onChange?()
        }
        RunLoop.main.add(t, forMode: .common)
        let began = Date()
        p.terminationHandler = { [weak self] p in
            out.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                t.invalidate()
                guard let self else { return }
                self.installing = false
                if p.terminationStatus == 0 && self.ready(m) {
                    self.progress = ""
                    log(String(format: "mlx: installed in %.0f s, %@ on disk", Date().timeIntervalSince(began), Self.mb(self.diskUse)))
                    if Settings.engine == .mlx && Settings.localModel == m { self.startServer() }
                } else {
                    self.progress = step == "ENGINE"
                        ? "Couldn't install the engine. Check your internet connection and press Download to try again."
                        : "Couldn't download the model. Check your internet connection and press Download to try again."
                    log("mlx: install failed step=\(step) status=\(p.terminationStatus) tail=\(tail.replacingOccurrences(of: "\n", with: " | "))")
                }
                self.onChange?()
            }
        }
        do { try p.run() } catch { installing = false; t.invalidate(); progress = "Couldn't start the download."; onChange?() }
    }

    /// Deletes this model. When no model is left, the engine and the server script go too.
    func remove(_ m: LocalModel) {
        stopServer()
        try? FileManager.default.removeItem(at: modelDir(m))
        if !anyInstalled { try? FileManager.default.removeItem(at: dir) }
        log("mlx: removed \(m.rawValue)")
        onChange?()
    }

    // MARK: server

    static let serverScript = #"""
    import json, os, sys, threading, time, wave, io
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import numpy as np

    MODEL, TOKEN, PARENT, KIND = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
    lock = threading.Lock()

    if KIND == "parakeet":
        import mlx.core as mx
        from parakeet_mlx import from_pretrained
        from parakeet_mlx.audio import get_logmel
        model = from_pretrained(MODEL)
        def transcribe(audio, lang):
            mel = get_logmel(mx.array(audio).astype(mx.bfloat16), model.preprocessor_config)
            return model.generate(mel)[0].text
    else:
        import mlx_whisper
        def transcribe(audio, lang):
            r = mlx_whisper.transcribe(audio, path_or_hf_repo=MODEL, language=lang, verbose=None,
                                       condition_on_previous_text=False)
            return r.get("text") or ""

    def run(audio, lang):
        with lock:
            return transcribe(audio, lang).strip()

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_POST(self):
            if self.headers.get("X-Saysy-Token") != TOKEN:
                self.send_response(403); self.end_headers(); return
            n = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(n)
            lang = self.headers.get("X-Language") or None
            with wave.open(io.BytesIO(body)) as w:
                pcm = w.readframes(w.getnframes())
            audio = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0
            t = time.time()
            text = run(audio, lang)
            out = json.dumps({"text": text, "seconds": round(time.time() - t, 3)}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers(); self.wfile.write(out)

    def watch_parent():
        while True:
            time.sleep(2)
            if os.getppid() != PARENT: os._exit(0)

    run(np.zeros(16000, dtype=np.float32), "en")   # load the model now, not on the first sentence
    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=watch_parent, daemon=True).start()
    print("PORT", srv.server_address[1], flush=True)
    srv.serve_forever()
    """#

    /// Starts the server if it isn't running. Safe to call often.
    func startServer() {
        q.async { [self] in
            let m = Settings.localModel
            if let s = server, s.isRunning, serverModel == m { return }
            stopServerLocked()
            guard ready(m) else { return }
            let script = dir.appendingPathComponent("server.py")
            try? Self.serverScript.write(to: script, atomically: true, encoding: .utf8)
            var bytes = [UInt8](repeating: 0, count: 24)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            token = bytes.map { String(format: "%02x", $0) }.joined()
            let p = Process()
            p.executableURL = python
            p.arguments = [script.path, modelDir(m).path, token, String(getpid()), m.rawValue]
            var env = ProcessInfo.processInfo.environment
            env["HF_HUB_OFFLINE"] = "1"; env["HF_HUB_DISABLE_TELEMETRY"] = "1"
            p.environment = env
            let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
            let started = Date()
            out.fileHandleForReading.readabilityHandler = { [weak self] h in
                let s = String(data: h.availableData, encoding: .utf8) ?? ""
                if let line = s.split(separator: "\n").first(where: { $0.hasPrefix("PORT ") }), let n = Int(line.dropFirst(5)) {
                    self?.q.async { self?.port = n }
                    log(String(format: "mlx: server ready in %.1f s pid=%d", Date().timeIntervalSince(started), p.processIdentifier))
                    h.readabilityHandler = nil
                }
            }
            do { try p.run(); server = p; serverModel = m; log("mlx: starting server \(m.rawValue)") }
            catch { log("mlx: server failed to start \(error.localizedDescription)") }
        }
    }

    func stopServer() { q.sync { stopServerLocked() } }
    private func stopServerLocked() {
        if let s = server, s.isRunning { s.terminate(); log("mlx: server stopped") }
        server = nil; serverModel = nil; port = 0
    }

    /// Port and token once the server has loaded the model; waits up to `wait` seconds.
    func endpoint(wait: TimeInterval) -> (Int, String)? {
        let until = Date().addingTimeInterval(wait)
        while Date() < until {
            let e: (Int, String)? = q.sync { port > 0 ? (port, token) : nil }
            if let e { return e }
            if q.sync(execute: { server == nil }) { return nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }
}

/// One local transcription per utterance, like the Codex engine.
final class MLXSession: SpeechSession {
    private var audio = Data()
    private let q = DispatchQueue(label: "saysy.mlx.session")
    private let lang: Lang
    private let onText: TextHandler
    private let onError: ErrorHandler

    init(lang: Lang, onText: @escaping TextHandler, onError: @escaping ErrorHandler) {
        self.lang = lang; self.onText = onText; self.onError = onError
        Local.backend?.startServer()
    }

    func feed(_ pcm: Data, _ buf: AVAudioPCMBuffer) { q.async { self.audio.append(pcm) } }
    func cancel() { q.async { self.audio = Data() } }

    func finish() {
        let ticket = InOrder.ticket()
        q.async { [self] in
            guard audio.count > 16000 * 2 / 3 else { InOrder.done(ticket); return }
            onText("…", false)
            guard let (port, token) = Local.backend?.endpoint(wait: 30) else {
                InOrder.done(ticket) { self.onError("The local model isn't ready. Check Settings.") }; return
            }
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/transcribe")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 60
            req.setValue(token, forHTTPHeaderField: "X-Saysy-Token")
            req.setValue(lang.rawValue, forHTTPHeaderField: "X-Language")
            req.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
            req.httpBody = CodexSession.wav(audio)
            let sent = Date()
            URLSession.shared.dataTask(with: req) { data, resp, err in
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let text = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["text"] as? String
                log(String(format: "mlx: status=%d %.2f s text=%d chars", status, Date().timeIntervalSince(sent), text?.count ?? -1))
                InOrder.done(ticket) {
                    if let text { self.onText(text, true) }
                    else { self.onError("Local transcription failed (\(status == 0 ? (err?.localizedDescription ?? "no answer") : String(status)))") }
                }
            }.resume()
        }
    }
}

// MARK: - Screen recording (ScreenCaptureKit, video only)

/// Records the display under the mouse to ~/Movies/Saysy as a .mov (H.264, 30 fps, with the cursor).
/// Saysy's own windows (the waves and the toasts) are left out of the video.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var started = false
    private let q = DispatchQueue(label: "saysy.record")
    private(set) var url: URL?
    private(set) var startedAt: Date?
    var isRecording: Bool { stream != nil }
    var onStop: ((URL?, String?) -> Void)?   // file, or an error message

    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Saysy")
    }

    func start(completion: @escaping (String?) -> Void) {
        guard stream == nil else { completion(nil); return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let scale = screen?.backingScaleFactor ?? 2
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, err in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let content, let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                    completion("Screen recording isn't allowed. Turn on Screen Recording for Saysy."); return
                }
                let me = content.applications.filter { $0.processID == getpid() }
                let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
                let cfg = SCStreamConfiguration()
                // even sizes for the encoder
                cfg.width = (Int(CGFloat(display.width) * scale) / 2) * 2
                cfg.height = (Int(CGFloat(display.height) * scale) / 2) * 2
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                cfg.showsCursor = true
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.queueDepth = 6
                do {
                    try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
                    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
                    let url = Self.folder.appendingPathComponent("Saysy Recording \(f.string(from: Date())).mov")
                    let w = try AVAssetWriter(outputURL: url, fileType: .mov)
                    let inp = AVAssetWriterInput(mediaType: .video, outputSettings: [
                        AVVideoCodecKey: AVVideoCodecType.h264,
                        AVVideoWidthKey: cfg.width,
                        AVVideoHeightKey: cfg.height,
                        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: cfg.width * cfg.height * 4,
                                                          AVVideoExpectedSourceFrameRateKey: 30],
                    ])
                    inp.expectsMediaDataInRealTime = true
                    w.add(inp)
                    let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q)
                    self.writer = w; self.input = inp; self.url = url; self.started = false
                    self.stream = s
                    s.startCapture { err in
                        DispatchQueue.main.async {
                            if let err {
                                self.stream = nil; self.writer = nil; self.input = nil
                                log("record: start failed \(err.localizedDescription)")
                                completion("Couldn't start recording. Check Screen Recording for Saysy.")
                            } else {
                                self.startedAt = Date()
                                log("record: started \(cfg.width)x\(cfg.height)")
                                completion(nil)
                            }
                        }
                    }
                } catch {
                    completion("Couldn't start recording: \(error.localizedDescription)")
                }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let writer, let input else { return }
        // only frames with new content
        if let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
           let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
        if !started {
            guard writer.startWriting() else { log("record: writer error \(writer.error?.localizedDescription ?? "-")"); return }
            writer.startSession(atSourceTime: sb.presentationTimeStamp)
            started = true
        }
        if input.isReadyForMoreMediaData { input.append(sb) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("record: stream stopped \(error.localizedDescription)")
        DispatchQueue.main.async { self.stop() }
    }

    func stop() {
        guard let s = stream else { return }
        stream = nil
        let started = startedAt; startedAt = nil
        s.stopCapture { [weak self] _ in
            guard let self else { return }
            self.q.async {
                guard let w = self.writer, let inp = self.input else { return }
                self.writer = nil; self.input = nil
                let url = self.url
                guard self.started else {
                    w.cancelWriting()
                    DispatchQueue.main.async { self.onStop?(nil, "Nothing was recorded.") }
                    return
                }
                inp.markAsFinished()
                w.finishWriting {
                    let ok = w.status == .completed
                    log(String(format: "record: saved ok=%@ %.1f s", ok ? "yes" : "no", Date().timeIntervalSince(started ?? Date())))
                    DispatchQueue.main.async { self.onStop?(ok ? url : nil, ok ? nil : "The recording couldn't be saved.") }
                }
            }
        }
    }
}

// MARK: - HUD

final class HUD {
    private let panel: NSPanel
    private let label: NSTextField
    private var hideWork: DispatchWorkItem?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 36),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingHead
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 36))
        label.frame = NSRect(x: 18, y: 9, width: 264, height: 18)
        label.autoresizingMask = [.width]
        holder.addSubview(label)
        panel.contentView = Glass.make(holder.frame, radius: 18, content: holder)
    }

    /// A message that stays (like "Recording 0:12"). Other toasts show over it and then it returns.
    private var showingTemp = false
    var sticky: String? {
        didSet {
            if let sticky { if !showingTemp { show(sticky, for: nil, temp: false) } }
            else if !showingTemp { panel.orderOut(nil) }
        }
    }

    func show(_ text: String, for seconds: Double? = 2.5, temp: Bool = true) {
        hideWork?.cancel()
        showingTemp = temp && seconds != nil
        label.stringValue = text
        let w = min(560, max(140, ceil(label.intrinsicContentSize.width) + 40))
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let f = screen?.visibleFrame {
            panel.setFrame(NSRect(x: (f.midX - w / 2).rounded(), y: f.minY + 68, width: w, height: 36), display: true)
        }
        panel.orderFrontRegardless()
        if let seconds {
            let wk = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.showingTemp = false
                if let st = self.sticky { self.show(st, for: nil, temp: false) } else { self.panel.orderOut(nil) }
            }
            hideWork = wk
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: wk)
        }
    }

    func hide() { hideWork?.cancel(); showingTemp = false; panel.orderOut(nil) }
}

// MARK: - Paste helpers

enum Paster {
    /// Types text as keystrokes, so the clipboard is never touched. Unicode strings are sent in chunks
    /// of whole characters (at most 20 UTF-16 units each, so Devanagari clusters and emoji stay intact).
    /// Runs on its own queue, in order, so long text never blocks the app.
    static let typeQ = DispatchQueue(label: "saysy.type")
    /// Tests only: receives each keystroke instead of the system.
    static var testSink: ((CGEvent) -> Void)?
    static var tap: CGEventTapLocation = .cghidEventTap
    /// True when the last insert failed because the app doesn't allow Saysy (as opposed to no text field).
    static var lastRefused = false

    /// Inserts text at the cursor of the focused field in app `pid`, through Accessibility.
    /// Returns false when that app doesn't allow it (not one of the apps Saysy may control) or has no text field focused.
    private static var woken: Set<pid_t> = []
    static func wakeAccessibility(_ app: AXUIElement) {
        var pid: pid_t = 0
        AXUIElementGetPid(app, &pid)
        guard woken.insert(pid).inserted else { return }
        // Electron apps (Slack, Claude) listen for AXManualAccessibility; Chrome and Arc for AXEnhancedUserInterface.
        let e = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let e2 = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        log("insert: asked app \(pid) to turn on its accessibility (manual \(e.rawValue), enhanced \(e2.rawValue))")
    }

    /// Why the last insert didn't happen: the app doesn't allow Saysy, or nothing typeable has focus.
    static var lastNoTextBox = false

    /// The focused element of app `pid`, waking Chromium and Electron apps when needed and trying the
    /// focused window and the system-wide focus as well, since some apps only answer one of these.
    static func focusedElement(_ app: AXUIElement, pid: pid_t) -> (AXUIElement?, AXError) {
        func get(_ e: AXUIElement, _ attr: String) -> (CFTypeRef?, AXError) {
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(e, attr as CFString, &v)
            return (v, err)
        }
        func asEl(_ v: CFTypeRef?) -> AXUIElement? {
            guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
            return (v as! AXUIElement)
        }
        func lookup() -> (AXUIElement?, AXError) {
            let (f, e) = get(app, kAXFocusedUIElementAttribute)
            if let el = asEl(f) { return (el, .success) }
            if e == .apiDisabled { return (nil, e) }
            if let w = asEl(get(app, kAXFocusedWindowAttribute).0), let el = asEl(get(w, kAXFocusedUIElementAttribute).0) { return (el, .success) }
            let sys = AXUIElementCreateSystemWide()
            if let el = asEl(get(sys, kAXFocusedUIElementAttribute).0) {
                var p: pid_t = 0
                AXUIElementGetPid(el, &p)
                if p == pid { return (el, .success) }
            }
            return (nil, e)
        }
        var r = lookup()
        if r.0 == nil && r.1 != .apiDisabled {
            // Chrome, Slack, Claude, Discord and other Chromium/Electron apps only build their accessibility
            // tree once an assistive app asks for it. Ask, then look again for up to 1.5 s.
            wakeAccessibility(app)
            for _ in 0..<15 {
                usleep(100_000)
                r = lookup()
                if r.0 != nil || r.1 == .apiDisabled { break }
            }
        }
        return r
    }

    enum TextBox { case none, native, web }
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// Whether `el` takes text: a text role, an editable area, or something with a text cursor.
    /// In a web page, only a real text box or an editable area counts, never a link or button.
    static func textBox(_ el: AXUIElement, role r: String) -> TextBox {
        func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
        }
        func parent(_ e: AXUIElement) -> AXUIElement? {
            guard let p = attr(e, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { return nil }
            return (p as! AXUIElement)
        }
        let editable = attr(el, "AXEditableAncestor") != nil
        let rangeOK = attr(el, kAXSelectedTextRangeAttribute) != nil
        guard textRoles.contains(r) || editable || rangeOK else { return .none }
        var inWeb = false, cur: AXUIElement? = el
        for _ in 0..<40 {
            guard let c = cur else { break }
            if (attr(c, kAXRoleAttribute) as? String) == "AXWebArea" { inWeb = true; break }
            cur = parent(c)
        }
        guard inWeb else { return .native }
        // Rich editors often put the cursor in a plain group inside the text box, so look a few levels up.
        if textRoles.contains(r) || editable { return .web }
        cur = el
        for _ in 0..<6 {
            guard let c = cur else { break }
            if textRoles.contains(attr(c, kAXRoleAttribute) as? String ?? "") || attr(c, "AXEditableAncestor") != nil { return .web }
            cur = parent(c)
        }
        return .none
    }

    /// Whether a text box has focus in app `pid`. nil when the app doesn't let Saysy look.
    static func fieldFocused(pid: pid_t) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let (found, e) = focusedElement(app, pid: pid)
        guard let el = found else { return e == .apiDisabled ? nil : false }
        AXUIElementSetMessagingTimeout(el, 0.5)
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
        return textBox(el, role: role as? String ?? "?") != .none
    }

    static func insert(_ text: String, pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        lastNoTextBox = false
        lastKeysDropped = false
        let (found, e1) = focusedElement(app, pid: pid)
        lastRefused = (e1 == .apiDisabled)
        guard let el = found else {
            if !lastRefused { lastNoTextBox = true }
            log("insert: no focus (AX \(e1.rawValue))")
            return false
        }
        AXUIElementSetMessagingTimeout(el, 0.5)
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
        let r = role as? String ?? "?"
        func count() -> Int? {
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &v)
            return v as? Int
        }

        // Is this something that takes text? Never type into a slider, button or page background.
        let kind = textBox(el, role: r)
        func inWebPage() -> Bool { kind == .web }
        guard kind != .none else {
            lastNoTextBox = true
            log("insert: focus is on a \(r), not a text box")
            return false
        }
        // Web text boxes (Slack, Chrome, Claude, Discord): only keystrokes put text at the real cursor and
        // leave the cursor after it. Setting the value there jumps the cursor back to the start.
        if kind == .web {
            log("insert: \(r) in a web page, keystrokes to the app")
            return keystrokes(text, pid: pid, el: el)
        }

        // 1. Put the text at the cursor directly, then make sure the cursor sits after it.
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &settable)
        if settable.boolValue {
            let before = count()
            var startRange = CFRange(location: -1, length: 0)
            var rv0: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rv0) == .success, let v = rv0,
               CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cfRange, &startRange) }
            if AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
                if startRange.location >= 0 {
                    var caret = CFRange(location: startRange.location + (text as NSString).length, length: 0)
                    if let nr = AXValueCreate(.cfRange, &caret) { AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, nr) }
                }
                let after = count()
                if before == nil || after == nil || after != before { log("insert: \(r), direct"); return true }
            }
        }

        // 2. Plain text fields: splice the text into the value at the cursor.
        var valueSettable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &valueSettable)
        var hasRange: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &hasRange)
        var val: CFTypeRef?
        // Not in web-based apps: there the value is rich text, and replacing it could lose formatting.
        if valueSettable.boolValue, !woken.contains(pid), !inWebPage(), r == "AXTextField" || r == "AXTextArea" || r == "AXComboBox" || r == "AXSearchField",
           AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &val) == .success, let cur = val as? String,
           let rv = hasRange, CFGetTypeID(rv) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(rv as! AXValue, .cfRange, &range), range.location >= 0 {
                let ns = cur as NSString
                if range.location + range.length <= ns.length {
                    let updated = ns.replacingCharacters(in: NSRange(location: range.location, length: range.length), with: text)
                    if AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, updated as CFString) == .success {
                        var caret = CFRange(location: range.location + (text as NSString).length, length: 0)
                        if let nr = AXValueCreate(.cfRange, &caret) { AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, nr) }
                        log("insert: \(r), value splice"); return true
                    }
                }
            }
        }

        // 3. Anything else that takes text: keystrokes sent straight to that app. Never the clipboard.
        log("insert: \(r), keystrokes to the app")
        return keystrokes(text, pid: pid, el: el)
    }

    /// Types into app `pid` with keystrokes posted to that app alone. The clipboard is never used.
    /// Where the text box reports its length, Saysy checks the text arrived; if it did not, it returns
    /// false so the caller can try another way or ask for access.
    static func keystrokes(_ text: String, pid: pid_t, el: AXUIElement) -> Bool {
        func size() -> Int? {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &v) == .success, let n = v as? Int { return n }
            if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success, let t = v as? String { return (t as NSString).length }
            return nil
        }
        let before = size()
        typeQ.sync { postText(text, pid: pid) }
        guard let b = before else { return true }   // this box doesn't report its length: trust the keystrokes
        for _ in 0..<10 {
            usleep(50_000)
            if let a = size(), a != b { return true }
        }
        log("insert: keystrokes to \(pid) did not arrive")
        lastKeysDropped = true
        return false
    }
    /// True when keystrokes posted to the app were dropped (macOS did not let them through).
    static var lastKeysDropped = false

    /// Posts text as keystrokes on the calling thread. A newline is a real Return key.
    static func postText(_ text: String, pid: pid_t?) {
        if text == "\n" {
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: down) else { continue }
                e.flags = []
                if let pid { e.postToPid(pid) } else { e.post(tap: tap) }
            }
            return
        }
        var chunks: [String] = []
        var cur = ""
        for ch in text {
            if cur.utf16.count + String(ch).utf16.count > 20 { chunks.append(cur); cur = "" }
            cur.append(ch)
        }
        if !cur.isEmpty { chunks.append(cur) }
        let src = CGEventSource(stateID: .hidSystemState)
        for c in chunks {
            let units = Array(c.utf16)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []   // ignore any modifier the user is holding
                units.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
                if let sink = testSink { sink(e) }
                else if let pid { e.postToPid(pid) } else { e.post(tap: tap) }
            }
            usleep(3000)   // some apps drop keystrokes that arrive all at once
        }
    }

    /// The app's Paste menu item, found by its ⌘V shortcut so it works in any language.
    static func findPaste(_ app: AXUIElement) -> (AXUIElement, Bool)? {
        func children(_ e: AXUIElement) -> [AXUIElement] {
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v)
            return (v as? [AXUIElement]) ?? []
        }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success, let b = bar else { return nil }
        for top in children(b as! AXUIElement) {
            for menu in children(top) {
                for item in children(menu) {
                    var ch: CFTypeRef?, mods: CFTypeRef?, en: CFTypeRef?
                    AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &ch)
                    AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &mods)
                    AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &en)
                    if (ch as? String)?.uppercased() == "V", ((mods as? Int) ?? 0) == 0 { return (item, (en as? Bool) ?? true) }
                }
            }
        }
        return nil
    }

    static func type(_ text: String, toPID pid: pid_t? = nil, done: (() -> Void)? = nil) {
        var chunks: [String] = []
        var cur = ""
        for ch in text {
            if cur.utf16.count + String(ch).utf16.count > 20 { chunks.append(cur); cur = "" }
            cur.append(ch)
        }
        if !cur.isEmpty { chunks.append(cur) }
        typeQ.async {
            let src = CGEventSource(stateID: .hidSystemState)
            for c in chunks {
                let units = Array(c.utf16)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                    e.flags = []   // ignore any modifier the user is holding
                    units.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
                    if let sink = testSink { DispatchQueue.main.sync { sink(e) } }
                    else if let pid { e.postToPid(pid) } else { e.post(tap: tap) }
                }
                usleep(3000)   // some apps drop keystrokes that arrive all at once
            }
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    static func cmd(_ k: CGKeyCode) {
        key(k, flags: .maskCommand)
    }

    static func key(_ key: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        down?.flags = flags; up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

// MARK: - Glass + waves (shared by the pill, the toasts, the icons and the preview renders)

/// A small, calm card with one button, shown once per app: "Keep Saysy working in Slack?"
final class KeepNotice: NSObject {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var action: (() -> Void)?

    func show(title t: String, body b: String, button: String, action: @escaping () -> Void) {
        self.action = action
        panel?.orderOut(nil)
        let w: CGFloat = 340, h: CGFloat = 104
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar; p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        let title = NSTextField(labelWithString: t)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: 16, y: h - 30, width: w - 32, height: 18)
        let body = NSTextField(wrappingLabelWithString: b)
        body.font = .systemFont(ofSize: 12); body.textColor = .secondaryLabelColor
        body.frame = NSRect(x: 16, y: 40, width: w - 32, height: 32)
        let allow = NSButton(title: button, target: self, action: #selector(allowTapped))
        allow.bezelStyle = .rounded; allow.controlSize = .small; allow.sizeToFit()
        allow.frame.origin = NSPoint(x: w - 16 - allow.frame.width, y: 10)
        let later = NSButton(title: "Not Now", target: self, action: #selector(closeTapped))
        later.bezelStyle = .rounded; later.controlSize = .small; later.sizeToFit()
        later.frame.origin = NSPoint(x: allow.frame.minX - 8 - later.frame.width, y: 10)
        [title, body, allow, later].forEach { holder.addSubview($0) }
        p.contentView = Glass.make(holder.frame, radius: 14, content: holder)
        if let sf = NSScreen.main?.visibleFrame { p.setFrameOrigin(NSPoint(x: sf.maxX - w - 16, y: sf.maxY - h - 12)) }
        p.orderFrontRegardless()
        panel = p
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.close() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }
    @objc private func allowTapped() { close(); action?() }
    @objc private func closeTapped() { close() }
    private func close() { panel?.orderOut(nil); panel = nil }
}

enum Glass {
    /// Liquid Glass on macOS 26+, a HUD material before that. `content` fills it.
    static func make(_ frame: NSRect, radius: CGFloat, content: NSView) -> NSView {
        content.frame = NSRect(origin: .zero, size: frame.size)
        content.autoresizingMask = [.width, .height]
        if #available(macOS 26, *) {
            let g = NSGlassEffectView(frame: frame)
            g.cornerRadius = radius
            g.contentView = content
            return g
        }
        let v = NSVisualEffectView(frame: frame)
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        v.layer?.cornerRadius = radius
        v.layer?.masksToBounds = true
        v.addSubview(content)
        return v
    }
}

enum Waves {
    /// One sine wave across r, tapered to zero at both ends (sin(πx) window).
    static func path(_ r: CGRect, cycles: CGFloat, phase: CGFloat, amp: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let n = max(24, Int(r.width / 1.2))
        for i in 0...n {
            let u = CGFloat(i) / CGFloat(n)
            let win = pow(sin(.pi * u), 1.5)
            let pt = CGPoint(x: r.minX + u * r.width, y: r.midY + amp * win * sin(2 * .pi * cycles * u + phase))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }

    /// A wave drawn as a filled ribbon: thickest in the middle, thinning to a point at both ends.
    static func ribbon(_ r: CGRect, cycles: CGFloat, phase: CGFloat, amp: CGFloat, width maxW: CGFloat) -> CGPath {
        let n = max(32, Int(r.width))
        var c: [CGPoint] = []
        for i in 0...n {
            let u = CGFloat(i) / CGFloat(n)
            c.append(CGPoint(x: r.minX + u * r.width, y: r.midY + amp * pow(sin(.pi * u), 1.5) * sin(2 * .pi * cycles * u + phase)))
        }
        var upper: [CGPoint] = [], lower: [CGPoint] = []
        for i in 0...n {
            let u = CGFloat(i) / CGFloat(n)
            let a = c[max(i - 1, 0)], b = c[min(i + 1, n)]
            let len = max(hypot(b.x - a.x, b.y - a.y), 0.0001)
            let nx = -(b.y - a.y) / len, ny = (b.x - a.x) / len   // unit normal
            let w = maxW / 2 * pow(sin(.pi * u), 0.8)
            upper.append(CGPoint(x: c[i].x + nx * w, y: c[i].y + ny * w))
            lower.append(CGPoint(x: c[i].x - nx * w, y: c[i].y - ny * w))
        }
        let p = CGMutablePath()
        p.addLines(between: upper + lower.reversed())
        p.closeSubpath()
        return p
    }

    /// Three layered waves (90 %, 50 %, 25 %), each with its own frequency and speed. level 0…1.
    /// lineWidth is the thickness at the middle of the front wave; every wave tapers to a point.
    static func draw(_ ctx: CGContext, in r: CGRect, phase: CGFloat, level: CGFloat, color: CGColor, alpha: CGFloat = 1, lineWidth: CGFloat = 2.2) {
        let layers: [(cycles: CGFloat, speed: CGFloat, a: CGFloat, m: CGFloat, off: CGFloat, w: CGFloat)] =
            [(3.0, 0.75, 0.25, 0.55, 2.6, 0.7), (2.2, 1.4, 0.5, 0.75, 1.3, 0.85), (1.5, 1.0, 0.9, 1.0, 0, 1.0)]
        let maxA = r.height / 2 - lineWidth / 2
        for L in layers {
            ctx.addPath(ribbon(r, cycles: L.cycles, phase: phase * L.speed + L.off, amp: maxA * level * L.m, width: lineWidth * L.w))
            ctx.setFillColor(color.copy(alpha: color.alpha * L.a * alpha) ?? color)
            ctx.fillPath()
        }
    }
}

extension Waves {
    /// The waves on their own, with no background. Dark mode: white with a soft dark halo.
    /// Light mode: near-black with a soft light halo. The halo keeps them readable on any window.
    /// `halo: false` skips the CPU-drawn halo (the live pill gets it from its layer's GPU shadow instead).
    static func drawFloating(_ ctx: CGContext, in r: CGRect, phase: CGFloat, level: CGFloat, alpha: CGFloat = 1, scale k: CGFloat = 1, dark: Bool, halo drawHalo: Bool = true) {
        let ink = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1) : CGColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1)
        let halo = dark ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.55) : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.8)
        guard drawHalo else {
            draw(ctx, in: r, phase: phase, level: level, color: ink, alpha: alpha * 1.1, lineWidth: 2.4 * k)
            return
        }
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 2.5 * k, color: halo)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)   // one halo for all three waves together
        draw(ctx, in: r, phase: phase, level: level, color: ink, alpha: alpha * 1.1, lineWidth: 2.4 * k)
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}

// MARK: - Listening indicator (glass pill with live waves)

enum WaveMode { case idle, capturing, transcribing }

final class WaveView: NSView {
    var mic: CGFloat = 0          // smoothed mic level 0…1 (also drives the menu-bar icon)
    var mode: WaveMode = .idle
    private var phase: CGFloat = 0
    private var t: CGFloat = 0
    private var shown: CGFloat = 0.08
    private var alphaNow: CGFloat = 0.7

    func step(reduceMotion: Bool) {
        t += 1.0 / 60
        let targetLevel: CGFloat, targetAlpha: CGFloat, speed: CGFloat
        switch mode {
        case .idle:
            targetLevel = 0.07 + 0.03 * sin(t * 1.6) + mic * 0.3
            targetAlpha = 0.7; speed = 0.05
        case .capturing:
            targetLevel = min(1, 0.28 + mic * 0.9)
            targetAlpha = 1; speed = 0.13
        case .transcribing:
            targetLevel = 0.24
            targetAlpha = 0.55 + 0.35 * (0.5 + 0.5 * sin(t * 5)); speed = 0.2
        }
        if reduceMotion {
            shown = mode == .idle ? 0.1 : 0.45
            alphaNow = mode == .idle ? 0.7 : 1
        } else {
            shown += (targetLevel - shown) * 0.18
            alphaNow += (targetAlpha - alphaNow) * 0.2
            phase += speed
        }
    }

    /// The three waves are shape layers: each frame only swaps their paths, and the GPU fills them
    /// and draws the halo. Same shapes and colours as Waves.drawFloating.
    private var shapes: [CAShapeLayer] = []
    private static let specs: [(cycles: CGFloat, speed: CGFloat, a: CGFloat, m: CGFloat, off: CGFloat, w: CGFloat)] =
        [(3.0, 0.75, 0.25, 0.55, 2.6, 0.7), (2.2, 1.4, 0.5, 0.75, 1.3, 0.85), (1.5, 1.0, 0.9, 1.0, 0, 1.0)]

    func render() {
        guard let root = layer else { return }
        if shapes.isEmpty {
            shapes = Self.specs.map { _ in let l = CAShapeLayer(); root.addSublayer(l); return l }
        }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1) : CGColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1)
        let r = bounds.insetBy(dx: 8, dy: 4)
        let lineWidth: CGFloat = 2.4, alpha = alphaNow * 1.1
        let maxA = r.height / 2 - lineWidth / 2
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.shadowColor = dark ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1) : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        root.shadowOpacity = dark ? 0.55 : 0.8
        for (l, L) in zip(shapes, Self.specs) {
            l.path = Waves.ribbon(r, cycles: L.cycles, phase: phase * L.speed + L.off, amp: maxA * shown * L.m, width: lineWidth * L.w)
            l.fillColor = ink.copy(alpha: min(1, L.a * alpha))
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); render() }
}

final class WavePill {
    static let size = NSSize(width: 120, height: 32)
    private let panel: NSPanel
    private let view = WaveView(frame: NSRect(origin: .zero, size: WavePill.size))
    var micLevel: CGFloat { view.mic }
    private var timer: Timer?
    private var target: CGFloat = 0
    private var tick = 0
    private var modeReset: DispatchWorkItem?

    init() {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = view   // no capsule: only the waves float on screen
        view.wantsLayer = true
        view.layer?.shadowOffset = .zero
        view.layer?.shadowRadius = 2.5
    }

    /// Mic level in dBFS, from any thread.
    /// SAYSY_FAKE_LEVEL=1 replaces the mic level with a speech-like pattern (CPU measurements only).
    private static let fakeLevel = ProcessInfo.processInfo.environment["SAYSY_FAKE_LEVEL"] != nil
    func feed(db: Float) {
        var db = db
        if Self.fakeLevel { let t = Date().timeIntervalSinceReferenceDate; db = Float(-38 + 14 * sin(t * 7) + 6 * sin(t * 2.3)) }
        let v = CGFloat(max(0, min(1, (db + 55) / 38)))
        DispatchQueue.main.async {
            self.target = max(self.target, v)
            if v > 0.04 { self.wake() }   // voice: start moving again at once
        }
    }

    /// Transcribing falls back to idle by itself if no result arrives.
    func setMode(_ m: WaveMode) {
        view.mode = m
        wake()
        modeReset?.cancel()
        if m == .transcribing {
            let w = DispatchWorkItem { [weak self] in if self?.view.mode == .transcribing { self?.view.mode = .idle } }
            modeReset = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
        }
    }

    func show() {
        visible = true
        place()
        panel.orderFrontRegardless()
        wake()
    }

    func hide() {
        visible = false
        timer?.invalidate(); timer = nil
        panel.orderOut(nil)
    }

    /// The waves animate at 30 fps only while there is something to show. After about a second
    /// of silence they hold still and no timer runs, so a quiet mic costs almost no CPU.
    private var visible = false
    private var quietFrames = 0
    private func wake() {
        quietFrames = 0
        guard visible, timer == nil else { return }
        place()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.frame() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func frame() {
        let calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for _ in 0..<2 {   // motion is tuned in 1/60 s steps; two per 30 fps frame keeps the same speed
            let k: CGFloat = target > view.mic ? 0.45 : 0.08   // fast attack, slow release
            view.mic += (target - view.mic) * k
            target *= 0.9
            view.step(reduceMotion: calm)
        }
        view.render()
        tick += 1
        if tick % 15 == 0 { place() }
        let quiet = view.mode == .idle && target < 0.02 && view.mic < 0.02
        quietFrames = quiet ? quietFrames + 1 : 0
        if quietFrames > 30 { timer?.invalidate(); timer = nil }   // hold still until voice returns
    }

    private func place() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let f = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: (f.midX - Self.size.width / 2).rounded(), y: f.minY + 26))
        }
    }
}

// MARK: - Trackpad double tap (private MultitouchSupport; needs no permission)

final class Trackpad {
    /// Set from Settings ▸ Quick toggle.
    private(set) var fingers = 3
    private(set) var double = true
    static let maxTapDuration = 0.25   // s, from first finger down to all lifted
    static let maxGap = 0.45           // s, between the two taps
    static let cooldown = 0.4          // s, after a toggle
    static let maxMove: Float = 0.03   // normalized trackpad units, so swipes never count

    static let shared = Trackpad()
    var onTap: (() -> Void)?

    private typealias Callback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias Register = @convention(c) (UnsafeMutableRawPointer?, Callback) -> Void
    private typealias Start = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
    private typealias Stop = @convention(c) (UnsafeMutableRawPointer?) -> Void

    private var handle: UnsafeMutableRawPointer?
    private var devices: [UnsafeMutableRawPointer] = []
    private(set) var running = false

    // touch state (MultitouchSupport's thread)
    private var down = false
    private var downAt = 0.0
    private var maxCount = 0
    private var startX: Float = 0, startY: Float = 0, moved = false
    private var lastToggle = -10.0
    private var lastTap = -10.0
    private var enabled = false

    func start() {
        enabled = true
        guard !running else { return }
        if handle == nil {
            handle = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
        }
        guard let h = handle,
              let c = dlsym(h, "MTDeviceCreateList"), let r = dlsym(h, "MTRegisterContactFrameCallback"),
              let st = dlsym(h, "MTDeviceStart") else { log("trackpad: MultitouchSupport not available"); return }
        let createList = unsafeBitCast(c, to: CreateList.self)
        let register = unsafeBitCast(r, to: Register.self)
        let startDevice = unsafeBitCast(st, to: Start.self)
        guard let list = createList()?.takeRetainedValue() as? [AnyObject] else { log("trackpad: no devices"); return }
        devices = list.map { Unmanaged.passRetained($0).toOpaque() }
        for d in devices {
            register(d) { _, touches, n, ts, _ in Trackpad.shared.frame(touches, Int(n), ts); return 0 }
            startDevice(d, 0)
        }
        running = !devices.isEmpty
        log("trackpad: \(devices.count) device(s) \(running ? "ready" : "unavailable")")
    }

    /// Stopping devices can be unreliable, so this just ignores taps until started again.
    func stop() { enabled = false }

    func apply(_ q: QuickToggle) {
        lastTap = -10
        if q == .keyboard { stop(); log("quick toggle: keyboard only"); return }
        fingers = q.fingers; double = q.double
        start()
        log("quick toggle: \(q.rawValue)")
    }

    private func frame(_ touches: UnsafeMutableRawPointer?, _ n: Int, _ ts: Double) {
        guard enabled else { return }
        // centroid of the touches (normalized position sits at byte 32 of each 96-byte touch record)
        var cx: Float = 0, cy: Float = 0
        if let t = touches, n > 0 {
            for i in 0..<n {
                cx += t.load(fromByteOffset: i * 96 + 32, as: Float.self)
                cy += t.load(fromByteOffset: i * 96 + 36, as: Float.self)
            }
            cx /= Float(n); cy /= Float(n)
        }
        if n > 0 {
            if !down { down = true; downAt = ts; maxCount = 0; moved = false; startX = cx; startY = cy }
            if n > maxCount { maxCount = n; startX = cx; startY = cy }
            // if the private layout ever differs, positions fall outside 0...1 and the movement check is skipped
            else if n == maxCount, (0...1).contains(cx), (0...1).contains(cy),
                    abs(cx - startX) > Self.maxMove || abs(cy - startY) > Self.maxMove { moved = true }
            return
        }
        guard down else { return }
        down = false
        // exactly N fingers (never more), quick, and no movement
        let isTap = maxCount == fingers && !moved && ts - downAt <= Self.maxTapDuration
        guard isTap else { lastTap = -10; return }
        guard ts - lastToggle >= Self.cooldown else { return }
        if !double {
            lastToggle = ts
            log("trackpad: tap")
            DispatchQueue.main.async { self.onTap?() }
        } else if ts - lastTap <= Self.maxGap {
            lastTap = -10
            lastToggle = ts
            log("trackpad: double tap")
            DispatchQueue.main.async { self.onTap?() }
        } else {
            lastTap = ts
        }
    }
}

// MARK: - Icons (drawn in code: menu bar glyph + app icon)

enum Icons {
    enum State { case paused, listening, capturing, recording }

    /// One speech-bubble outline (tail bottom-left) inside r, y-up coordinates.
    static func bubble(_ r: CGRect) -> CGPath {
        let tailH = r.height * 0.15
        let x0 = r.minX, x1 = r.maxX, y0 = r.minY + tailH, y1 = r.maxY
        let rr = min(r.width, y1 - y0) * 0.34
        // The tail starts just after the bottom-left corner's curve, so the outline has no notch.
        let tx1 = x0 + rr + r.width * 0.01, tx2 = tx1 + r.width * 0.15, tip = CGPoint(x: tx1 - r.width * 0.03, y: r.minY)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: tx2, y: y0))
        p.addArc(tangent1End: CGPoint(x: x1, y: y0), tangent2End: CGPoint(x: x1, y: y1), radius: rr)
        p.addArc(tangent1End: CGPoint(x: x1, y: y1), tangent2End: CGPoint(x: x0, y: y1), radius: rr)
        p.addArc(tangent1End: CGPoint(x: x0, y: y1), tangent2End: CGPoint(x: x0, y: y0), radius: rr)
        p.addArc(tangent1End: CGPoint(x: x0, y: y0), tangent2End: CGPoint(x: tx1, y: y0), radius: rr)
        p.addLine(to: CGPoint(x: tx1, y: y0))
        p.addLine(to: tip)
        p.closeSubpath()
        return p
    }

    /// The Saysy mark: two tapered waves, a lighter one behind a solid one. `amp` is the front wave's height.
    static func twoWaves(_ ctx: CGContext, in r: CGRect, phase: CGFloat, amp: CGFloat, width: CGFloat, color: CGColor) {
        ctx.addPath(Waves.ribbon(r, cycles: 2.2, phase: phase * 1.4 + 1.3, amp: amp * 0.7, width: width * 0.9))
        ctx.setFillColor(color.copy(alpha: color.alpha * 0.8) ?? color); ctx.fillPath()
        ctx.addPath(Waves.ribbon(r, cycles: 1.5, phase: phase, amp: amp, width: width))
        ctx.setFillColor(color); ctx.fillPath()
    }

    /// Menu-bar glyph in an 18×18 box (template image). One still shape for every state:
    /// full colour while the mic is on, light grey while paused. `phase` and `level` only shape previews.
    static func drawGlyph(_ ctx: CGContext, _ state: State, phase: CGFloat = 0.9, level: CGFloat = 0.6) {
        let r = CGRect(x: -0.5, y: 4.5, width: 19, height: 9)  // the tapered points land at the edges
        let alpha: CGFloat = state == .paused ? 0.58 : 1
        twoWaves(ctx, in: r, phase: 0.9, amp: 3.0, width: 2.5, color: NSColor.black.withAlphaComponent(alpha).cgColor)
        if state == .recording {   // a small filled dot to the right of the waves
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillEllipse(in: CGRect(x: 20.2, y: 6.8, width: 4.4, height: 4.4))
        }
    }

    private static var cache: [State: NSImage] = [:]
    static func menuBar(_ state: State) -> NSImage {
        if let img = cache[state] { return img }
        let img = NSImage(size: NSSize(width: state == .recording ? 25 : 18, height: 18), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            drawGlyph(ctx, state)
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Saysy"
        cache[state] = img
        return img
    }

    /// App icon: full-bleed graphite with a glass sheen and the two tapered white waves.
    /// No transparent margin, so the system mask decides the shape.
    static func drawAppIcon(_ ctx: CGContext, size s: CGFloat) {
        let sq = CGRect(x: 0, y: 0, width: s, height: s)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
        let g = CGGradient(colorsSpace: cs, colors: [c(0x2b / 255, 0x2b / 255, 0x2e / 255), c(0x0f / 255, 0x0f / 255, 0x10 / 255)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: sq.midX, y: sq.maxY), end: CGPoint(x: sq.midX, y: sq.minY), options: [])
        let sheen = CGGradient(colorsSpace: cs, colors: [c(1, 1, 1, 0.12), c(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(sheen, start: CGPoint(x: sq.midX, y: sq.maxY), end: CGPoint(x: sq.midX, y: sq.midY + sq.height * 0.05), options: [])
        twoWaves(ctx, in: CGRect(x: s * 0.06, y: s * 0.32, width: s * 0.88, height: s * 0.36),
                 phase: 0.9, amp: s * 0.13, width: s * 0.05, color: c(1, 1, 1, 1))
    }

    /// Offscreen render of the listening pill (for previews), capturing state.
    static func drawPillPreview(_ ctx: CGContext, width W: CGFloat, height H: CGFloat, dark: Bool) {
        let k = W / 160
        let r = CGRect(x: (W - 120 * k) / 2, y: (H - 32 * k) / 2, width: 120 * k, height: 32 * k)
        let cap = CGPath(roundedRect: r, cornerWidth: r.height / 2, cornerHeight: r.height / 2, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2 * k), blur: 10 * k, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: dark ? 0.45 : 0.18))
        ctx.addPath(cap)
        ctx.setFillColor(dark ? CGColor(srgbRed: 0.13, green: 0.13, blue: 0.14, alpha: 0.92) : CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 0.95))
        ctx.fillPath()
        ctx.restoreGState()
        let wave = dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92) : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.85)
        Waves.draw(ctx, in: r.insetBy(dx: 14 * k, dy: 4 * k), phase: 0.9, level: 0.85, color: wave, lineWidth: 2.2 * k)
    }

    static func png(_ size: Int, _ draw: (CGContext, CGFloat) -> Void) -> Data? {
        pngRect(size, size) { draw($0, CGFloat(size)) }
    }

    static func pngRect(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> Data? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(ctx)
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    }

    /// `Saysy --make-icons <dir.iconset>` and `Saysy --make-assets <dir>`, used by install.sh.
    static func runCLI() -> Bool {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--make-icons"), i + 1 < a.count {
            let dir = URL(fileURLWithPath: a[i + 1])
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for base in [16, 32, 128, 256, 512] {
                for scale in [1, 2] {
                    let name = "icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"
                    try? png(base * scale) { drawAppIcon($0, size: $1) }?.write(to: dir.appendingPathComponent(name))
                }
            }
            return true
        }
        if let i = a.firstIndex(of: "--make-assets"), i + 1 < a.count {
            let dir = URL(fileURLWithPath: a[i + 1])
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? png(1024) { drawAppIcon($0, size: $1) }?.write(to: dir.appendingPathComponent("app-icon-1024.png"))
            try? png(64) { c, s in c.scaleBy(x: s / 18, y: s / 18); drawGlyph(c, .listening) }?.write(to: dir.appendingPathComponent("menubar-64.png"))
            try? png(64) { c, s in c.scaleBy(x: s / 18, y: s / 18); drawGlyph(c, .paused) }?.write(to: dir.appendingPathComponent("menubar-paused-64.png"))
            try? png(1024) { drawAppIcon($0, size: $1) }?.write(to: dir.appendingPathComponent("app-icon-1024-v5.png"))
            // menu bar preview: paused (grey) and mic on (full), on a dark and a light menu bar, 4x
            try? pngRect(2 * 96, 2 * 96) { c in
                for (row, dark) in [true, false].enumerated() {
                    let y = CGFloat(1 - row) * 96
                    c.setFillColor(dark ? CGColor(srgbRed: 0.16, green: 0.16, blue: 0.17, alpha: 1) : CGColor(srgbRed: 0.93, green: 0.93, blue: 0.94, alpha: 1))
                    c.fill(CGRect(x: 0, y: y, width: 192, height: 96))
                    for (col, st) in [State.paused, .listening].enumerated() {
                        c.saveGState(); c.translateBy(x: CGFloat(col) * 96 + 12, y: y + 12); c.scaleBy(x: 4, y: 4)
                        c.beginTransparencyLayer(auxiliaryInfo: nil)
                        drawGlyph(c, st)
                        c.setBlendMode(.sourceIn)
                        c.setFillColor(dark ? .white : .black); c.fill(CGRect(x: 0, y: 0, width: 18, height: 18))
                        c.endTransparencyLayer(); c.restoreGState()
                    }
                }
            }?.write(to: dir.appendingPathComponent("menubar-v6-paused-and-on.png"))
            // floating waves: each mode over a dark and a light window
            for darkMode in [true, false] {
                for darkBG in [true, false] {
                    let name = "pill-v3-\(darkMode ? "darkmode" : "lightmode")-on-\(darkBG ? "dark" : "light").png"
                    try? pngRect(480, 160) { c in
                        c.setFillColor(darkBG ? CGColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1) : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                        c.fill(CGRect(x: 0, y: 0, width: 480, height: 160))
                        let k: CGFloat = 3
                        let r = CGRect(x: 240 - 60 * k, y: 80 - 16 * k, width: 120 * k, height: 32 * k)
                        Waves.drawFloating(c, in: r.insetBy(dx: 8 * k, dy: 4 * k), phase: 0.9, level: 0.85, scale: k, dark: darkMode)
                    }?.write(to: dir.appendingPathComponent(name))
                }
            }
            return true
        }
        return false
    }
}

// MARK: - Settings window (SwiftUI)

final class SettingsModel: ObservableObject {
    weak var app: AppDelegate?
    /// Previews only: no side effects.
    var preview = false
    /// Asks before any download. Returns true to download. Tests replace it.
    lazy var confirm: (LocalModel) -> Bool = { [weak self] m in self?.app?.confirmLocalDownload(m) ?? false }

    @Published var engine = Settings.engine {
        didSet {
            guard !preview, engine != oldValue else { return }
            // A local model is never downloaded unless you choose it and confirm.
            if engine == .mlx, let b = Local.backend, !b.ready(localModel), !b.installing {
                let prev = oldValue
                DispatchQueue.main.async {
                    if self.confirm(self.localModel) {
                        Settings.engine = .mlx
                        b.install(self.localModel)
                        self.mlxRefresh()
                    } else {
                        self.engine = prev
                    }
                }
                return
            }
            Settings.engine = engine
            if engine == .apple { SFSpeechRecognizer.requestAuthorization { s in log("speech auth \(s.rawValue)") } }
            if engine == .mlx { Local.backend?.startServer() } else { Local.backend?.stopServer() }
        }
    }
    @Published var localModel = Settings.localModel {
        didSet {
            guard !preview, localModel != oldValue, let b = Local.backend else { return }
            if b.ready(localModel) || b.installing {
                Settings.localModel = localModel
                if engine == .mlx { b.startServer() }
                mlxRefresh(); return
            }
            let prev = oldValue
            DispatchQueue.main.async {
                if self.confirm(self.localModel) {
                    Settings.localModel = self.localModel
                    b.stopServer()
                    b.install(self.localModel)
                    self.mlxRefresh()
                } else {
                    self.localModel = prev
                }
            }
        }
    }
    func downloadLocal() {
        guard let b = Local.backend, !b.installing, confirm(localModel) else { return }
        b.install(localModel); mlxRefresh()
    }
    /// Removes the chosen model. If it was in use, Saysy goes back to Claude.
    func removeLocal() {
        guard let b = Local.backend else { return }
        b.remove(localModel)
        if engine == .mlx { engine = .claude }
        mlxRefresh()
    }
    @Published var mlxReady = false
    @Published var mlxBusy = false
    @Published var mlxProgress = ""
    @Published var mlxDisk = ""
    func mlxRefresh() {
        guard let x = Local.backend else { return }
        let ready = x.ready(localModel)
        if mlxBusy != x.installing { mlxBusy = x.installing }
        if mlxProgress != x.progress { mlxProgress = x.progress }
        if mlxReady != ready { mlxReady = ready }
        if ready && !x.installing {
            DispatchQueue.global(qos: .utility).async {
                let t = MLX.mb(x.diskUse)
                DispatchQueue.main.async { if self.mlxDisk != t { self.mlxDisk = t } }
            }
        }
    }
    @Published var lang = Settings.lang { didSet { Settings.lang = lang } }
    @Published var autoStart = Settings.autoStart { didSet { Settings.autoStart = autoStart } }
    @Published var copyMode = Settings.copyMode { didSet { Settings.copyMode = copyMode } }
    @Published var quickToggle = Settings.quickToggle {
        didSet { Settings.quickToggle = quickToggle; Trackpad.shared.apply(quickToggle) }
    }
    @Published var lookUpTap = false
    @Published var openAtLogin = false
    @Published var claudeOK = false
    @Published var codexOK = false
    @Published var micOK = false
    @Published var screenOK = false
    @Published var axOK = false
    /// Apps Saysy typed into since it opened (shown in Settings).
    @Published var typedApps: [String] = []
    @Published var tryText = ""
    @Published var everyApp = false
    @Published var testing = false
    @Published var testText = ""

    /// macOS's own Look Up can also be a three-finger tap (value 2). We only read it, never change it.
    static func lookUpUsesThreeFingerTap() -> Bool {
        ["com.apple.AppleMultitouchTrackpad", "com.apple.driver.AppleBluetoothMultitouch.trackpad"].contains {
            (CFPreferencesCopyAppValue("TrackpadThreeFingerTapGesture" as CFString, $0 as CFString) as? Int) == 2
        }
    }

    func refresh() {
        let look = Self.lookUpUsesThreeFingerTap()
        if lookUpTap != look { lookUpTap = look }
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let scr = CGPreflightScreenCaptureAccess()
        let ax = typingAllowed()
        var login = false
        if #available(macOS 13, *) { login = SMAppService.mainApp.status == .enabled }
        if micOK != mic { micOK = mic }
        if screenOK != scr { screenOK = scr }
        if axOK != ax { axOK = ax }
        let every = ax && CGPreflightPostEventAccess()   // full override: keystrokes allowed everywhere
        if everyApp != every { everyApp = every }
        if openAtLogin != login { openAtLogin = login }
        mlxRefresh()
        DispatchQueue.global(qos: .utility).async {
            let c = Creds.hasClaudeLogin(), x = Creds.codexAuth() != nil
            DispatchQueue.main.async {
                if self.claudeOK != c { self.claudeOK = c }
                if self.codexOK != x { self.codexOK = x }
                // Until the user picks one, the first subscription that gets connected is the default.
                if !self.preview, !UserDefaults.standard.bool(forKey: "engineChosen"), self.engine == .claude || self.engine == .codex {
                    if c && !x && self.engine != .claude { self.engine = .claude }
                    if x && !c && self.engine != .codex { self.engine = .codex }
                    if c || x { UserDefaults.standard.set(true, forKey: "engineChosen") }
                }
            }
        }
        app?.permissionsChanged()
    }
}

enum SettingsTab: String, CaseIterable {
    case setup, general, engine, shortcut, commands, about
    var title: String {
        switch self {
        case .setup: return "Get Started"
        case .general: return "General"
        case .engine: return "Engine"
        case .shortcut: return "Shortcut"
        case .commands: return "Voice Commands"
        case .about: return "About"
        }
    }
    var symbol: String {
        switch self {
        case .setup: return "checklist"
        case .general: return "gearshape"
        case .engine: return "waveform"
        case .shortcut: return "command"
        case .commands: return "text.bubble"
        case .about: return "info.circle"
        }
    }
}

/// One page of Settings. Each page is a grouped form that scrolls inside a fixed-size window.
struct SettingsView: View {
    @ObservedObject var m: SettingsModel
    var tab: SettingsTab = .general

    var body: some View {
        Form {
            switch tab {
            case .setup: setup
            case .general: general; perms
            case .engine: transcription
            case .shortcut: quick
            case .commands: commands
            case .about: about
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsWindow.size.width, height: SettingsWindow.size.height)
    }

    @ViewBuilder var transcription: some View {
        Section {
            Picker(selection: Binding(get: { m.engine }, set: { UserDefaults.standard.set(true, forKey: "engineChosen"); m.engine = $0 })) {
                Text(m.claudeOK ? "Claude Code" : "Claude Code, not signed in").tag(Engine.claude)
                Text(m.codexOK ? "Codex" : "Codex, not signed in").tag(Engine.codex)
                Text("Apple (offline)").tag(Engine.apple)
                if Engine.hasMLX {
                    Text(m.mlxReady ? "Local model" : "Local model, download required").tag(Engine.mlx)
                }
            } label: {
                Text("Default engine")
                Text("If it isn't signed in, Saysy quietly uses the other one.")
            }
            .pickerStyle(.radioGroup)
            if m.engine == .mlx && Engine.hasMLX {
                Picker(selection: $m.localModel) {
                    ForEach(LocalModel.allCases, id: \.self) { Text($0.title).tag($0) }
                } label: {
                    Text("Model")
                    Text(m.localModel.detail)
                }
                .disabled(m.mlxBusy)
                if m.lang == .hi && !m.localModel.supportsHindi {
                    Text("English only. Hindi needs Multilingual.").font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent {
                    if m.mlxBusy {
                        ProgressView().controlSize(.small)
                    } else if m.mlxReady {
                        Button("Remove") { m.removeLocal() }
                    } else {
                        Button("Download…") { m.downloadLocal() }
                    }
                } label: {
                    Text(m.mlxReady ? "Ready" : (m.mlxBusy ? "Downloading" : "Not downloaded"))
                    Text(m.mlxBusy ? m.mlxProgress
                         : m.mlxReady ? "Runs on this Mac, offline. Local models use \(m.mlxDisk)."
                         : (m.mlxProgress.isEmpty ? "Runs on this Mac, offline, after a one-time download." : m.mlxProgress))
                }
            } else {
                login("Claude Code", ok: m.claudeOK) { m.app?.connect(.claude) }
                login("Codex", ok: m.codexOK) { m.app?.connect(.codex) }
            }
            LabeledContent {
                Button(m.testing ? "Listening…" : "Test") { m.app?.runTest() }.disabled(m.testing)
            } label: {
                Text("Try it")
                Text(m.testText.isEmpty ? "Records 3 seconds and shows what it heard." : m.testText)
                    .textSelection(.enabled)
            }
        } header: { Text("Transcription") }
    }

    @ViewBuilder var quick: some View {
        Section {
            Picker(selection: $m.quickToggle) {
                ForEach(QuickToggle.allCases, id: \.self) { Text($0.title).tag($0) }
            } label: {
                Text("Quick toggle")
                Text("Starts or pauses listening. Three-finger double tap is recommended. ⌃⌥D always works too.")
            }
            if m.quickToggle.fingers == 3 && m.lookUpTap {
                LabeledContent {
                    Button("Open Trackpad Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension")!)
                    }
                } label: {
                    Text("Your trackpad also uses a three-finger tap for Look Up. Switch it to Force Click in Trackpad settings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: { Text("Quick toggle") }
    }

    @ViewBuilder var general: some View {
        Section {
            Picker("Language", selection: $m.lang) {
                ForEach(Lang.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Start listening when Saysy opens", isOn: $m.autoStart)
            Toggle("Open at login", isOn: Binding(get: { m.openAtLogin }, set: { m.app?.setLogin($0) }))
            Picker(selection: $m.copyMode) {
                Text("Type into apps (recommended)").tag(false)
                Text("Copy to clipboard").tag(true)
            } label: {
                Text("When you talk")
                Text(m.copyMode ? "Each sentence is copied. Press ⌘V to paste." : "Words appear where you click, as you speak.")
            }
            if !m.copyMode {
            LabeledContent {
                HStack {
                    Button(m.axOK ? "Choose Apps…" : "Allow…") { m.app?.requestAX() }
                    if SettingsView.newPermissionModel && !m.everyApp { Button("Every App…") { m.app?.requestAX(everyApp: true) } }
                }
            } label: {
                Text("Typing into apps")
                Text(!m.axOK ? "Not allowed yet. Saysy asks when you talk in an app."
                     : m.everyApp ? "Types into every app."
                     : m.typedApps.isEmpty ? "Types into the apps you choose for Saysy."
                     : "Typing works in \(m.typedApps.joined(separator: ", ")).")
            }
            }
            LabeledContent("Pause / resume") {
                Text("⌃⌥D").font(.body.monospaced()).foregroundStyle(.secondary)
            }
        } header: { Text("General") }
    }

    @ViewBuilder var perms: some View {
        Section {
            perm("Microphone", "mic", "Hears you when you speak.", ok: m.micOK) { m.app?.fixMic() }
            perm("App control", "keyboard", "Lets Saysy type into the apps you choose.", ok: m.axOK) { m.app?.requestAX() }
            perm("Screen Recording", "rectangle.dashed", "For screenshots and screen recordings.", ok: m.screenOK) { m.app?.fixScreen() }
            if !m.screenOK {
                LabeledContent {
                    Button("Restart Saysy") { m.app?.restart() }
                } label: {
                    Text("After allowing Screen Recording")
                    Text("macOS needs Saysy to restart once.")
                }
            }
        } header: { Text("Permissions") }
    }

    @ViewBuilder var commands: some View {
        Section {
            command("“Screenshot”", "Takes a picture of the screen.")
            command("“Screen record”", "Starts recording the screen.")
            command("“Stop”", "Stops the recording and saves it.")
            command("“New line”", "Starts a new line.")
            command("“Stop listening”", "Pauses Saysy.")
        } header: { Text("Voice commands") } footer: {
            Text("Say a command on its own, then pause. Inside a sentence it's typed as text.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    static var newPermissionModel: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 }

    @ViewBuilder var setup: some View {
        Section {
            step(1, "Microphone", "So Saysy can hear you.", done: m.micOK, button: "Allow…") { m.app?.fixMic() }
            step(2, "Typing into apps",
                 Self.newPermissionModel
                    ? "Select Saysy, press Choose Apps, and tick the apps you talk into. Or use Every App in General settings."
                    : "Turn on Saysy in the Accessibility list.",
                 done: m.axOK, button: m.axOK ? "Choose Apps…" : "Allow…") { m.app?.requestAX() }
            step(3, "Speech", m.engine == .codex && m.codexOK ? "Using your Codex login." : m.claudeOK ? "Using your Claude Code login." : m.codexOK ? "Using your Codex login." : "Sign in to Claude Code or Codex.",
                 done: m.claudeOK || m.codexOK, button: "Connect…") { m.app?.connect(m.codexOK ? .codex : .claude) }
        } header: { Text("Get started") } footer: {
            Text("Ticks update by themselves. Until typing is set up, Saysy asks for access when you talk in an app.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section {
            TextField("Click here, then say a sentence", text: $m.tryText, axis: .vertical)
                .lineLimit(2...4)
        } header: { Text("Try it") } footer: {
            Text("Screen Recording is asked for the first time you say “screenshot” or “screen record”.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func step(_ n: Int, _ title: String, _ detail: String, done: Bool, button: String, action: @escaping () -> Void) -> some View {
        LabeledContent {
            if !done || n == 2 { Button(button, action: action) }
        } label: {
            Label {
                Text(title); Text(detail)
            } icon: {
                Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle")
            }
        }
    }

    @ViewBuilder var about: some View {
        Section {
            LabeledContent("Version") {
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev").foregroundStyle(.secondary)
            }
        } header: { Text("Saysy") } footer: {
            Text("Found a problem? Open an issue at github.com/vtensor/saysy.").font(.caption).foregroundStyle(.secondary)
        }
    }

    func login(_ name: String, ok: Bool, connect: @escaping () -> Void) -> some View {
        LabeledContent(name) {
            if ok {
                Label("Connected", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon).foregroundStyle(.secondary)
            } else {
                Button("Connect…", action: connect)
            }
        }
    }

    func perm(_ name: String, _ symbol: String, _ why: String, ok: Bool, grant: @escaping () -> Void) -> some View {
        LabeledContent {
            if ok {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
            } else {
                Button("Allow…", action: grant)
            }
        } label: {
            Label { Text(name); Text(why) } icon: { Image(systemName: symbol) }
        }
    }

    func command(_ phrase: String, _ what: String) -> some View {
        LabeledContent(phrase) { Text(what).foregroundStyle(.secondary) }
    }
}

final class SettingsWindow: NSObject, NSWindowDelegate {
    let model = SettingsModel()
    private var window: NSWindow?
    private var timer: Timer?

    /// A fixed size that always fits the screen, with room to spare.
    static var size: CGSize {
        let vis = NSScreen.main?.visibleFrame.height ?? 800
        return CGSize(width: 560, height: min(460, max(300, vis - 160)))
    }

    func show() {
        if window == nil {
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            for t in SettingsTab.allCases {
                let h = NSHostingController(rootView: SettingsView(m: model, tab: t))
                h.title = t.title   // the toolbar-style tab controller shows this as the window title
                h.sizingOptions = []
                h.preferredContentSize = Self.size
                let item = NSTabViewItem(viewController: h)
                item.label = t.title
                item.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: t.title)
                tabs.addTabViewItem(item)
            }
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable]
            w.toolbarStyle = .preference
            w.setContentSize(Self.size)
            w.isReleasedWhenClosed = false
            w.delegate = self
            window = w
        }
        model.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        if timer == nil {
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.model.refresh() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    func windowWillClose(_ n: Notification) { timer?.invalidate(); timer = nil }
}

// MARK: - Dictation clipboard

/// Hands text and screenshots to the clipboard lazily. macOS asks Saysy for the data only when an
/// app actually reads it, which is how Saysy knows you pasted, with no extra permission.
/// Unpasted sentences within 20 s are joined. After a paste the next sentence starts fresh,
/// and the pasted content is cleared right after (0.25 s after the last read) so a stray ⌘V can't paste it again.
final class Clip: NSObject, NSPasteboardItemDataProvider {
    static let appendWindow: TimeInterval = 20
    static let earlyRead: TimeInterval = 0.3   // reads this soon after a copy come from clipboard managers, not you
    static let clearAfter: TimeInterval = 0.25 // after the last read, since one paste can read several types

    private let pb: NSPasteboard
    private(set) var text = ""
    private(set) var count = 0
    private var image: Data?
    private var written = Date.distantPast
    private var change = -1
    private var pasted = true
    private var clearWork: DispatchWorkItem?
    var onPaste: (() -> Void)?

    init(_ pb: NSPasteboard = .general) { self.pb = pb }

    /// Adds a sentence (or a line break). Returns true if it joined an unpasted batch.
    @discardableResult
    func add(_ t: String, newline: Bool = false) -> Bool {
        let joining = !pasted && image == nil && !text.isEmpty
            && Date().timeIntervalSince(written) < Self.appendWindow && pb.changeCount == change
        if newline {
            text = (joining ? text : "") + "\n"
        } else if joining {
            text += (text.hasSuffix("\n") ? "" : " ") + t
            count += 1
        } else {
            text = t
            count = 1
        }
        image = nil
        publish([.string])
        return joining
    }

    func addImage(_ png: Data) {
        image = png; text = ""; count = 0
        publish([.png, .tiff])
    }

    private func publish(_ types: [NSPasteboard.PasteboardType]) {
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: types)
        pb.clearContents()
        pb.writeObjects([item])
        change = pb.changeCount
        written = Date()
        pasted = false
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        switch type {
        case .png: if let image { item.setData(image, forType: .png) }
        case .tiff: if let image, let t = NSImage(data: image)?.tiffRepresentation { item.setData(t, forType: .tiff) }
        default: item.setString(text, forType: type)
        }
        guard pb.changeCount == change else { return }
        if !pasted {
            if Date().timeIntervalSince(written) < Self.earlyRead {
                log("clipboard read right after copy, not counted as a paste")
                return
            }
            pasted = true
            log("clipboard pasted")
            onPaste?()
        }
        // Never clear inside this callback (the paste is still in progress). Each read pushes the clear back.
        clearWork?.cancel()
        let ch = change
        let w = DispatchWorkItem { [self] in
            guard pb.changeCount == ch else { return }
            pb.clearContents()
            text = ""; image = nil; count = 0
        }
        clearWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.clearAfter, execute: w)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}

    /// `Saysy --selftest-clipboard`: exercises the logic on a private pasteboard, reading it from a
    /// separate process the way a real paste does. Your clipboard is not touched.
    static func runSelfTest() -> Bool {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--read-pasteboard"), i + 1 < a.count {
            let p = NSPasteboard(name: NSPasteboard.Name(a[i + 1]))
            if a.contains("--two-types") {
                // like an app that reads PNG, then TIFF, 100 ms apart during one paste
                let png = p.data(forType: .png)?.count ?? 0
                Thread.sleep(forTimeInterval: 0.1)
                let tiff = p.data(forType: .tiff)?.count ?? 0
                print(png > 0 && tiff > 0 ? "png+tiff" : "missing png=\(png) tiff=\(tiff)", terminator: "")
                return true
            }
            if let s = p.string(forType: .string) { print(s, terminator: "") }
            else if let d = p.data(forType: .png) { print("png:\(d.count)", terminator: "") }
            else { print("<empty>", terminator: "") }
            return true
        }
        guard a.contains("--selftest-clipboard") else { return false }
        let name = NSPasteboard.Name("app.saysy.selftest.\(getpid())")
        let pb = NSPasteboard(name: name)
        let clip = Clip(pb)
        var pastes = 0
        clip.onPaste = { pastes += 1 }
        func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func paste(_ extra: [String] = []) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? a[0])
            p.arguments = ["--read-pasteboard", name.rawValue] + extra
            let out = Pipe(); p.standardOutput = out
            try? p.run()
            while p.isRunning { spin(0.02) }
            return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }
        var ok = true
        func check(_ label: String, _ got: String, _ want: String) {
            ok = ok && got == want
            print("\(got == want ? "PASS" : "FAIL")  \(label): \"\(got)\"")
        }
        clip.add("Hello one."); spin(0.5)
        clip.add("Hello two."); spin(0.5)
        check("two unpasted sentences are joined", paste(), "Hello one. Hello two.")
        spin(0.3)
        clip.add("Fresh start."); spin(0.5)
        check("after a paste, the next sentence starts fresh", paste(), "Fresh start.")
        spin(0.35)
        check("clipboard is empty 0.35 s after a paste", paste(), "<empty>")
        clip.add("Early.")
        check("instant read (clipboard manager) is not a paste", pb.string(forType: .string) ?? "", "Early.")
        spin(0.5)
        clip.add("Still joined."); spin(0.5)
        check("so the next sentence still joins", paste(), "Early. Still joined.")
        spin(0.35)
        let png = Icons.png(32) { Icons.drawAppIcon($0, size: $1) } ?? Data()
        clip.addImage(png); spin(0.5)
        check("screenshot pastes as an image", paste(), "png:\(png.count)")
        spin(0.35)
        check("screenshot is cleared after the paste", paste(), "<empty>")
        clip.addImage(png); spin(0.5)
        check("one paste reading two types 100 ms apart gets both", paste(["--two-types"]), "png+tiff")
        spin(0.35)
        check("then the clipboard is cleared", paste(), "<empty>")
        check("pastes detected", "\(pastes)", "5")
        pb.releaseGlobally()
        print(ok ? "ALL PASS" : "SOME FAILED")
        exit(ok ? 0 : 1)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let hud = HUD()
    private let keepNotice = KeepNotice()
    private let pill = WavePill()
    private let settings = SettingsWindow()
    private var wantListening = false
    private let capture = AudioCapture()
    private let audioQ = DispatchQueue(label: "saysy.vad")
    private var enabled = false
    private var hotKeyRef: EventHotKeyRef?

    // VAD state (audioQ only)
    private var session: SpeechSession?
    private var testSession: SpeechSession?
    private var noiseFloor: Float = -55
    private var preroll: [(Data, AVAudioPCMBuffer)] = []
    private var loudRun = 0
    private var voicedChunks = 0
    private var lastVoice = Date.distantPast
    private var sessionStart = Date.distantPast
    private var sessionEngine: Engine = .claude
    private var sessionLive = false   // text is typed while you talk (Claude, Apple)

    private let clip = Clip()
    private let recorder = ScreenRecorder()
    private var recordTimer: Timer?
    private var askAXAfterMic = false

    // Test (main)
    private var testCapture = false
    private var testID = 0

    /// Saysy used to be called DicTate. On the first launch after the rename, settings carry over
    /// (except the first-run flag, so the permission steps show again for the new app).
    private func migrateFromDicTate() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "migratedFromDicTate") else { return }
        d.set(true, forKey: "migratedFromDicTate")
        guard let old = d.persistentDomain(forName: "app.dictate.menubar") else { return }
        for (k, v) in old where k != "onboarded" && !k.hasPrefix("NS") && d.object(forKey: k) == nil { d.set(v, forKey: k) }
        log("migrated \(old.count) settings from DicTate")
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        log("Saysy launched")
        migrateFromDicTate()
        watchTyping()
        settings.model.app = self
        settings.model.refresh()   // also settles the default engine before the first sentence
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        registerHotkey()
        // Fallback in case macOS shows a cached blank icon for the bundle.
        if let png = Icons.png(512, { Icons.drawAppIcon($0, size: $1) }), let img = NSImage(data: png) { NSApp.applicationIconImage = img }
        Trackpad.shared.onTap = { [weak self] in self?.gestureToggle() }
        Trackpad.shared.apply(Settings.quickToggle)
        capture.onChunk = { [weak self] d, b, db in self?.pill.feed(db: db); self?.audioQ.async { self?.onAudio(d, b, db) } }
        let firstRun = !UserDefaults.standard.bool(forKey: "onboarded")
        UserDefaults.standard.set(true, forKey: "onboarded")
        wantListening = firstRun || Settings.autoStart
        log("permissions at launch: mic=\(micOK) screen=\(screenOK) typing=\(axOK) axListed=\(AXIsProcessTrusted()) postEvents=\(CGPreflightPostEventAccess())")
        Local.backend?.onChange = { [weak self] in self?.settings.model.mlxRefresh() }
        if Settings.engine == .mlx { Local.backend?.startServer() }
        recorder.onStop = { [weak self] url, err in self?.recordingStopped(url, err) }
        // First run asks in order: microphone, then Accessibility (so Saysy can type for you).
        askAXAfterMic = false   // the Get Started page asks for app control with its own button
        // Once per installed build, if typing is off, let macOS show its own Accessibility prompt.
        // It lists Saysy in Settings for you, so turning it on is one switch.
        let build = (try? FileManager.default.attributesOfItem(atPath: Bundle.main.executablePath ?? "")[.modificationDate] as? Date).map { "\($0.timeIntervalSince1970)" } ?? "?"
        if !firstRun && !axOK && UserDefaults.standard.string(forKey: "axAskedForBuild") != build {
            UserDefaults.standard.set(build, forKey: "axAskedForBuild")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.askSystemForTyping() }
        }
        if firstRun || !micOK {
            settings.show()
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { fixMic() }
            else if askAXAfterMic { askAXAfterMic = false; requestAX() }
        } else if wantListening {
            wantListening = false
            setEnabled(true)
        }
        // SAYSY_TEST_TYPE=1: open an empty TextEdit document and check which way of typing reaches it.
        // SAYSY_TEST_APPS=<bundle ids, comma separated>: read-only check that each app shows a focused
        // element and a reachable Paste item. Nothing is typed or pasted. Use only apps Saysy may control.
        if let list = ProcessInfo.processInfo.environment["SAYSY_TEST_APPS"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                for bid in list.split(separator: ",").map(String.init) {
                    guard let a = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first else { log("app check \(bid): not running"); continue }
                    let app = AXUIElementCreateApplication(a.processIdentifier)
                    let (el, err) = Paster.focusedElement(app, pid: a.processIdentifier)
                    var role: CFTypeRef?
                    if let el { AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) }
                    var bar: CFTypeRef?
                    let barErr = AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar)
                    print("app check \(bid): allowed=\(err != .apiDisabled)"); fflush(stdout)
                    log("app check \(bid): allowed=\(err != .apiDisabled) focus=\(role as? String ?? "none (\(err.rawValue))") menuBar=\(barErr == .success) paste=\(Paster.findPaste(app) != nil)")
                }
            }
        }
        // SAYSY_TEST_FOCUS=<bundle id>: read-only check of that app's focused field (nothing is typed).
        if let bid = ProcessInfo.processInfo.environment["SAYSY_TEST_FOCUS"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let a = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first else { log("focus probe: \(bid) not running"); return }
                let app = AXUIElementCreateApplication(a.processIdentifier)
                var foc: CFTypeRef?
                var e = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &foc)
                log("focus probe \(bid): first try AX \(e.rawValue)")
                if e != .success { Paster.wakeAccessibility(app); usleep(500_000); e = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &foc) }
                var role: CFTypeRef?; var settable: DarwinBoolean = false
                if let f = foc {
                    AXUIElementCopyAttributeValue(f as! AXUIElement, kAXRoleAttribute as CFString, &role)
                    AXUIElementIsAttributeSettable(f as! AXUIElement, kAXSelectedTextAttribute as CFString, &settable)
                }
                log("focus probe \(bid): after wake AX \(e.rawValue) role=\(role as? String ?? "-") selectedTextSettable=\(settable.boolValue)")
            }
        }
        if ProcessInfo.processInfo.environment["SAYSY_TEST_TYPE"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.typingProbe() }
        }
        // SAYSY_TEST_RECORD=<seconds>: record that long right after launch, then stop (for testing).
        if let t = ProcessInfo.processInfo.environment["SAYSY_TEST_RECORD"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.startRecording()
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.stopRecording() }
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        Local.backend?.stopServer()
        recorder.stop()
    }

    // MARK: Permissions

    private var micOK: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    /// Typing needs both: Accessibility, and macOS letting Saysy send keystrokes (checked separately by macOS).
    private var axOK: Bool { typingAllowed() }
    private var screenOK: Bool { CGPreflightScreenCaptureAccess() }

    /// Called every second while Settings is open: start listening as soon as the mic is allowed.
    func permissionsChanged() {
        if askAXAfterMic && AVCaptureDevice.authorizationStatus(for: .audio) != .notDetermined {
            askAXAfterMic = false
            if !axOK { requestAX() }
        }
        if wantListening && !enabled && micOK {
            wantListening = false
            setEnabled(true)
        }
    }

    private func openSettings(_ anchor: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
    }

    func fixMic() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { ok in log("mic permission: \(ok)") }
        } else { openSettings("Privacy_Microphone") }
    }
    func fixScreen() {
        if !CGRequestScreenCaptureAccess() { openSettings("Privacy_ScreenCapture") }
    }
    func typingProbe() {
        log("probe: typingAllowed=\(typingAllowed()) ax=\(AXIsProcessTrusted()) postEvents=\(CGPreflightPostEventAccess()) secureInput=\(IsSecureEventInputEnabled())")
        let f = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("saysy-typing-test.txt")
        try? "".write(to: f, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open([f], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: NSWorkspace.OpenConfiguration())
        func value(_ pid: pid_t) -> String {
            let app = AXUIElementCreateApplication(pid)
            var foc: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &foc)
            guard err == .success, let el = foc else { return "<no focus, AX error \(err.rawValue)>" }
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(el as! AXUIElement, kAXValueAttribute as CFString, &v)
            return (v as? String) ?? "<no value>"
        }
        var steps: [(String, () -> Void)] = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard let te = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").first else { log("probe: TextEdit not running"); return }
            log("probe: front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
            log("probe insert TextEdit: \(Paster.insert("ax ", pid: te.processIdentifier) ? "ok" : "refused")")
            steps = [
                ("hid", { Paster.tap = .cghidEventTap; Paster.type("hid ") }),
                ("session", { Paster.tap = .cgSessionEventTap; Paster.type("session ") }),
                ("pid", { Paster.type("pid ", toPID: te.processIdentifier) }),
            ]
            var i = 0
            func next() {
                guard i < steps.count else { Paster.tap = .cghidEventTap; log("probe: done"); return }
                let (name, run) = steps[i]; i += 1
                run()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    let v = value(te.processIdentifier)
                    log("probe \(name): \(v.contains(name) ? "ARRIVED" : "missing") (field: \(v.prefix(60)))")
                    next()
                }
            }
            next()
        }
    }

    /// macOS's own prompts: Accessibility, and permission to send keystrokes. No Settings window of ours on top.
    func askSystemForTyping() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let ax = AXIsProcessTrustedWithOptions(opts)
        let post = CGPreflightPostEventAccess() || CGRequestPostEventAccess()
        log("asked macOS for typing: ax=\(ax) postEvents=\(post)")
    }

    /// Notices when Accessibility is turned on or off, without a restart.
    private var typingTimer: Timer?
    private var typingWasOn: Bool?
    private func watchTyping() {
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let on = self.axOK
            if let was = self.typingWasOn, was != on {
                log("typing changed: \(on ? "on" : "off") ax=\(AXIsProcessTrusted()) postEvents=\(CGPreflightPostEventAccess())")
                self.hud.show(on ? "Typing is on. Saysy types where you click." : "Typing is off. Sentences are copied, press ⌘V.", for: 3)
                self.settings.model.refresh()
            }
            self.typingWasOn = on
        }
        RunLoop.main.add(t, forMode: .common)
        typingTimer = t
    }

    /// Opens System & App Protection Override (macOS 27), where Saysy gets its apps to type into.
    /// Asking macOS first puts Saysy under "Recently Requested" in that pane's + menu.
    func requestAX(everyApp: Bool = false) {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        // On macOS 27 the link form of this anchor lands on the screen-reader page; asking System Settings
        // to reveal it lands on System & App Protection Override. macOS asks once to let Saysy do that.
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            let src = """
            tell application "System Settings"
                activate
                reveal anchor "Privacy_Accessibility" of pane id "com.apple.settings.PrivacySecurity.extension"
            end tell
            """
            var err: NSDictionary?
            NSAppleScript(source: src)?.executeAndReturnError(&err)
            if err == nil {
                hud.show(everyApp ? "Select Saysy and choose Override System Protections. macOS shows a warning first."
                                  : "Select Saysy, press Choose Apps, and tick the apps you talk into.", for: 6)
                return
            }
            log("reveal settings failed: \(err?[NSAppleScript.errorNumber] ?? "?")")
        }
        openSettings("Privacy_Accessibility")
    }
    func setLogin(_ on: Bool) {
        if #available(macOS 13, *) {
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { hud.show(error.localizedDescription, for: 3) }
        }
        settings.model.refresh()
    }
    func restart() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 0.7; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    /// Opens Terminal (via a .command file, so no Automation permission is needed) to log in.
    private var lastConnect = Date.distantPast
    func connect(_ e: Engine) {
        // One Terminal window per click, even if the button fires twice.
        guard Date().timeIntervalSince(lastConnect) > 3 else { log("connect: ignored repeat click"); return }
        lastConnect = Date()
        log("connect: \(e.rawValue)")
        let (bin, cmd, help, install): (String, String, String, String) = e == .claude
            ? ("claude", "claude auth login", "Finish signing in to Claude in your browser, then come back to Saysy.",
               "curl -fsSL https://claude.ai/install.sh | bash")
            : ("codex", "codex login", "Finish the ChatGPT sign-in in your browser, then come back to Saysy.",
               "npm install -g @openai/codex   (or: brew install codex)")
        let script = """
        #!/bin/zsh -l
        clear
        echo "Saysy: connect \(bin)"
        echo "\(help)"
        echo
        # Run from Saysy's own empty folder, so the sign-in never asks about trusting a project folder.
        mkdir -p "$HOME/Library/Application Support/Saysy/login" && cd "$HOME/Library/Application Support/Saysy/login"
        if ! command -v \(bin) >/dev/null 2>&1; then
          echo "\(bin) isn't installed. Install it first:"
          echo "  \(install)"
          echo; echo "Then press Connect in Saysy again."
          exit 1
        fi
        \(cmd)
        """
        let f = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("saysy-connect-\(e.rawValue).command")
        do {
            try script.write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
            NSWorkspace.shared.open(f)
        } catch {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(cmd, forType: .string)
            hud.show("Open Terminal and run “\(cmd)” (copied)", for: 5)
        }
        if e == .claude { Creds.invalidateClaude() }
    }

    // MARK: Hotkey ⌃⌥D

    private func registerHotkey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x44435454), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    // MARK: Listening on/off

    @objc func toggle() { setEnabled(!enabled) }

    private func gestureToggle() {
        setEnabled(!enabled)
        if micOK { hud.show(enabled ? "Listening" : "Paused", for: 1.2) }
    }

    private func setEnabled(_ on: Bool) {
        if on {
            guard micOK else { wantListening = true; settings.show(); fixMic(); return }
            if !capture.running {
                do { try capture.start() } catch {
                    hud.show("Microphone error: \(error.localizedDescription)", for: 4); log("mic start error \(error)"); return
                }
            }
            enabled = true
            pill.show()
            hud.show(Settings.copyMode ? "Listening. Talk, then press ⌘V to paste." : (axOK ? "Listening. Click a field and talk." : "Listening. Allow Saysy to type, then click a field and talk."), for: 3)
        } else {
            if !testCapture { capture.stop() }
            audioQ.async { self.endSession(cancel: false) }
            enabled = false
            pill.hide()
            hud.show("Saysy paused", for: 1.2)
        }
        log("enabled=\(enabled)")
        updateIcon()
    }

    /// A still icon: full colour while the mic is on, light grey while paused. No animation, so no CPU.
    private func updateIcon(active: Bool = false) {
        let img = Icons.menuBar(recorder.isRecording ? .recording : (enabled ? .listening : .paused))
        if statusItem.button?.image !== img { statusItem.button?.image = img }
    }

    // MARK: VAD + sessions (audioQ)

    private func onAudio(_ pcm: Data, _ buf: AVAudioPCMBuffer, _ db: Float) {
        if let t = testSession { t.feed(pcm, buf); return }
        guard enabled else { return }
        let threshold = max(noiseFloor + 12, -52)
        let voiced = db > threshold
        let now = Date()
        if let s = session {
            s.feed(pcm, buf)
            if voiced { lastVoice = now; voicedChunks += 1 }
            let age = now.timeIntervalSince(sessionStart)
            let quiet = now.timeIntervalSince(lastVoice)
            if sessionLive || sessionEngine == .claude {
                // Text is typed while you talk, so a phrase can run long and only a pause ends it.
                // Apple's recognizer stops after about a minute, so its phrases are cut before that.
                if quiet > 0.9 || age > (sessionEngine == .apple ? 50 : 110) { endSession(cancel: voicedChunks < 4) }
            } else {
                // Codex, local models and Apple in Copy mode answer only when a phrase ends, so phrases are
                // kept short: a 0.7 s pause ends one, or a 0.3 s breath once it is 2.5 s long. At 8 s it is
                // cut, and if you are still talking the next phrase starts at once.
                let hardCut = age > 8
                if quiet > 0.7 || (age > 2.5 && quiet > 0.3) || hardCut {
                    endSession(cancel: voicedChunks < 4)
                    if hardCut && quiet < 0.3 { startSession() }
                }
            }
        } else {
            if !voiced {
                noiseFloor = db < noiseFloor ? noiseFloor * 0.8 + db * 0.2 : noiseFloor * 0.995 + db * 0.005
            }
            preroll.append((pcm, buf))
            var frames = preroll.reduce(0) { $0 + Int($1.1.frameLength) }
            while frames > 8000, !preroll.isEmpty { frames -= Int(preroll.removeFirst().1.frameLength) } // 0.5 s
            loudRun = voiced ? loudRun + 1 : 0
            if loudRun >= 2 { startSession() }
        }
    }

    /// Builds a session for the chosen engine, falling back to Apple speech when no login is found.
    private func makeSession(onText: @escaping TextHandler, onError: @escaping ErrorHandler) -> (SpeechSession?, Engine) {
        let lang = Settings.lang
        var engine = Settings.engine
        var s: SpeechSession?
        // If the chosen login is missing, use the other subscription, then Apple. Say so once per launch.
        if engine == .claude {
            if let tok = Creds.claudeToken() {
                s = ClaudeSession(token: tok, lang: lang, onText: onText, onError: onError)
            } else {
                engine = Creds.codexAuth() != nil ? .codex : .apple
                log("fallback: claude not signed in, using \(engine.rawValue)")
            }
        }
        if engine == .codex && s == nil {
            if let a = Creds.codexAuth() {
                s = CodexSession(auth: a, lang: lang, onText: onText, onError: onError)
            } else if let tok = Creds.claudeToken() {
                log("fallback: codex not signed in, using claude")
                s = ClaudeSession(token: tok, lang: lang, onText: onText, onError: onError)
            } else {
                engine = .apple
            }
        }
        // Claude and Codex stand in for each other quietly. Only Apple's engine gets a notice, once per launch.
        if engine == .apple && Settings.engine != .apple {
            fallbackNotice("Claude and Codex aren't signed in. Using Apple's on-device engine for now.", onError)
        }
        if engine == .mlx {
            if let b = Local.backend, b.ready(Settings.localModel) {
                s = MLXSession(lang: lang, onText: onText, onError: onError)
            } else {
                onError("The local model isn't downloaded yet. Get it in Settings. Using Apple speech for now.")
                engine = .apple
            }
        }
        if engine == .apple { s = AppleSession(lang: lang, onText: onText, onError: onError) }
        return (s, engine)
    }

    private var noticesShown: Set<String> = []
    private func fallbackNotice(_ m: String, _ onError: ErrorHandler) {
        if noticesShown.insert(m).inserted { onError(m) } else { log("fallback: \(m)") }
    }

    private func startSession() {
        let onText: TextHandler = { [weak self] t, final in DispatchQueue.main.async { self?.gotText(t, final: final) } }
        let onError: ErrorHandler = { [weak self] m in DispatchQueue.main.async { self?.hud.show(m, for: 5) }; log("error: \(m)") }
        let (made, engine) = makeSession(onText: onText, onError: onError)
        guard let s = made else { preroll.removeAll(); return }
        let onLive: (String, Bool) -> Void = { [weak self] t, final in DispatchQueue.main.async { self?.deliver(t, final: final) } }
        sessionLive = false
        if !Settings.copyMode {
            if let c = s as? ClaudeSession { c.onLive = onLive; sessionLive = true }
            if let a = s as? AppleSession { a.onLive = onLive; sessionLive = true }
        }
        // Live phrases hold command words until Saysy knows whether a text box has focus. Ask the app you
        // are talking into (the one Saysy types into anyway), off the audio queue.
        if sessionLive {
            DispatchQueue.main.async { [weak self] in
                self?.textFieldFocused { field in
                    (s as? ClaudeSession)?.fieldFocused = field
                    (s as? AppleSession)?.fieldFocused = field
                }
            }
        }
        session = s
        sessionEngine = engine
        sessionStart = Date(); lastVoice = Date(); voicedChunks = loudRun
        for (d, b) in preroll { s.feed(d, b) }
        preroll.removeAll()
        log("session start engine=\(engine.rawValue) lang=\(Settings.lang.rawValue) floor=\(noiseFloor)")
        DispatchQueue.main.async { self.updateIcon(active: true); self.pill.setMode(.capturing) }
    }

    private func endSession(cancel: Bool) {
        guard let s = session else { return }
        session = nil
        loudRun = 0
        if cancel { s.cancel() } else { s.finish() }
        log("session end cancel=\(cancel) voiced=\(voicedChunks)")
        DispatchQueue.main.async { self.updateIcon(); self.pill.setMode(cancel ? .idle : .transcribing) }
    }

    // MARK: Settings ▸ Test (main)

    func runTest() {
        guard micOK else { fixMic(); settings.model.testText = "Allow the microphone first."; return }
        testID += 1
        let id = testID
        let m = settings.model
        m.testing = true
        m.testText = "Speak now…"
        if !capture.running {
            do { try capture.start(); testCapture = true } catch { finishTest(id, "Mic error: \(error.localizedDescription)"); return }
        }
        let onText: TextHandler = { [weak self] t, final in
            guard final else { return }
            DispatchQueue.main.async { self?.finishTest(id, t.isEmpty ? "Heard nothing." : "“\(t)”") }
        }
        let onError: ErrorHandler = { [weak self] msg in DispatchQueue.main.async { self?.finishTest(id, msg) } }
        audioQ.async { [self] in
            endSession(cancel: true)
            let (s, engine) = makeSession(onText: onText, onError: onError)
            testSession = s
            log("test start engine=\(engine.rawValue)")
            audioQ.asyncAfter(deadline: .now() + 3) { [self] in
                testSession?.finish()
                testSession = nil
                DispatchQueue.main.async {
                    if self.testID == id, self.settings.model.testing { self.settings.model.testText = "Transcribing…" }
                    if self.testCapture && !self.enabled { self.capture.stop() }
                    self.testCapture = false
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            self?.finishTest(id, "No result. Check your mic and login.")
        }
    }

    private func finishTest(_ id: Int, _ text: String) {
        guard id == testID, settings.model.testing else { return }
        settings.model.testing = false
        settings.model.testText = text
        log("test done")
    }

    // MARK: Text handling (main)

    /// Voice commands run only when no text box is focused and the whole phrase is the command, said on
    /// its own. In a text box everything is typed, commands included (see `command(for:field:recording:)`).
    static let shotCommands: Set<String> = ["screenshot", "screen shot", "take screenshot", "take a screenshot",
        "take screen shot", "take a screen shot", "स्क्रीनशॉट", "स्क्रीन शॉट", "स्क्रीनशॉट लो", "स्क्रीनशॉट लीजिए"]
    static let recordCommands: Set<String> = ["screen record", "screen recording", "start screen recording", "start screen record",
        "record screen", "record the screen", "record my screen", "start recording the screen", "स्क्रीन रिकॉर्ड", "स्क्रीन रिकॉर्डिंग"]
    static let stopCommands: Set<String> = ["stop", "stop recording", "stop screen recording", "stop the recording",
        "stop screen record", "stop the screen recording", "स्टॉप", "रिकॉर्डिंग बंद करो"]
    static let newlineCommands: Set<String> = ["new line", "newline", "next line", "press enter", "न्यू लाइन"]
    static let pauseCommands: Set<String> = ["stop listening", "stop dictation", "saysy stop", "saysy off"]

    static var allCommands: [String] { Array(shotCommands) + Array(recordCommands) + Array(stopCommands) + Array(newlineCommands) + Array(pauseCommands) }

    /// True while the words so far are a voice command, or its first words ("take a" of "take a screenshot").
    static func couldBeCommand(_ text: String) -> Bool { isStart(of: allCommands, text) }
    /// The same for "new line" alone, the one command that also works in a text box.
    static func couldBeNewline(_ text: String) -> Bool { isStart(of: Array(newlineCommands), text) }
    private static func isStart(of commands: [String], _ text: String) -> Bool {
        let n = normalize(text)
        guard !n.isEmpty else { return true }
        return commands.contains { $0 == n || $0.hasPrefix(n + " ") }
    }

    enum Command { case screenshot, record, stopRecording, newline, pause }

    /// Vikram's rule: with a text box focused, everything you say is typed, commands included, except
    /// "new line" said on its own between pauses, which presses Return ("put this on a new line" is typed).
    /// Without a text box, a phrase that is exactly a command runs it. Stopping a recording always works.
    /// `field` is nil when Saysy can't tell (the app doesn't allow it); that counts as no text box.
    static func command(for text: String, field: Bool?, recording: Bool) -> Command? {
        let n = normalize(text)
        if recording && stopCommands.contains(n) { return .stopRecording }
        if field == true { return newlineCommands.contains(n) ? .newline : nil }
        if shotCommands.contains(n) { return .screenshot }
        if recordCommands.contains(n) { return .record }
        if pauseCommands.contains(n) { return .pause }
        if newlineCommands.contains(n) { return .newline }
        return nil
    }

    static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.punctuationCharacters.union(.symbols)).joined()
            .replacingOccurrences(of: "।", with: "")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Typing goes straight into the focused field when Accessibility is allowed (checked live), else the clipboard.
    private var canType: Bool { axOK }
    /// The last app that refused Saysy, offered in the menu so allowing it is one click away.
    // The latest app that got a copied sentence because Saysy isn't allowed there. Shown in the menu for 10 minutes.
    var blockedApp: String?
    var blockedBid: String?
    var blockedAt = Date.distantPast
    static let neverOffer: Set<String> = ["com.apple.systempreferences", "com.apple.finder", "com.apple.loginwindow",
        "com.apple.controlcenter", "com.apple.Spotlight", "com.apple.dock", "com.apple.notificationcenterui",
        "com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "app.saysy.menubar"]
    private var axRefused: [String: Date] = [:]   // app -> when macOS said no; retried after 15 seconds

    private func gotText(_ text: String, final: Bool) {
        guard !text.isEmpty else { return }
        if !final { return }   // your words are never shown in a popup
        pill.setMode(.idle)
        log("final: \(text.count) chars")
        let recording = recorder.isRecording
        // Only a phrase that could be a command needs to know about the text box, so other apps are asked
        // nothing for ordinary dictation.
        guard Self.command(for: text, field: false, recording: recording) != nil else { deliver(text + " ", final: true); return }
        textFieldFocused { [weak self] field in
            guard let self else { return }
            switch Self.command(for: text, field: field, recording: recording) {
            case .screenshot?: log("command: screenshot"); self.takeScreenshot()
            case .record?: log("command: record"); self.startRecording()
            case .stopRecording?: log("command: stop recording"); self.stopRecording()
            case .pause?: log("command: stop listening"); self.setEnabled(false)
            case .newline?: log("command: new line"); self.deliver("\n", final: true)
            case nil: self.deliver(text + " ", final: true)
            }
        }
    }

    private let focusQ = DispatchQueue(label: "saysy.focus")
    /// Whether the app you are talking into has a text box focused (nil: it doesn't let Saysy look).
    /// Asks only that app, and not one that refused Saysy in the last 15 seconds.
    private func textFieldFocused(_ done: @escaping (Bool?) -> Void) {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier == getpid() { done(NSApp.keyWindow?.firstResponder is NSTextView); return }
        guard canType, let pid = front?.processIdentifier,
              Date().timeIntervalSince(axRefused[front?.bundleIdentifier ?? "?"] ?? .distantPast) > 15 else { done(nil); return }
        focusQ.async { let r = Paster.fieldFocused(pid: pid); DispatchQueue.main.async { done(r) } }
    }

    // Text held for an app Saysy isn't allowed in yet. Typed if access comes within 15 seconds.
    private var held = "", heldBid = "", heldAt = Date.distantPast
    private var askedThisLaunch = Set<String>()

    /// Puts text where the user is typing. Never uses the clipboard unless the user picked Copy mode.
    private func deliver(_ text: String, final: Bool) {
        guard !text.isEmpty else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let name = front?.localizedName ?? "this app"
        let bid = front?.bundleIdentifier ?? "?"
        if Settings.copyMode {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { copy(t) }
            return
        }
        var out = text
        if !held.isEmpty {
            if heldBid == bid && Date().timeIntervalSince(heldAt) < 15 { out = held + out }
            held = ""
        }
        if front?.processIdentifier == getpid(), let tv = NSApp.keyWindow?.firstResponder as? NSTextView {
            tv.insertText(out, replacementRange: tv.selectedRange())   // Saysy's own test box
            return
        }
        if canType, Date().timeIntervalSince(axRefused[bid] ?? .distantPast) > 15, let pid = front?.processIdentifier, Paster.insert(out, pid: pid) {
            log("typed \(out.count) chars into \(bid) via accessibility")
            if !settings.model.typedApps.contains(name) { settings.model.typedApps.append(name) }
            if blockedBid == bid { blockedApp = nil; blockedBid = nil }
            return
        }
        if canType && CGPreflightPostEventAccess() {
            log("typed \(out.count) chars into \(bid) via keystrokes")
            Paster.type(out)
            return
        }
        // Not typed. Hold it briefly instead of copying, and ask for access once.
        held = out; heldBid = bid; heldAt = Date()
        if canType && Paster.lastRefused { axRefused[bid] = Date() }
        log("held: can't type into \(bid) (ax=\(AXIsProcessTrusted()) noTextBox=\(Paster.lastNoTextBox))")
        if canType && Paster.lastKeysDropped && !askedThisLaunch.contains(bid) {
            // The app is allowed, but macOS dropped the keystrokes Saysy sent it. Only "every app" lets them through.
            askedThisLaunch.insert(bid)
            keepNotice.show(title: "Saysy can't type in \(name) yet",
                            body: "This app needs Saysy allowed for every app. Select Saysy and turn it on.",
                            button: "Allow…") { [weak self] in self?.requestAX(everyApp: true) }
        } else if canType && Paster.lastNoTextBox {
            if final { hud.show("Click into a text box, then talk.", for: 3) }
        } else if Self.neverOffer.contains(bid) {
            if final { hud.show("Saysy can't type in \(name).", for: 3) }
        } else if (!canType || Paster.lastRefused) && !askedThisLaunch.contains(bid) {
            // Only when macOS really refused Saysy for this app (or nothing is allowed yet).
            askedThisLaunch.insert(bid)
            blockedApp = name; blockedBid = bid; blockedAt = Date()
            keepNotice.show(title: "Give Saysy access to \(name)",
                            body: "So it can type here. Select Saysy, press Choose Apps, and tick \(name).",
                            button: "Allow…") { [weak self] in self?.requestAX() }
        }
    }

    private func copy(_ t: String, newline: Bool = false) {
        let joined = clip.add(t, newline: newline)
        if newline { hud.show("New line added. Press ⌘V.", for: 2) }
        else if joined { hud.show("\(clip.count) sentences copied. Press ⌘V.", for: 3) }
        else { hud.show("Copied. Press ⌘V.", for: 3) }
    }

    /// Copies a screenshot. With Screen Recording allowed: the whole screen under the mouse.
    /// Without it: macOS's own area picker (screencapture -i), which needs no permission from Saysy.
    private func takeScreenshot() {
        hud.hide()
        let interactive = !screenOK
        let mouse = NSEvent.mouseLocation
        let idx = (NSScreen.screens.firstIndex { $0.frame.contains(mouse) } ?? 0) + 1
        let path = NSTemporaryDirectory() + "saysy-shot-\(UUID().uuidString).png"
        let args = interactive ? ["-i", "-x", path] : ["-x", "-D", "\(idx)", path]
        if interactive { hud.show("Drag to pick an area. Space picks a window, Esc cancels.", for: 3) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = args
            try? p.run(); p.waitUntilExit()
            let data = FileManager.default.contents(atPath: path)
            try? FileManager.default.removeItem(atPath: path)
            DispatchQueue.main.async {
                log("screenshot interactive=\(interactive) status=\(p.terminationStatus) bytes=\(data?.count ?? 0)")
                guard let data, !data.isEmpty else {
                    self.hud.show(interactive ? "Screenshot cancelled" : "Screenshot failed", for: 2); return
                }
                self.clip.addImage(data)
                NSSound(named: "Tink")?.play()
                if self.canType {
                    Paster.cmd(9)
                    self.hud.show("Screenshot pasted", for: 1.5)
                } else {
                    self.hud.show("Screenshot copied. Press ⌘V.", for: 3)
                }
            }
        }
    }

    // MARK: Menu (minimal)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = !micOK ? "Saysy needs the microphone" : (enabled ? "Saysy is listening" : "Saysy is paused")
        let head = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        let t = NSMenuItem(title: enabled ? "Pause Listening" : "Resume Listening", action: #selector(toggle), keyEquivalent: "d")
        t.keyEquivalentModifierMask = [.control, .option]
        t.target = self
        menu.addItem(t)
        if recorder.isRecording {
            let r = NSMenuItem(title: "Stop Recording", action: #selector(stopRecordingMenu), keyEquivalent: "")
            r.target = self
            menu.addItem(r)
        }
        if Date().timeIntervalSince(blockedAt) > 600 { blockedApp = nil; blockedBid = nil }
        if let b = blockedApp {
            let a = NSMenuItem(title: "Allow Saysy to Type in \(b)…", action: #selector(allowBlocked), keyEquivalent: "")
            a.toolTip = "Saysy isn't allowed to type in \(b) yet."
            a.target = self
            menu.addItem(a)
        }
        menu.addItem(.separator())
        let s = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        s.target = self
        menu.addItem(s)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Saysy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func showSettings() { settings.show() }
    @objc private func allowBlocked() { blockedApp = nil; blockedBid = nil; requestAX() }
    @objc private func stopRecordingMenu() { stopRecording() }

    /// Asked before anything is downloaded for a local model.
    static func localDownloadText(_ m: LocalModel) -> String {
        guard let b = Local.backend else { return "" }
        let engine = b.engineDownload(m)
        return "This downloads two things to your Mac:\n1. The speech model, \(m.title.lowercased()): \(MLX.mb(m.modelBytes)).\n2. The engine that runs it (\(b.name)): \(engine).\n\nAfter that it works offline. You can remove it in Settings."
    }
    func confirmLocalDownload(_ m: LocalModel) -> Bool {
        let a = NSAlert()
        a.messageText = "Download the local model?"
        a.informativeText = Self.localDownloadText(m)
        a.addButton(withTitle: "Download")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    // MARK: Screen recording

    private func startRecording() {
        guard !recorder.isRecording else { hud.show("Already recording. Say “stop” to finish.", for: 2); return }
        guard screenOK else {
            hud.show("Allow Screen Recording for Saysy in System Settings first.", for: 3)
            fixScreen(); return
        }
        recorder.start { [weak self] err in
            guard let self else { return }
            if let err { self.hud.show(err, for: 4); return }
            NSSound(named: "Tink")?.play()
            self.updateIcon()
            self.tickRecording()
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tickRecording() }
            RunLoop.main.add(t, forMode: .common)
            self.recordTimer = t
        }
    }

    private func tickRecording() {
        guard let s = recorder.startedAt else { return }
        let e = Int(Date().timeIntervalSince(s))
        hud.sticky = String(format: "Recording %d:%02d. Say “stop” to finish.", e / 60, e % 60)
    }

    private func stopRecording() {
        guard recorder.isRecording else { return }
        recordTimer?.invalidate(); recordTimer = nil
        hud.sticky = nil
        hud.show("Saving recording…", for: 3)
        recorder.stop()
        updateIcon()
    }

    /// The file goes on the clipboard, so ⌘V in Finder, Mail or a chat attaches it, and Finder shows it.
    private func recordingStopped(_ url: URL?, _ err: String?) {
        recordTimer?.invalidate(); recordTimer = nil
        hud.sticky = nil
        updateIcon()
        guard let url else { hud.show(err ?? "The recording couldn't be saved.", for: 3); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        NSSound(named: "Tink")?.play()
        hud.show("Recording saved. Press ⌘V to paste it.", for: 4)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

if Icons.runCLI() { exit(0) }
if Clip.runSelfTest() { exit(0) }
/// `--render-settings out.png [mlx]`: draws the Settings window to a PNG (for previews).
if let i = CommandLine.arguments.firstIndex(of: "--render-settings"), i + 1 < CommandLine.arguments.count {
    _ = NSApplication.shared
    let m = SettingsModel()
    m.refresh()
    m.preview = true
    if CommandLine.arguments.contains("mlx") { m.engine = .mlx; m.mlxRefresh() }
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    // "fresh": a new user with nothing allowed yet. "ready": everything allowed.
    if CommandLine.arguments.contains("fresh") { m.micOK = false; m.axOK = false; m.claudeOK = false; m.codexOK = false; m.screenOK = false }
    if CommandLine.arguments.contains("ready") { m.micOK = true; m.axOK = true; m.codexOK = true; m.typedApps = ["Claude", "Chrome"] }
    let out = CommandLine.arguments[i + 1]
    print("window \(SettingsWindow.size.width)x\(SettingsWindow.size.height), screen visible \(NSScreen.main?.visibleFrame.size ?? .zero)")
    for t in SettingsTab.allCases {
        let v = NSHostingView(rootView: SettingsView(m: m, tab: t))
        v.frame = NSRect(origin: .zero, size: SettingsWindow.size)
        let w = NSWindow(contentRect: v.frame, styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = v
        w.appearance = NSAppearance(named: CommandLine.arguments.contains("light") ? .aqua : .darkAqua)
        v.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: "-\(t.rawValue).png")))
        }
    }
    exit(0)
}
/// `--render-keep-notice out.png`: draws the "Keep Saysy working" card for review.
if let i = CommandLine.arguments.firstIndex(of: "--render-keep-notice"), i + 1 < CommandLine.arguments.count {
    _ = NSApplication.shared
    let k = KeepNotice()
    if CommandLine.arguments.contains("access") {
        k.show(title: "Give Saysy access to YouTube", body: "So it can type here. Select Saysy, press Choose Apps, and tick YouTube.", button: "Allow…") {}
    } else {
        k.show(title: "Keep Saysy working in Slack?", body: "macOS may only allow it until tomorrow. Select Saysy, press Choose Apps, and tick Slack.", button: "Allow Always…") {}
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    if let w = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible }), let v = w.contentView,
       let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        print("ok")
    }
    exit(0)
}
/// `--dump-menu`: prints the menu bar menu titles, with and without a recently blocked app.
if CommandLine.arguments.contains("--dump-menu") {
    _ = NSApplication.shared
    let d = AppDelegate(); let menu = NSMenu()
    d.menuNeedsUpdate(menu); print("normal: " + menu.items.map { $0.isSeparatorItem ? "|" : $0.title }.joined(separator: " / "))
    d.blockedApp = "Slack"; d.blockedBid = "com.tinyspeck.slackmacgap"; d.blockedAt = Date()
    d.menuNeedsUpdate(menu); print("blocked: " + menu.items.map { $0.isSeparatorItem ? "|" : $0.title }.joined(separator: " / "))
    d.blockedAt = Date().addingTimeInterval(-700)
    d.menuNeedsUpdate(menu); print("after 10 min: " + menu.items.map { $0.isSeparatorItem ? "|" : $0.title }.joined(separator: " / "))
    exit(0)
}
/// `--test-postpid <pid> <text>`: posts the text as keystrokes to one app only (no window of Saysy's,
/// no clipboard) and prints whether macOS allows it and whether the clipboard changed.
if let i = CommandLine.arguments.firstIndex(of: "--test-postpid"), i + 2 < CommandLine.arguments.count, let pid = pid_t(CommandLine.arguments[i + 1]) {
    _ = NSApplication.shared
    let app = AXUIElementCreateApplication(pid)
    var v: CFTypeRef?
    let e = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &v)
    let before = NSPasteboard.general.changeCount
    Paster.postText(CommandLine.arguments[i + 2], pid: pid)
    print("trusted=\(AXIsProcessTrusted()) postEvents=\(CGPreflightPostEventAccess()) axOnTarget=\(e.rawValue) clipboard \(before) -> \(NSPasteboard.general.changeCount)")
    fflush(stdout)
    exit(0)
}
/// `--test-live clip.wav`: streams a 16 kHz mono WAV to Claude in real time (no window, no typing) and prints
/// when each piece of text would be typed, and how far behind the speech it is.
if let i = CommandLine.arguments.firstIndex(of: "--test-live"), i + 1 < CommandLine.arguments.count {
    setvbuf(stdout, nil, _IOLBF, 0)
    let pcm = (try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[i + 1])))?.dropFirst(44) ?? Data()
    let dur = Double(pcm.count) / 32000
    guard let tok = Creds.claudeToken() else { print("no Claude login"); exit(1) }
    let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let t0 = Date()
    var typed = "", total = 0.0, n = 0, first: Double?
    var fullText = ""
    let done = DispatchSemaphore(value: 0)
    let c = ClaudeSession(token: tok, lang: .en, onText: { t, f in if f { fullText = t; typed += t; print(String(format: "%5.2fs  final (whole) %d chars", Date().timeIntervalSince(t0), t.count)); done.signal() } },
                          onError: { m in print("error: \(m)") })
    c.onLive = { t, f in
        let at = Date().timeIntervalSince(t0)
        typed += t
        if first == nil { first = at }
        if !f { n += 1 }
        print(String(format: "%5.2fs  %@ +%d chars", at, f ? "final" : "live ", t.count))
        if f { done.signal() }
    }
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1600)!
    var off = pcm.startIndex
    while off < pcm.endIndex {
        let end = min(off + 3200, pcm.endIndex)
        c.feed(Data(pcm[off..<end]), buf)
        off = end
        Thread.sleep(forTimeInterval: 0.1)
    }
    Thread.sleep(forTimeInterval: 0.9)   // Saysy's silence limit
    let stopAt = Date().timeIntervalSince(t0)
    c.finish()
    _ = done.wait(timeout: .now() + 8)
    let endAt = Date().timeIntervalSince(t0)
    _ = total
    print(String(format: "speech %.1fs. first words typed at %.2fs. %d live pieces. last words typed %.2fs after you stop talking.", dur, first ?? -1, n, endAt - stopAt + 0.9))
    print("text: " + (typed.isEmpty ? fullText : typed))
    exit(0)
}
/// `--test-codex clip.wav`: sends a 16 kHz mono WAV through the Codex path in segments of at most 10 s, as the
/// app does for long speech, and prints how long each answer took. No window, no typing.
if let i = CommandLine.arguments.firstIndex(of: "--test-codex"), i + 1 < CommandLine.arguments.count {
    setvbuf(stdout, nil, _IOLBF, 0)
    let pcm = (try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[i + 1])))?.dropFirst(44) ?? Data()
    guard let a = Creds.codexAuth() else { print("no Codex login"); exit(1) }
    let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1600)!
    var off = pcm.startIndex, all = ""
    while off < pcm.endIndex {
        let end = min(off + 320000, pcm.endIndex)   // 10 s
        let done = DispatchSemaphore(value: 0)
        var got = ""
        let c = CodexSession(auth: a, lang: .en, onText: { t, f in if f { got = t; done.signal() } }, onError: { m in print("error: \(m)"); done.signal() })
        c.feed(Data(pcm[off..<end]), buf)
        let t0 = Date()
        c.finish()
        _ = done.wait(timeout: .now() + 30)
        print(String(format: "segment %.1fs of audio: text %.2fs after it ended", Double(end - off) / 32000, Date().timeIntervalSince(t0)))
        all += got + " "
        off = end
    }
    print("text: " + all)
    exit(0)
}
/// `--check-settings-titles`: opens Settings, selects each tab, prints the window title for each.
if CommandLine.arguments.contains("--check-settings-titles") {
    _ = NSApplication.shared
    let sw = SettingsWindow()
    sw.model.preview = true
    sw.show()
    var ok = true
    if let w = NSApp.windows.first(where: { $0.contentViewController is NSTabViewController }),
       let tabs = w.contentViewController as? NSTabViewController {
        for (i, t) in SettingsTab.allCases.enumerated() {
            tabs.selectedTabViewItemIndex = i
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            print("\(t.title): \(w.title)")
            if w.title != t.title { ok = false }
        }
    } else { ok = false; print("no settings window") }
    print(ok ? "ALL PASS" : "FAILED")
    exit(0)
}
/// `--local-backend`: prints which local backend this build has ("none" hides the option in Settings).
if CommandLine.arguments.contains("--local-backend") { print(Local.backend?.name ?? "none"); exit(0) }

/// `--test-local-flow en.wav hi.wav`: drives the local model the way Settings does, from a clean start,
/// through cancel, a failed download, a failed engine install, retry, transcription, switching engines,
/// and remove. Uses this Mac's real folders. Restores your engine choice at the end.
if let i = CommandLine.arguments.firstIndex(of: "--test-local-flow"), i + 2 < CommandLine.arguments.count {
    _ = NSApplication.shared
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let b = Local.backend else { print("no local backend"); exit(1) }
    let x = MLX.shared
    let savedEngine = Settings.engine, savedModel = Settings.localModel
    let enWav = CommandLine.arguments[i + 1], hiWav = CommandLine.arguments[i + 2]
    func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    var allOK = true
    func step(_ name: String, _ ok: Bool, _ detail: String = "") {
        allOK = allOK && ok
        print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : ": " + detail)")
    }
    func serverPID() -> Int32? {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); p.arguments = ["-f", "Saysy/mlx/server.py"]
        let o = Pipe(); p.standardOutput = o; try? p.run(); p.waitUntilExit()
        return Int32(String(data: o.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.split(separator: "\n").first ?? "")
    }
    func rssMB(_ pid: Int32) -> Int {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-o", "rss=", "-p", String(pid)]
        let o = Pipe(); p.standardOutput = o; try? p.run(); p.waitUntilExit()
        return (Int(String(data: o.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0) / 1024
    }
    func transcribe(_ lang: String, _ path: String) -> (String, Double) {
        guard let (port, token) = b.endpoint(wait: 60), let wav = FileManager.default.contents(atPath: path) else { return ("(no server)", 0) }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/transcribe")!)
        req.httpMethod = "POST"; req.timeoutInterval = 120
        req.setValue(token, forHTTPHeaderField: "X-Saysy-Token"); req.setValue(lang, forHTTPHeaderField: "X-Language")
        req.httpBody = wav
        var text = "(no answer)"; var done = false; let t = Date()
        URLSession.shared.dataTask(with: req) { d, _, _ in
            text = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["text"] as? String ?? "(bad answer)"; done = true
        }.resume()
        while !done { spin(0.02) }
        return (text, Date().timeIntervalSince(t))
    }
    func waitInstall() -> [String] {
        var seen: [String] = []
        spin(0.3)
        while x.installing { if let last = seen.last, last == x.progress {} else { seen.append(x.progress) }; spin(0.25) }
        return seen
    }

    // 1. Fresh start
    b.stopServer()
    try? FileManager.default.removeItem(at: x.dir)
    Settings.engine = .claude; Settings.localModel = .whisper
    let m = SettingsModel()
    var asked: [String] = []
    var answer = false
    m.confirm = { model in asked.append(AppDelegate.localDownloadText(model)); return answer }
    step("1 fresh start, nothing installed", !FileManager.default.fileExists(atPath: x.dir.path) && !b.ready(.whisper))

    // 2. Choose Local, then Cancel on the sheet
    m.engine = .mlx; spin(0.3)
    step("2 cancel keeps the previous engine and downloads nothing",
         m.engine == .claude && Settings.engine == .claude && !FileManager.default.fileExists(atPath: x.dir.path) && asked.count == 1)
    step("3 the sheet lists model then engine, with sizes", asked.first.map { $0.contains("1. The speech model, multilingual (recommended): 463 MB") && $0.contains("2. The engine that runs it (MLX): about 0.2 GB") } ?? false,
         asked.first?.replacingOccurrences(of: "\n", with: " / ") ?? "")

    // 3. Download fails (model step): bad server address
    setenv("SAYSY_HF_BASE", "http://127.0.0.1:9", 1)
    answer = true
    m.engine = .mlx
    _ = waitInstall()
    step("4 model download error shows a clear message, nothing marked ready",
         x.progress.hasPrefix("Couldn't download the model") && !b.ready(.whisper) && !x.modelReady(.whisper) && !x.engineReady(.whisper), x.progress)
    unsetenv("SAYSY_HF_BASE")

    // 4. Model downloads, engine install fails: bad package index
    setenv("UV_INDEX_URL", "http://127.0.0.1:9/simple", 1); setenv("PIP_INDEX_URL", "http://127.0.0.1:9/simple", 1)
    setenv("UV_NO_CACHE", "1", 1)
    let t0 = Date()
    m.downloadLocal()
    let seen1 = waitInstall()
    step("5 model downloads first, with progress", seen1.contains { $0.hasPrefix("Step 1 of 2: downloading the model,") } && x.modelReady(.whisper),
         String(format: "%.0f s", Date().timeIntervalSince(t0)))
    step("6 engine error shows a clear message, engine not marked ready",
         x.progress.hasPrefix("Couldn't install the engine") && !x.engineReady(.whisper) && !b.ready(.whisper), x.progress)
    unsetenv("UV_INDEX_URL"); unsetenv("PIP_INDEX_URL"); unsetenv("UV_NO_CACHE")

    // 5. Retry: only the engine is fetched
    let t1 = Date()
    m.downloadLocal()
    let seen2 = waitInstall()
    step("7 retry installs the engine without downloading the model again",
         b.ready(.whisper) && seen2.contains { $0.hasPrefix("Step 2 of 2") } && x.progress.isEmpty,
         String(format: "%.0f s", Date().timeIntervalSince(t1)))

    // 6. Server starts by itself, English and Hindi
    let t2 = Date()
    _ = b.endpoint(wait: 60)
    step("8 server starts after install", serverPID() != nil, String(format: "ready in %.1f s", Date().timeIntervalSince(t2)))
    for (lang, path) in [("en", enWav), ("en", enWav), ("hi", hiWav)] {
        let (text, sec) = transcribe(lang, path)
        let audio = Double(((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 44) - 44) / 32000
        step("9 transcribe \(lang)", !text.hasPrefix("("), String(format: "%.1f s of audio in %.2f s: %@", audio, sec, text))
    }
    if let pid = serverPID() { print("      server memory (RSS): \(rssMB(pid)) MB") }
    print("      disk: model \(MLX.mb(MLX.size(x.modelDir(.whisper)))), engine \(MLX.mb(MLX.size(x.dir.appendingPathComponent("venv")))), total \(MLX.mb(x.diskUse))")

    // 7. Switch away: server stops. Switch back: starts, no download, no sheet.
    m.engine = .codex; spin(1)
    step("10 switching to another engine stops the server", serverPID() == nil)
    let askedBefore = asked.count
    let t3 = Date()
    m.engine = .mlx; spin(0.3)
    _ = b.endpoint(wait: 60)
    step("11 switching back starts it again, no sheet, no download",
         serverPID() != nil && asked.count == askedBefore && !x.installing, String(format: "ready in %.1f s", Date().timeIntervalSince(t3)))
    let (again, sec2) = transcribe("en", enWav)
    step("12 transcribes after switching back", !again.hasPrefix("("), String(format: "%.2f s", sec2))

    // 8. Pick High accuracy English, cancel: stays on Multilingual, nothing downloaded
    answer = false
    m.localModel = .parakeet; spin(0.3)
    step("13 cancel on English model keeps Multilingual, downloads nothing",
         m.localModel == .whisper && Settings.localModel == .whisper && !FileManager.default.fileExists(atPath: x.modelDir(.parakeet).path))
    step("14 English model sheet shows its size, and only a small engine add-on",
         asked.last.map { $0.contains("high accuracy english: 2508 MB") && $0.contains("a small add-on, under 0.1 GB") } ?? false,
         asked.last?.replacingOccurrences(of: "\n", with: " / ") ?? "")

    // 9. Remove: files gone, back to Claude, server stopped
    m.removeLocal(); spin(1)
    step("15 remove deletes everything and goes back to Claude",
         !FileManager.default.fileExists(atPath: x.dir.path) && m.engine == .claude && Settings.engine == .claude && serverPID() == nil)

    Settings.engine = savedEngine == .mlx ? .claude : savedEngine
    Settings.localModel = savedModel
    print(allOK ? "ALL PASS" : "SOME FAILED")
    exit(allOK ? 0 : 1)
}

/// `--test-typing`: opens a small window with a text field and types English and Hindi into it with the
/// same keystroke code Saysy uses, then checks the text arrived and the clipboard never changed.
if CommandLine.arguments.contains("--test-typing") {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    setvbuf(stdout, nil, _IOLBF, 0)
    let canPost = CGPreflightPostEventAccess()
    print("can post keystrokes from here: \(canPost)\(canPost ? "" : " (so each keystroke is handed to the window directly, as macOS would deliver it)")")
    let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 520, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    w.title = "Saysy typing test"
    let tv = NSTextView(frame: w.contentView!.bounds)
    w.contentView!.addSubview(tv)
    w.makeKeyAndOrderFront(nil)
    w.makeFirstResponder(tv)
    app.activate(ignoringOtherApps: true)
    func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    spin(1)
    if !canPost { Paster.testSink = { e in if let ev = NSEvent(cgEvent: e) { w.sendEvent(ev) } } }
    let before = NSPasteboard.general.changeCount
    let samples = ["Hi team, the build is ready. ", "नमस्ते, कल की मीटिंग शाम पाँच बजे है। ", "Done 👍 "]
    var ok = true
    for t in samples {
        var done = false
        Paster.type(t, toPID: getpid()) { done = true }
        while !done { spin(0.02) }
        spin(0.4)
    }
    let got = tv.string
    let want = samples.joined()
    ok = got == want
    print("\(ok ? "PASS" : "FAIL")  typed text arrived exactly (\(want.count) characters)")
    if !ok { print("      want: \(want)\n      got:  \(got)") }
    let clipOK = NSPasteboard.general.changeCount == before
    print("\(clipOK ? "PASS" : "FAIL")  clipboard untouched (changeCount \(before) -> \(NSPasteboard.general.changeCount))")
    print(ok && clipOK ? "ALL PASS" : "SOME FAILED")
    exit(ok && clipOK ? 0 : 1)
}
/// `--selftest-live`: live typing of settled words and in-order delivery of phrases. No window, no network.
if CommandLine.arguments.contains("--selftest-live") {
    setvbuf(stdout, nil, _IOLBF, 0)
    var ok = true
    func step(_ name: String, _ pass: Bool, _ got: String = "") { ok = ok && pass; print((pass ? "PASS " : "FAIL ") + name + (got.isEmpty ? "" : ": " + got)) }
    let p = StablePrefix()
    step("short command is held back", p.partial("Screenshot", engine: "test") == nil)
    _ = p.partial("this is a live", engine: "test")
    let a = p.partial("this is a live typing test", engine: "test") ?? "nil"
    step("settled words go out, last word held", a == "this is a live", a)
    let b = p.partial("this is a live typing test of Apple", engine: "test") ?? "nil"
    step("words only go out once two updates agree", b == " typing test", b)
    let f = p.final("this is a live typing test of Apple speech.") ?? "nil"
    step("the rest comes at the end", f == " of Apple speech. ", f)
    step("next phrase starts fresh", p.final("hello") == nil)
    // A word the service revises after it was typed never leaves half a word ("withth") behind.
    _ = p.partial("I connected with", engine: "test")
    var out = p.partial("I connected with Claude", engine: "test") ?? ""
    out += p.partial("I connected within Claude and", engine: "test") ?? ""
    out += p.partial("I connected within Claude and it typed", engine: "test") ?? ""
    out += p.final("I connected with Claude and it typed.") ?? ""
    step("revised word leaves no fragments", !out.contains("withth") && out.split(separator: " ").count == 7 && out.hasSuffix("it typed. "), out)
    // "say see" merged into "Saysy" after it was typed: nothing doubled or lost.
    _ = p.partial("I am using say see", engine: "test")
    var m = p.partial("I am using say see and it", engine: "test") ?? ""
    m += p.partial("I am using Saysy and it works", engine: "test") ?? ""
    m += p.partial("I am using Saysy and it works well", engine: "test") ?? ""
    m += p.final("I am using Saysy and it works well.") ?? ""
    step("merged word: nothing doubled or lost", m.components(separatedBy: " and ").count == 2 && m.hasSuffix("works well. "), m)
    // Words go out as you speak, with no wait for 3 words.
    let q = StablePrefix()
    _ = q.partial("I connected", engine: "test")
    let early = q.partial("I connected with", engine: "test") ?? "nil"
    step("no wait for 3 words", early == "I connected", early)
    // A phrase that could be a command is held until it can't be one any more.
    let c = StablePrefix()
    _ = c.partial("take a", engine: "test")
    step("command start is held", c.partial("take a screenshot", engine: "test") == nil)
    step("held command goes to the command check at the end", c.final("Take a screenshot.") == nil)
    _ = c.partial("take a screenshot", engine: "test")
    let longer = c.partial("take a screenshot of this", engine: "test") ?? "nil"
    step("words that are not a command are typed", longer == "take a screenshot", longer)
    step("text box focused: command is typed as text", AppDelegate.command(for: "Take a screenshot.", field: true, recording: false) == nil)
    step("no text box: command runs", AppDelegate.command(for: "Take a screenshot.", field: false, recording: false) == .screenshot)
    step("app won't say: command runs", AppDelegate.command(for: "screen record", field: nil, recording: false) == .record)
    step("sentence with command words is text", AppDelegate.command(for: "take a screenshot of this page", field: false, recording: false) == nil)
    step("stop always ends a recording", AppDelegate.command(for: "Stop.", field: true, recording: true) == .stopRecording)
    // In a text box only "new line" is held; it presses Return when said on its own.
    let tb = StablePrefix(); tb.fieldFocused = true
    _ = tb.partial("take a", engine: "test")
    let shot = tb.partial("take a screenshot", engine: "test") ?? "nil"
    step("text box: command words are typed with no hold", shot == "take a", shot)
    _ = tb.final("take a screenshot of this")
    let nl = StablePrefix(); nl.fieldFocused = true
    _ = nl.partial("new", engine: "test")
    step("text box: lone new line is held", nl.partial("new line", engine: "test") == nil)
    step("text box: lone new line types nothing live", nl.final("New line.") == nil)
    step("text box: lone new line presses Return", AppDelegate.command(for: "New line.", field: true, recording: false) == .newline)
    step("text box: next line presses Return", AppDelegate.command(for: "next line", field: true, recording: false) == .newline)
    let put = StablePrefix(); put.fieldFocused = true
    _ = put.partial("put this on", engine: "test")
    let putOut = put.partial("put this on a", engine: "test") ?? "nil"
    step("text box: new line inside a sentence is typed", putOut == "put this on" && AppDelegate.command(for: "Put this on a new line.", field: true, recording: false) == nil, putOut)
    step("text box: screen record is typed", AppDelegate.command(for: "Screen record.", field: true, recording: false) == nil)
    step("no text box: new line still runs", AppDelegate.command(for: "New line.", field: false, recording: false) == .newline)
    var order: [Int] = []
    let done = DispatchSemaphore(value: 0)
    let t0 = InOrder.ticket(), t1 = InOrder.ticket(), t2 = InOrder.ticket()
    InOrder.done(t2) { order.append(2); done.signal() }
    InOrder.done(t0) { order.append(0) }
    InOrder.done(t1) { order.append(1) }
    _ = done.wait(timeout: .now() + 2)
    step("phrases are typed in order", order == [0, 1, 2], "\(order)")
    print(ok ? "ALL PASS" : "SOME FAILED")
    exit(ok ? 0 : 1)
}
if CommandLine.arguments.contains("--selftest-commands") {
    // (utterance, recording?) -> expected action
    let cases: [(String, Bool, String)] = [
        ("Screenshot.", false, "screenshot"), ("Take a screenshot.", false, "screenshot"), ("स्क्रीनशॉट", false, "screenshot"),
        ("I took a screenshot of the bug yesterday.", false, "text"), ("Screen record.", false, "record"),
        ("Start screen recording", false, "record"), ("Let me screen record this for you.", false, "text"),
        ("Stop.", true, "stop"), ("Stop recording.", true, "stop"), ("Stop.", false, "text"),
        ("Please stop recording the meeting notes here.", true, "text"), ("New line.", false, "newline"),
        ("Stop listening.", false, "pause"), ("We should stop listening to that advice.", false, "text"),
    ]
    var ok = true
    for (u, rec, want) in cases {
        let n = AppDelegate.normalize(u)
        let got = AppDelegate.shotCommands.contains(n) ? "screenshot" : AppDelegate.recordCommands.contains(n) ? "record"
            : (rec && AppDelegate.stopCommands.contains(n)) ? "stop" : AppDelegate.pauseCommands.contains(n) ? "pause"
            : AppDelegate.newlineCommands.contains(n) ? "newline" : "text"
        ok = ok && got == want
        print("\(got == want ? "PASS" : "FAIL")  \(u) [recording=\(rec)] -> \(got)")
    }
    print(ok ? "ALL PASS" : "SOME FAILED")
    exit(ok ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
