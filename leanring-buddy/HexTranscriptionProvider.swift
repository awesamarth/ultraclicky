//
//  HexTranscriptionProvider.swift
//  leanring-buddy
//
//  Optional on-device transcription through Hex (github.com/anomalyco/hex), if it is installed and running:
//  its local API's live streams (docs/streams.md) transcribe our microphone audio on the model Hex has
//  loaded for dictation. Hex cuts the audio at pauses and sends each finished piece ("segment"), which we
//  pass on as a pause mark, so jevdrive plans right then instead of waiting for the text to stop changing
//  (Hex's partial text comes about once a second). Partial text needs a streaming model (Parakeet,
//  Nemotron); others still work, with text only at pauses.
//  Choose it with: defaults write <bundle id> VoiceTranscriptionProvider hex
//  If Hex isn't running or is busy, Apple Speech is used for that hold.
//

import AVFoundation
import Foundation

final class HexTranscriptionProvider: BuddyTranscriptionProvider {
    let displayName = "Hex"
    let requiresSpeechRecognitionPermission = false
    let unavailableExplanation: String? = nil
    private let fallback = AppleSpeechTranscriptionProvider()

    var isConfigured: Bool { Self.discovery() != nil }

    struct Discovery { let base: URL; let token: String }

    static func discovery() -> Discovery? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/hex/local-api.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = json["port"] as? Int, let token = json["token"] as? String,
              let base = URL(string: "http://127.0.0.1:\(port)") else { return nil }
        return Discovery(base: base, token: token)
    }

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession {
        try await startStreamingSession(keyterms: keyterms, onTranscriptUpdate: onTranscriptUpdate, onPause: { _ in },
                                        onFinalTranscriptReady: onFinalTranscriptReady, onError: onError)
    }

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onPause: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession {
        if let hex = Self.discovery(), let session = await HexStreamSession.open(hex, onTranscriptUpdate: onTranscriptUpdate, onPause: onPause,
                                                                                    onFinalTranscriptReady: onFinalTranscriptReady, onError: onError) {
            return session
        }
        print("⚠️ Hex isn't available; using Apple Speech for this hold")
        return try await fallback.startStreamingSession(keyterms: keyterms, onTranscriptUpdate: onTranscriptUpdate,
                                                        onFinalTranscriptReady: onFinalTranscriptReady, onError: onError)
    }
}

private final class HexStreamSession: NSObject, BuddyStreamingTranscriptionSession, URLSessionDataDelegate, @unchecked Sendable {
    let finalTranscriptFallbackDelaySeconds: TimeInterval = 2.0
    let marksPauses = true

    private let hex: HexTranscriptionProvider.Discovery
    private let id: Int
    private let ownerToken: String
    private let onTranscriptUpdate: (String) -> Void
    private let onPause: (String) -> Void
    private let onFinalTranscriptReady: (String) -> Void
    private let onError: (Error) -> Void
    /// Audio requests go out one after another, in order.
    private let sendQueue = DispatchQueue(label: "clicky.hex.audio")
    private let lock = NSLock()
    private var segments: [String] = []
    private var finishing = false
    private var delivered = false
    private var events: URLSession?
    private var buffer = Data()
    private var pendingAudio = Data()

