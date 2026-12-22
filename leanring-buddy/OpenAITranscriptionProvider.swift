//
//  OpenAITranscriptionProvider.swift
//  leanring-buddy
//
//  Optional cloud transcription through OpenAI's Realtime transcription (model gpt-live-transcribe,
//  platform.openai.com/docs/guides/realtime-transcription). While the key is held, the microphone audio
//  streams over a WebSocket and the text comes back as it is heard, so jevdrive acts while the user talks.
//  It's billed per minute to the user's own OpenAI account. The key is the OpenAI key saved in the panel's
//  model picker (jevdrive keeps it in the macOS Keychain), else ~/.config/openai/api-key; never in the app.
//  This model doesn't report pauses, so jevdrive notices them when the text stops changing, as with
//  Apple Speech.
//  Choose it with: defaults write <bundle id> VoiceTranscriptionProvider openai
//

import AVFoundation
import Foundation

final class OpenAITranscriptionProvider: BuddyTranscriptionProvider {
    let displayName = "OpenAI"
    let requiresSpeechRecognitionPermission = false

    static let apiKeyFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/openai/api-key")

    var isConfigured: Bool { Self.readAPIKey() != nil }

    var unavailableExplanation: String? {
        isConfigured ? nil : "OpenAI transcription needs your OpenAI API key: save it under Provider › OpenAI API key."
    }

    static func readAPIKey() -> String? {
        if let keychainKey = readKeychainKey() { return keychainKey }
        guard let contents = try? String(contentsOf: apiKeyFileURL, encoding: .utf8) else { return nil }
        let apiKey = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return apiKey.isEmpty ? nil : apiKey
    }

    /// jevdrive saves keys with /usr/bin/security (service "jevdrive"); reading them the same way asks
    /// for nothing, since that tool created them.
    private static func readKeychainKey() -> String? {
        let securityProcess = Process()
        securityProcess.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        securityProcess.arguments = ["find-generic-password", "-s", "jevdrive", "-a", "openai", "-w"]
        let outputPipe = Pipe()
        securityProcess.standardOutput = outputPipe
        securityProcess.standardError = FileHandle.nullDevice
        do { try securityProcess.run() } catch { return nil }
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        securityProcess.waitUntilExit()
        guard securityProcess.terminationStatus == 0 else { return nil }
        let apiKey = String(decoding: outputData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return apiKey.isEmpty ? nil : apiKey
    }

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession {
        guard let apiKey = Self.readAPIKey() else {
            throw NSError(domain: "OpenAITranscription", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: unavailableExplanation ?? "OpenAI transcription isn't set up."])
        }
        let session = OpenAIRealtimeTranscriptionSession(
            apiKey: apiKey,
            keywords: keyterms,
            onTranscriptUpdate: onTranscriptUpdate,
            onFinalTranscriptReady: onFinalTranscriptReady,
            onError: onError
        )
        session.connect()
        return session
    }
}

