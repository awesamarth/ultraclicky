//
//  JevdriveEngine.swift
//  leanring-buddy
//
//  The hands: runs `jevdrive voice` (https://github.com/awesamarth/jevdrive) as a child process and
//  talks to it in JSON lines over stdin/stdout. Clicky streams the live transcript in; jevdrive plans
//  commands while you talk (any model) and does them (TypeSafe Jev picks each click, Cua Driver acts),
//  sending back an event per command and per click, with where on screen each click lands.
//
//  Stdio rather than a local port, so nothing else on the Mac (no web page) can drive it.
//

import Combine
import Foundation

@MainActor
final class JevdriveEngine: ObservableObject {
    enum State: Equatable {
        case stopped
        case starting
        case ready(brain: String)
        case failed(String)
    }

    @Published private(set) var state: State = .stopped

    /// Every event from the engine, decoded (see `jevdrive voice` for the list).
    var onEvent: (([String: Any]) -> Void)?

    private var process: Process?
    private var stdin: FileHandle?
    private var pending = Data()
    private var restarts = 0
    private var stoppedOnPurpose = false
    /// The engine's last error line (not trace), to say why it stopped.
    private var lastErrorLine = ""

    /// The shell command that starts the engine. A login + interactive shell, so the user's PATH
    /// (bun, ~/.bun/bin) is there even though the app was launched from Finder.
    static var command: String {
        UserDefaults.standard.string(forKey: "jevdriveCommand") ?? "jevdrive voice"
    }

    /// How the user is heard, for the engine's model (the choice in the panel when the engine started).
    private static var speechEngineDescription: String {
        switch UserDefaults.standard.string(forKey: "VoiceTranscriptionProvider")?.lowercased() {
        case "hex": return "Hex's speech recognition on this Mac"
        case "openai": return "OpenAI's live transcription"
        default: return "Apple's speech recognition on this Mac"
        }
    }

    func start() {
        guard process == nil else { return }
        stoppedOnPurpose = false
        state = .starting

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lic", "exec \(Self.command)"]
        // Tells the engine's model what it is running in (it answers questions about itself).
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        var environment = ProcessInfo.processInfo.environment
        environment["JEVDRIVE_VOICE_HOST"] = "ultraclicky \(version), an open-source fork of Farza's Clicky (github.com/farzaa/clicky) that lives next to the user's cursor. You hear the user through \(Self.speechEngineDescription); your replies show in a bubble next to the cursor"
        process.environment = environment
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor in self?.consume(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                print("🖐️ jevdrive: \(trimmed)")
                if let line = trimmed.split(separator: "\n").last(where: { !$0.hasPrefix("cua +") }) {
                    Task { @MainActor in self?.lastErrorLine = String(line) }
                }
            }
        }
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in self?.handleExit(status: status) }
        }

        do {
            try process.run()
        } catch {
            state = .failed("couldn't start jevdrive: \(error.localizedDescription)")
            return
        }
        self.process = process
        self.stdin = input.fileHandleForWriting
        print("🖐️ jevdrive: started `\(Self.command)` (pid \(process.processIdentifier))")
    }

    func stop() {
        stoppedOnPurpose = true
        try? stdin?.close()
        process?.terminate()
        process = nil
        stdin = nil
        state = .stopped
    }

    func restart() {
        stop()
        restarts = 0
        start()
    }

    // MARK: - Speech in

    func begin() { send(["type": "begin"]) }
    /// `marks`: the speech engine reports pauses itself; `pause`: it just heard one.
    func partial(_ text: String, pause: Bool = false, marks: Bool = false) {
        var message: [String: Any] = ["type": "partial", "text": text]
        if marks { message["marks"] = true }
        if pause { message["pause"] = true }
        send(message)
    }
    func final(_ text: String?) {
        var message: [String: Any] = ["type": "final"]
        if let text { message["text"] = text }
        send(message)
    }
    func typed(_ text: String) { send(["type": "text", "text": text]) }
    func cancel() { send(["type": "cancel"]) }
    /// Settings messages (BrainSettings): brain_get, models, brain_set, key_set, login.
    func sendSettingsMessage(_ message: [String: Any]) { send(message) }

    private func send(_ message: [String: Any]) {
        if process == nil { start() }
        guard let stdin,
              var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        do {
            try stdin.write(contentsOf: data)
        } catch {
            print("⚠️ jevdrive: write failed: \(error)")
        }
    }

    // MARK: - Events out

    private func consume(_ data: Data) {
        pending.append(data)
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending.subdata(in: pending.startIndex..<newline)
            pending.removeSubrange(pending.startIndex...newline)
            // Shell startup noise is not JSON: skip it.
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = object["type"] as? String else { continue }
            if type == "ready" {
                restarts = 0
                state = .ready(brain: object["brain"] as? String ?? "")
            } else if type == "brain", case .ready = state, let label = object["label"] as? String {
                // The user picked another model in the panel.
                state = .ready(brain: label)
            } else if type == "error", (object["where"] as? String) == "start" {
                state = .failed(object["message"] as? String ?? "jevdrive could not start")
            }
            onEvent?(object)
        }
    }

    private func handleExit(status: Int32) {
        process = nil
        stdin = nil
        guard !stoppedOnPurpose else { return }
        if restarts < 3 {
            restarts += 1
            print("⚠️ jevdrive exited (\(status)); restarting")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.start() }
        } else if case .failed = state {
            // keep the more specific message
        } else {
            let why = lastErrorLine.isEmpty ? "exit \(status)" : lastErrorLine
            state = .failed("jevdrive isn't running (\(why)). Check it in a terminal: jevdrive voice --say \"open calculator\"")
        }
    }
}
