//
//  BrainSettings.swift
//  leanring-buddy
//
//  The panel's model picker. jevdrive owns the settings (they're shared with its command line): this asks
//  the running `jevdrive voice` for the brain in use, each provider's model list (fetched from the
//  provider once per start), saves keys (jevdrive puts them in the macOS Keychain) and switches the brain.
//  Messages: brain_get, models, brain_set, key_set, login (jevdrive's docs/voice.md).
//

import Combine
import Foundation

@MainActor
final class BrainSettings: ObservableObject {
    enum Kind: String, CaseIterable, Identifiable {
        case chatgpt, openai, anthropic, openrouter, custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .chatgpt: return "ChatGPT plan"
            case .openai: return "OpenAI API key"
            case .anthropic: return "Anthropic API key"
            case .openrouter: return "OpenRouter API key"
            case .custom: return "Your server"
            }
        }

        /// Kinds that run on an API key the user pastes (custom: optional).
        var usesKey: Bool { self != .chatgpt }
        var keyIsOptional: Bool { self == .custom }
        /// The provider lists its models only for a key (OpenRouter's list is public).
        var listNeedsKey: Bool { self == .openai || self == .anthropic }
    }

    struct ModelChoice: Identifiable, Hashable {
        let id: String
        let name: String
        /// The model can look at screenshots (questions about the screen, drawn apps).
        let canSee: Bool
    }

    /// The brain jevdrive is using now.
    @Published private(set) var kindInUse: Kind = .chatgpt
    @Published private(set) var modelInUse: String?
    @Published private(set) var labelInUse = ""
    /// The kind shown in the picker (the user may be looking at another before choosing a model).
    @Published var shownKind: Kind = .chatgpt
    @Published private(set) var modelsByKind: [Kind: [ModelChoice]] = [:]
    @Published private(set) var modelErrorsByKind: [Kind: String] = [:]
    @Published private(set) var kindsLoadingModels: Set<Kind> = []
    @Published private(set) var kindsWithSavedKey: Set<Kind> = []
    @Published private(set) var chatgptAccount: String?
    @Published private(set) var isSigningIn = false
    @Published var customServerAddress = ""
    /// The last problem saving a key or switching (shown under the picker).
    @Published private(set) var problemText: String?

    private let sendToEngine: ([String: Any]) -> Void
    private var hasLoadedFromEngine = false

    init(sendToEngine: @escaping ([String: Any]) -> Void) {
        self.sendToEngine = sendToEngine
    }

    // MARK: - Requests

    /// The engine (re)started: read what it uses and fetch that provider's models.
    func engineBecameReady() {
        modelsByKind = [:]
        modelErrorsByKind = [:]
        kindsLoadingModels = []
        hasLoadedFromEngine = false
        sendToEngine(["type": "brain_get"])
    }

    func showKind(_ kind: Kind) {
        shownKind = kind
        problemText = nil
        if modelsByKind[kind] == nil && !kindsLoadingModels.contains(kind) { fetchModels(for: kind) }
    }

    func fetchModels(for kind: Kind, refresh: Bool = false) {
        if kind == .custom && customServerAddress.trimmingCharacters(in: .whitespaces).isEmpty { return }
        if kind.listNeedsKey && !kindsWithSavedKey.contains(kind) { return }
        kindsLoadingModels.insert(kind)
        modelErrorsByKind[kind] = nil
        var message: [String: Any] = ["type": "models", "kind": kind.rawValue]
        if kind == .custom { message["base_url"] = customServerAddress.trimmingCharacters(in: .whitespaces) }
        if refresh { message["refresh"] = true }
        sendToEngine(message)
    }

    func chooseModel(_ modelIdentifier: String) {
        problemText = nil
        var message: [String: Any] = ["type": "brain_set", "kind": shownKind.rawValue, "model": modelIdentifier]
        if shownKind == .custom { message["base_url"] = customServerAddress.trimmingCharacters(in: .whitespaces) }
        sendToEngine(message)
    }

    func saveKey(_ apiKey: String) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, shownKind.usesKey else { return }
        problemText = nil
        sendToEngine(["type": "key_set", "name": shownKind.rawValue, "key": trimmedKey])
    }

    func signInWithChatGPT() {
        guard !isSigningIn else { return }
        isSigningIn = true
        problemText = nil
        sendToEngine(["type": "login"])
    }

    // MARK: - Engine events

    /// Returns true when the event was a settings answer.
    func handleEngineEvent(_ event: [String: Any]) -> Bool {
        guard let type = event["type"] as? String else { return false }
        switch type {
        case "brain":
            applyBrainState(event)
            return true
        case "models":
            guard let kind = (event["kind"] as? String).flatMap(Kind.init(rawValue:)) else { return true }
            kindsLoadingModels.remove(kind)
            if let errorText = event["error"] as? String {
                modelErrorsByKind[kind] = errorText
                modelsByKind[kind] = nil
            } else {
                let rawModels = event["models"] as? [[String: Any]] ?? []
                modelsByKind[kind] = rawModels.compactMap { rawModel in
                    guard let identifier = rawModel["id"] as? String else { return nil }
                    return ModelChoice(id: identifier, name: rawModel["name"] as? String ?? identifier,
                                       canSee: rawModel["image"] as? Bool ?? false)
                }
            }
            return true
        case "login":
            isSigningIn = false
            if let errorText = event["error"] as? String { problemText = errorText }
            else if (event["ok"] as? Bool) != true { problemText = "That ChatGPT sign-in didn't allow plan usage. Try again and allow it." }
            return true
        case "brain_error":
            problemText = event["error"] as? String
            return true
        default:
            return false
        }
    }

    private func applyBrainState(_ event: [String: Any]) {
        let previousSavedKeys = kindsWithSavedKey
        let previousAccount = chatgptAccount
        let previousKindInUse = kindInUse
        if let kind = (event["kind"] as? String).flatMap(Kind.init(rawValue:)) { kindInUse = kind }
        modelInUse = event["model"] as? String
        labelInUse = event["label"] as? String ?? ""
        chatgptAccount = event["chatgpt"] as? String
        let savedKeys = event["keys"] as? [String: Bool] ?? [:]
        kindsWithSavedKey = Set(savedKeys.filter { $0.value }.compactMap { Kind(rawValue: $0.key) })
        if customServerAddress.isEmpty, let address = event["custom_base_url"] as? String { customServerAddress = address }

        if !hasLoadedFromEngine {
            hasLoadedFromEngine = true
            showKind(kindInUse)
            return
        }
        // Switched by voice or in settings.json: the picker follows.
        if kindInUse != previousKindInUse && shownKind == previousKindInUse { showKind(kindInUse) }
        // A new key or sign-in: the list that failed without it can load now.
        let newlyKeyed = kindsWithSavedKey.subtracting(previousSavedKeys)
        if newlyKeyed.contains(shownKind) || (shownKind == .chatgpt && chatgptAccount != nil && previousAccount == nil) {
            fetchModels(for: shownKind, refresh: true)
        }
    }
}