private final class OpenAIRealtimeTranscriptionSession: NSObject, BuddyStreamingTranscriptionSession,
    URLSessionWebSocketDelegate, @unchecked Sendable {
    /// After release the last audio is committed and OpenAI sends the finished text for the whole hold.
    let finalTranscriptFallbackDelaySeconds: TimeInterval = 2.0

    private static let realtimeTranscriptionURL = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!
    private static let transcriptionModelName = "gpt-live-transcribe"
    /// The format the transcription session is configured for: 24 kHz mono 16-bit PCM.
    private static let outputAudioFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                                         channels: 1, interleaved: true)!
    /// About 100 ms of 24 kHz 16-bit audio per append message.
    private static let audioBytesPerAppendMessage = 4_800

    private let apiKey: String
    private let keywords: [String]
    private let onTranscriptUpdate: (String) -> Void
    private let onFinalTranscriptReady: (String) -> Void
    private let onError: (Error) -> Void

    private let stateLock = NSLock()
    private var urlSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var audioConverter: AVAudioConverter?
    private var audioConverterInputFormat: AVAudioFormat?
    private var pendingConvertedAudio = Data()
    private var hasSentAnyAudio = false
    private var liveTranscriptText = ""
    private var isFinishing = false
    private var hasDeliveredOrCancelled = false
    private var hasReportedError = false

    init(apiKey: String, keywords: [String], onTranscriptUpdate: @escaping (String) -> Void,
         onFinalTranscriptReady: @escaping (String) -> Void, onError: @escaping (Error) -> Void) {
        self.apiKey = apiKey
        self.keywords = keywords
        self.onTranscriptUpdate = onTranscriptUpdate
        self.onFinalTranscriptReady = onFinalTranscriptReady
        self.onError = onError
    }

    // MARK: connection

    func connect() {
        var request = URLRequest(url: Self.realtimeTranscriptionURL)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let urlSession = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        let webSocketTask = urlSession.webSocketTask(with: request)
        stateLock.lock()
        self.urlSession = urlSession
        self.webSocketTask = webSocketTask
        stateLock.unlock()
        webSocketTask.resume()

        // Sent first; the WebSocket task keeps messages in order and holds them until the connection opens.
        var transcriptionSettings: [String: Any] = ["model": Self.transcriptionModelName]
        if !keywords.isEmpty { transcriptionSettings["keywords"] = keywords }
        sendEvent([
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 24_000],
                        "transcription": transcriptionSettings,
                        // gpt-live-transcribe has no voice activity detection: the app commits at release.
                        "turn_detection": NSNull(),
                    ],
                ],
            ],
        ])
        receiveNextMessage()
    }

    private func sendEvent(_ event: [String: Any]) {
        stateLock.lock()
        let webSocketTask = self.webSocketTask
        stateLock.unlock()
        guard let webSocketTask,
              let eventData = try? JSONSerialization.data(withJSONObject: event) else { return }
        webSocketTask.send(.string(String(decoding: eventData, as: UTF8.self))) { [weak self] sendError in
            if let sendError { self?.connectionEnded(sendError) }
        }
    }

    private func receiveNextMessage() {
        stateLock.lock()
        let webSocketTask = self.webSocketTask
        stateLock.unlock()
        webSocketTask?.receive { [weak self] receiveResult in
            guard let self else { return }
            switch receiveResult {
            case .success(.string(let messageText)):
                self.handleServerEvent(messageText)
                self.receiveNextMessage()
            case .success(.data(let messageData)):
                self.handleServerEvent(String(decoding: messageData, as: UTF8.self))
                self.receiveNextMessage()
            case .success:
                self.receiveNextMessage()
            case .failure(let receiveError):
                self.connectionEnded(receiveError)
            }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let closeReason = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        connectionEnded(NSError(domain: "OpenAITranscription", code: closeCode.rawValue, userInfo: [
            NSLocalizedDescriptionKey: "OpenAI closed the transcription connection (\(closeCode.rawValue))\(closeReason.isEmpty ? "" : ": \(closeReason)")",
        ]))
    }

    // MARK: server events

    private func handleServerEvent(_ messageText: String) {
        guard let event = try? JSONSerialization.jsonObject(with: Data(messageText.utf8)) as? [String: Any],
              let eventType = event["type"] as? String else { return }
        switch eventType {
        case "conversation.item.input_audio_transcription.delta":
            guard let deltaText = event["delta"] as? String, !deltaText.isEmpty else { return }
            stateLock.lock()
            liveTranscriptText += deltaText
            let transcriptSoFar = liveTranscriptText.trimmingCharacters(in: .whitespaces)
            stateLock.unlock()
            onTranscriptUpdate(transcriptSoFar)
        case "conversation.item.input_audio_transcription.completed":
            stateLock.lock()
            let finalTranscript = (event["transcript"] as? String) ?? liveTranscriptText
            stateLock.unlock()
            deliver(finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines))
        case "conversation.item.input_audio_transcription.failed", "error":
            let errorDetails = (event["error"] as? [String: Any]) ?? [:]
            let errorMessage = (errorDetails["message"] as? String) ?? "OpenAI couldn't transcribe the audio."
            connectionEnded(NSError(domain: "OpenAITranscription", code: 2,
                                    userInfo: [NSLocalizedDescriptionKey: "OpenAI transcription: \(errorMessage)"]))
        default:
            break
        }
    }

    /// After release, whatever was heard is still the answer; while the key is held, it's an error.
    private func connectionEnded(_ error: Error) {
        stateLock.lock()
        if hasDeliveredOrCancelled { stateLock.unlock(); return }
        if isFinishing {
            let transcriptSoFar = liveTranscriptText
            stateLock.unlock()
            deliver(transcriptSoFar.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        if hasReportedError { stateLock.unlock(); return }
        hasReportedError = true
        stateLock.unlock()
        print("⚠️ OpenAI transcription: \(error.localizedDescription)")
        onError(error)
    }

    // MARK: audio

    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer) {
        stateLock.lock()
        if isFinishing || hasDeliveredOrCancelled { stateLock.unlock(); return }
        guard let convertedAudio = convertToOutputFormat(audioBuffer) else { stateLock.unlock(); return }
        pendingConvertedAudio.append(convertedAudio)
        guard pendingConvertedAudio.count >= Self.audioBytesPerAppendMessage else { stateLock.unlock(); return }
        let audioChunk = pendingConvertedAudio
        pendingConvertedAudio = Data()
        hasSentAnyAudio = true
        stateLock.unlock()
        sendEvent(["type": "input_audio_buffer.append", "audio": audioChunk.base64EncodedString()])
    }

    /// The microphone records 16 kHz mono float (MicrophoneCapture); a debug audio file may be anything.
    /// One converter per input format keeps the resampler's state across buffers. Called with stateLock held.
    private func convertToOutputFormat(_ inputBuffer: AVAudioPCMBuffer) -> Data? {
        if audioConverter == nil || audioConverterInputFormat != inputBuffer.format {
            audioConverter = AVAudioConverter(from: inputBuffer.format, to: Self.outputAudioFormat)
            audioConverterInputFormat = inputBuffer.format
        }
        guard let audioConverter, inputBuffer.frameLength > 0 else { return nil }
        let outputFrameCapacity = AVAudioFrameCount(
            Double(inputBuffer.frameLength) * Self.outputAudioFormat.sampleRate / inputBuffer.format.sampleRate
        ) + 64
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: Self.outputAudioFormat,
                                                  frameCapacity: outputFrameCapacity) else { return nil }
        var hasSuppliedInputBuffer = false
        var conversionError: NSError?
        audioConverter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
            if hasSuppliedInputBuffer {
                inputStatus.pointee = .noDataNow
                return nil
            }
            hasSuppliedInputBuffer = true
            inputStatus.pointee = .haveData
            return inputBuffer
        }
        guard conversionError == nil, outputBuffer.frameLength > 0,
              let outputSamples = outputBuffer.int16ChannelData?[0] else { return nil }
        return Data(bytes: outputSamples, count: Int(outputBuffer.frameLength) * 2)
    }

    // MARK: finishing

    func requestFinalTranscript() {
        stateLock.lock()
        if isFinishing || hasDeliveredOrCancelled { stateLock.unlock(); return }
        isFinishing = true
        let remainingAudio = pendingConvertedAudio
        pendingConvertedAudio = Data()
        let hasAnyAudio = hasSentAnyAudio || !remainingAudio.isEmpty
        let transcriptSoFar = liveTranscriptText
        stateLock.unlock()
        guard hasAnyAudio else {
            deliver(transcriptSoFar.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        if !remainingAudio.isEmpty {
            sendEvent(["type": "input_audio_buffer.append", "audio": remainingAudio.base64EncodedString()])
        }
        // The finished text for the whole hold arrives as ...transcription.completed.
        sendEvent(["type": "input_audio_buffer.commit"])
    }

    func cancel() {
        stateLock.lock()
        hasDeliveredOrCancelled = true
        stateLock.unlock()
        closeConnection()
    }

    private func deliver(_ finalTranscript: String) {
        stateLock.lock()
        if hasDeliveredOrCancelled { stateLock.unlock(); return }
        hasDeliveredOrCancelled = true
        stateLock.unlock()
        closeConnection()
        onFinalTranscriptReady(finalTranscript)
    }

    private func closeConnection() {
        stateLock.lock()
        let webSocketTask = self.webSocketTask
        let urlSession = self.urlSession
        self.webSocketTask = nil
        self.urlSession = nil
        stateLock.unlock()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        urlSession?.invalidateAndCancel()
    }
}
