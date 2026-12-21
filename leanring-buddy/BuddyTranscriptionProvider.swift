//
//  BuddyTranscriptionProvider.swift
//  leanring-buddy
//
//  Shared protocol surface for voice transcription backends.
//

import AVFoundation
import Foundation

protocol BuddyStreamingTranscriptionSession: AnyObject {
    var finalTranscriptFallbackDelaySeconds: TimeInterval { get }
    /// The engine reports pauses itself (onPause); jevdrive then plans at each one.
    var marksPauses: Bool { get }
    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer)
    func requestFinalTranscript()
    func cancel()
}

protocol BuddyTranscriptionProvider {
    var displayName: String { get }
    var requiresSpeechRecognitionPermission: Bool { get }
    var isConfigured: Bool { get }
    var unavailableExplanation: String? { get }

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession

    /// With `onPause`: called with the transcript so far when the engine hears the user pause (key held).
    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onPause: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession
}

extension BuddyStreamingTranscriptionSession {
    var marksPauses: Bool { false }
}

extension BuddyTranscriptionProvider {
    /// Engines that don't report pauses: jevdrive notices them when the text stops changing.
    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onPause: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession {
        try await startStreamingSession(keyterms: keyterms, onTranscriptUpdate: onTranscriptUpdate,
                                        onFinalTranscriptReady: onFinalTranscriptReady, onError: onError)
    }
}

enum BuddyTranscriptionProviderFactory {
    private enum PreferredProvider: String {
        case appleSpeech = "apple"
        case hex = "hex"
        case openAI = "openai"
    }

    static func makeDefaultProvider() -> any BuddyTranscriptionProvider {
        let provider = resolveProvider()
        print("🎙️ Transcription: using \(provider.displayName)")
        return provider
    }

    /// Apple Speech unless the user chose another (`defaults write <bundle id> VoiceTranscriptionProvider
    /// hex|openai`); a choice that can't work here falls back to Apple Speech.
    private static func resolveProvider() -> any BuddyTranscriptionProvider {
        let preferredProviderRawValue = (UserDefaults.standard.string(forKey: "VoiceTranscriptionProvider")
            ?? AppBundleConfiguration.stringValue(forKey: "VoiceTranscriptionProvider"))?
            .lowercased()
        switch preferredProviderRawValue.flatMap(PreferredProvider.init(rawValue:)) {
        case .hex:
            // Checked again at each hold: Apple Speech is used while Hex isn't running.
            return HexTranscriptionProvider()
        case .openAI:
            let openAIProvider = OpenAITranscriptionProvider()
            if openAIProvider.isConfigured { return openAIProvider }
            print("⚠️ Transcription: OpenAI chosen but \(OpenAITranscriptionProvider.apiKeyFileURL.path) has no key; using Apple Speech")
            return AppleSpeechTranscriptionProvider()
        case .appleSpeech, nil:
            return AppleSpeechTranscriptionProvider()
        }
    }
}
