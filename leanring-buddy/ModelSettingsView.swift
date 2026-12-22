//
//  ModelSettingsView.swift
//  leanring-buddy
//
//  Panel rows for the model that plans (who pays for it, which model, from the provider's own list) and
//  the speech-to-text engine.
//

import SwiftUI

struct ModelSettingsView: View {
    @ObservedObject var brainSettings: BrainSettings
    @ObservedObject var companionManager: CompanionManager

    @State private var pastedAPIKey = ""
    @State private var isReplacingSavedKey = false
    @State private var modelFilterText = ""

    /// Long lists (OpenRouter has hundreds) get a filter field above the picker.
    private static let modelCountThatNeedsFilter = 25
    private static let pickerWidth: CGFloat = 170

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            labeledRow("Provider") {
                Picker("", selection: Binding(
                    get: { brainSettings.shownKind },
                    set: { newKind in
                        pastedAPIKey = ""
                        isReplacingSavedKey = false
                        modelFilterText = ""
                        brainSettings.showKind(newKind)
                    }
                )) {
                    ForEach(BrainSettings.Kind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: Self.pickerWidth)
            }

            accountRows
            modelRows

            if brainSettings.shownKind != brainSettings.kindInUse, !brainSettings.labelInUse.isEmpty {
                noteText("In use until you choose a model here: \(brainSettings.labelInUse)")
            }
            if let problemText = brainSettings.problemText {
                Text(problemText)
                    .font(.system(size: 10))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            labeledRow("Speech") {
                Picker("", selection: $companionManager.speechEngineChoice) {
                    Text("Apple (on this Mac)").tag("apple")
                    Text("Hex (on this Mac)").tag("hex")
                    Text("OpenAI (cloud)").tag("openai")
                }
                .labelsHidden()
                .frame(width: Self.pickerWidth)
            }
            if let speechNote {
                noteText(speechNote)
            }
        }
    }

    // MARK: - Account (sign-in, key, server)

    @ViewBuilder
    private var accountRows: some View {
        let kind = brainSettings.shownKind
        if kind == .chatgpt {
            if let account = brainSettings.chatgptAccount {
                noteText(account == "your key command" ? "Using your ChatGPT plan (through your key command)." : "Using your ChatGPT plan, signed in as \(account).")
            } else {
                Button(action: { brainSettings.signInWithChatGPT() }) {
                    Text(brainSettings.isSigningIn ? "Finish signing in in your browser…" : "Sign in with ChatGPT")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(DS.Colors.accent))
                }
                .buttonStyle(.plain)
                .disabled(brainSettings.isSigningIn)
                .pointerCursor()
            }
        } else {
            if kind == .custom {
                HStack(spacing: 6) {
                    settingsTextField("Server, e.g. http://127.0.0.1:11434/v1", text: $brainSettings.customServerAddress)
                        .onSubmit { brainSettings.fetchModels(for: .custom, refresh: true) }
                    smallButton("Load") { brainSettings.fetchModels(for: .custom, refresh: true) }
                }
            }
            if brainSettings.kindsWithSavedKey.contains(kind) && !isReplacingSavedKey {
                HStack(spacing: 6) {
                    noteText("Key saved in your Keychain.")
                    Spacer()
                    smallButton("Replace") { isReplacingSavedKey = true }
                }
            } else {
                HStack(spacing: 6) {
                    SecureField(kind.keyIsOptional ? "API key (optional)" : "Paste your API key", text: $pastedAPIKey)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous).fill(Color.white.opacity(0.08)))
                        .onSubmit(savePastedKey)
                    smallButton("Save", action: savePastedKey)
                }
            }
        }
    }

    private func savePastedKey() {
        brainSettings.saveKey(pastedAPIKey)
        pastedAPIKey = ""
        isReplacingSavedKey = false
    }

    // MARK: - Models

    @ViewBuilder
    private var modelRows: some View {
        let kind = brainSettings.shownKind
        if brainSettings.kindsLoadingModels.contains(kind) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                noteText("Loading models…")
            }
        } else if let modelError = brainSettings.modelErrorsByKind[kind] {
            HStack(alignment: .top, spacing: 6) {
                Text(modelError)
                    .font(.system(size: 10))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                smallButton("Retry") { brainSettings.fetchModels(for: kind, refresh: true) }
            }
        } else if kind.listNeedsKey && !brainSettings.kindsWithSavedKey.contains(kind) {
            noteText("Save your key to see \(kind == .openai ? "OpenAI" : "Anthropic")'s models.")
        } else if kind == .custom && brainSettings.modelsByKind[kind] == nil {
            noteText("Enter your server's address to see its models.")
        } else if let models = brainSettings.modelsByKind[kind] {
            if models.isEmpty {
                noteText("This provider listed no models.")
            } else {
                if models.count > Self.modelCountThatNeedsFilter {
                    settingsTextField("Filter \(models.count) models", text: $modelFilterText)
                }
                labeledRow("Model") {
                    Picker("", selection: Binding(
                        get: { selectedModelIdentifier },
                        set: { chosenIdentifier in
                            if !chosenIdentifier.isEmpty && chosenIdentifier != selectedModelIdentifier {
                                brainSettings.chooseModel(chosenIdentifier)
                            }
                        }
                    )) {
                        if selectedModelIdentifier.isEmpty {
                            Text("Choose a model").tag("")
                        }
                        ForEach(pickerModels(from: models)) { model in
                            Text(model.canSee ? model.name : "\(model.name) (no screenshots)").tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: Self.pickerWidth)
                }
            }
        }
    }

    /// The model in use, when the picker shows the kind in use.
    private var selectedModelIdentifier: String {
        brainSettings.shownKind == brainSettings.kindInUse ? (brainSettings.modelInUse ?? "") : ""
    }

    /// Filtered by the filter field; the selected model always stays in the list (the picker needs it).
    private func pickerModels(from models: [BrainSettings.ModelChoice]) -> [BrainSettings.ModelChoice] {
        let filter = modelFilterText.trimmingCharacters(in: .whitespaces).lowercased()
        var shown = filter.isEmpty ? models : models.filter {
            $0.name.lowercased().contains(filter) || $0.id.lowercased().contains(filter)
        }
        if !selectedModelIdentifier.isEmpty, !shown.contains(where: { $0.id == selectedModelIdentifier }) {
            let selected = models.first(where: { $0.id == selectedModelIdentifier })
                ?? BrainSettings.ModelChoice(id: selectedModelIdentifier, name: selectedModelIdentifier, canSee: true)
            shown.insert(selected, at: 0)
        }
        return shown
    }

    // MARK: - Speech

    private var speechNote: String? {
        switch companionManager.speechEngineChoice {
        case "openai":
            return brainSettings.kindsWithSavedKey.contains(.openai)
                ? "Your voice streams to OpenAI while you hold the shortcut; billed to your OpenAI key."
                : "Needs your OpenAI API key: save it under Provider › OpenAI API key. Apple is used until then."
        case "hex":
            return HexTranscriptionProvider().isConfigured ? nil : "Hex isn't running; Apple is used until it is."
        default:
            return nil
        }
    }

    // MARK: - Pieces

    private func labeledRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(DS.Colors.textTertiary)
            Spacer()
            content()
        }
    }

    private func noteText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundColor(DS.Colors.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func settingsTextField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 11))
            .foregroundColor(DS.Colors.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous).fill(Color.white.opacity(0.08)))
    }

    private func smallButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(DS.Colors.textSecondary)
            .pointerCursor()
    }
}