    static func open(
        _ hex: HexTranscriptionProvider.Discovery,
        onTranscriptUpdate: @escaping (String) -> Void,
        onPause: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async -> HexStreamSession? {
        let body = try! JSONSerialization.data(withJSONObject: ["sampleFormat": "f32le", "sampleRate": 16000])
        var request = URLRequest(url: hex.base.appendingPathComponent("streams"))
        request.httpMethod = "POST"
        request.timeoutInterval = 2
        request.setValue("Bearer \(hex.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 201,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? Int, let ownerToken = json["ownerToken"] as? String else { return nil }
        let session = HexStreamSession(hex: hex, id: id, ownerToken: ownerToken, onTranscriptUpdate: onTranscriptUpdate,
                                       onPause: onPause, onFinalTranscriptReady: onFinalTranscriptReady, onError: onError)
        session.listen()
        return session
    }

    private init(hex: HexTranscriptionProvider.Discovery, id: Int, ownerToken: String,
                 onTranscriptUpdate: @escaping (String) -> Void, onPause: @escaping (String) -> Void,
                 onFinalTranscriptReady: @escaping (String) -> Void, onError: @escaping (Error) -> Void) {
        self.hex = hex
        self.id = id
        self.ownerToken = ownerToken
        self.onTranscriptUpdate = onTranscriptUpdate
        self.onPause = onPause
        self.onFinalTranscriptReady = onFinalTranscriptReady
        self.onError = onError
    }

    private func request(_ path: String, method: String = "POST", body: Data? = nil, type: String? = nil) -> URLRequest {
        var r = URLRequest(url: hex.base.appendingPathComponent("streams/\(id)/\(path)"))
        r.httpMethod = method
        r.setValue("Bearer \(hex.token)", forHTTPHeaderField: "Authorization")
        r.setValue(ownerToken, forHTTPHeaderField: "X-Hex-Stream-Token")
        if let type { r.setValue(type, forHTTPHeaderField: "Content-Type") }
        r.httpBody = body ?? Data()
        return r
    }

    // MARK: events (server-sent)

    private func listen() {
        var r = request("events", method: "GET")
        r.httpBody = nil
        r.timeoutInterval = 300
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        events = session
        session.dataTask(with: r).resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard line.hasPrefix("data:"),
                  let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            handle(type, event)
        }
    }

    private func handle(_ type: String, _ event: [String: Any]) {
        lock.lock()
        switch type {
        case "partial":
            let live = ((event["stable"] as? String) ?? "") + ((event["tentative"] as? String) ?? "")
            let text = Self.join(segments + [live])
            lock.unlock()
            if !live.trimmingCharacters(in: .whitespaces).isEmpty { onTranscriptUpdate(text) }
        case "segment":
            if let piece = event["text"] as? String, !piece.isEmpty { segments.append(piece) }
            let text = Self.join(segments)
            let ending = finishing
            lock.unlock()
            onTranscriptUpdate(text)
            // A piece cut at a pause while the key is held: the user paused.
            if !ending { onPause(text) }
        case "final":
            let text = (event["text"] as? String) ?? Self.join(segments)
            lock.unlock()
            deliver(text)
        case "error", "cancelled":
            let text = Self.join(segments)
            let ending = finishing
            lock.unlock()
            if ending && !text.isEmpty { deliver(text) }
            else if type == "error" { onError(NSError(domain: "Hex", code: 1, userInfo: [NSLocalizedDescriptionKey: (event["message"] as? String) ?? "Hex stopped transcribing."])) }
        default:
            lock.unlock()
        }
    }

    private static func join(_ parts: [String]) -> String {
        parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: audio

    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer) {
        // The microphone records 16 kHz mono float (MicrophoneCapture), which is what the stream takes.
        guard audioBuffer.format.sampleRate == 16000, audioBuffer.format.commonFormat == .pcmFormatFloat32,
              let samples = audioBuffer.floatChannelData?[0] else { return }
        let data = Data(bytes: samples, count: Int(audioBuffer.frameLength) * 4)
        lock.lock()
        if finishing { lock.unlock(); return }
        pendingAudio.append(data)
        // ~100 ms per request (the docs' typical size; fewer requests than one per capture buffer).
        guard pendingAudio.count >= 6400 else { lock.unlock(); return }
        let chunk = pendingAudio
        pendingAudio = Data()
        lock.unlock()
        send(chunk)
    }

    private func send(_ chunk: Data) {
        let r = request("audio", body: chunk, type: "application/octet-stream")
        sendQueue.async {
            let done = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: r) { _, _, _ in done.signal() }.resume()
            _ = done.wait(timeout: .now() + 2)
        }
    }

    func requestFinalTranscript() {
        lock.lock()
        if finishing { lock.unlock(); return }
        finishing = true
        let rest = pendingAudio
        pendingAudio = Data()
        lock.unlock()
        if !rest.isEmpty { send(rest) }
        let r = request("finish")
        // After the audio already queued; the final arrives as an event (and as this response).
        sendQueue.async { [weak self] in
            URLSession.shared.dataTask(with: r) { data, _, _ in
                guard let self, let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let text = json["text"] as? String else { return }
                self.deliver(text)
            }.resume()
        }
    }

    func cancel() {
        lock.lock(); finishing = true; delivered = true; lock.unlock()
        URLSession.shared.dataTask(with: request("cancel")).resume()
        events?.invalidateAndCancel()
    }

    private func deliver(_ text: String) {
        lock.lock()
        if delivered { lock.unlock(); return }
        delivered = true
        lock.unlock()
        events?.invalidateAndCancel()
        onFinalTranscriptReady(text)
    }
}
