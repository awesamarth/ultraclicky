//
//  CompanionManager.swift
//  leanring-buddy
//
//  Central state manager for the companion voice mode. Owns the push-to-talk
//  pipeline (dictation manager + global shortcut monitor + overlay) and
//  exposes observable voice state for the panel UI.
//

import AVFoundation
import Combine
import Foundation
import SwiftUI

enum CompanionVoiceState {
    case idle
    case listening
    case processing
    case responding
}

@MainActor
final class CompanionManager: ObservableObject {
    @Published private(set) var voiceState: CompanionVoiceState = .idle
    @Published private(set) var lastTranscript: String?
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var hasAccessibilityPermission = false
    @Published private(set) var hasMicrophonePermission = false

    /// Screen location (global AppKit coords) of a detected UI element the
    /// buddy should fly to and point at. Parsed from Claude's response;
    /// observed by BlueCursorView to trigger the flight animation.
    @Published var detectedElementScreenLocation: CGPoint?
    /// The display frame (global AppKit coords) of the screen the detected
    /// element is on, so BlueCursorView knows which screen overlay should animate.
    @Published var detectedElementDisplayFrame: CGRect?
    /// Custom speech bubble text for the pointing animation. When set,
    /// BlueCursorView uses this instead of a random pointer phrase.
    @Published var detectedElementBubbleText: String?

    // MARK: - jevdrive (the hands)

    /// Where the agent is acting right now: the overlay hops the buddy here for every click.
    struct AgentHop: Equatable {
        let id: Int
        /// Global AppKit coordinates (bottom-left origin) of the element's center.
        let location: CGPoint
        let label: String
    }
    @Published var agentHop: AgentHop?
    /// One line about what's happening ("searching YouTube…"), shown in the panel.
    @Published private(set) var agentStatusText: String = ""
    @Published private(set) var lastHeardText: String = ""
    /// A reply from the agent, shown in a bubble next to the cursor (spoken too if the user turned that on).
    @Published private(set) var agentSayText: String = ""
    /** Browsers jevdrive can't work inside yet (missing macOS grant), with what to do. */
    @Published private(set) var permissionProblems: [String: String] = [:]
    private var agentSayClearTask: Task<Void, Never>?
    @Published var speakReplies: Bool = UserDefaults.standard.bool(forKey: "speakReplies") {
        didSet {
            UserDefaults.standard.set(speakReplies, forKey: "speakReplies")
            if !speakReplies { speechSynthesizer.stopSpeaking(at: .immediate) }
            sendSetting("speakReplies", speakReplies)
        }
    }

    // MARK: - Settings file (~/.ultraclicky/settings.json)
    //
    // jevdrive owns the file: it can also change by hand or by voice ("make your text bigger"), and jevdrive
    // sends every change here. UserDefaults keeps the last values, so the app starts with them before the
    // engine is up.

    /// Size of the text next to the cursor, in points.
    @Published private(set) var cursorTextSize: Double = UserDefaults.standard.object(forKey: "cursorTextSize") as? Double ?? 12
    @Published var pushToTalkShortcut: BuddyPushToTalkShortcut.ShortcutOption = BuddyPushToTalkShortcut.currentShortcutOption {
        didSet {
            UserDefaults.standard.set(pushToTalkShortcut.rawValue, forKey: "pushToTalkShortcut")
            sendSetting("shortcut", pushToTalkShortcut.rawValue)
        }
    }
    /// Applying what the file says: nothing is sent back.
    private var isApplyingSettingsFile = false

    private func sendSetting(_ name: String, _ value: Any) {
        guard !isApplyingSettingsFile else { return }
        engine.sendSettingsMessage(["type": "settings_set", "settings": [name: value]])
    }

    private func applySettingsFile(_ settings: [String: Any]) {
        // Once: choices made in the panel before the file existed move into it.
        if !UserDefaults.standard.bool(forKey: "settingsMovedToFile") {
            UserDefaults.standard.set(true, forKey: "settingsMovedToFile")
            engine.sendSettingsMessage(["type": "settings_set", "settings": [
                "speech": speechEngineChoice, "speakReplies": speakReplies,
                "alwaysShow": isClickyCursorEnabled, "shortcut": pushToTalkShortcut.rawValue
            ] as [String: Any]])
            return
        }
        isApplyingSettingsFile = true
        defer { isApplyingSettingsFile = false }
        if let value = settings["speakReplies"] as? Bool, value != speakReplies { speakReplies = value }
        if let value = settings["speech"] as? String, value != speechEngineChoice { speechEngineChoice = value }
        if let value = settings["alwaysShow"] as? Bool, value != isClickyCursorEnabled { setClickyCursorEnabled(value) }
        if let value = (settings["shortcut"] as? String).flatMap(BuddyPushToTalkShortcut.ShortcutOption.init(rawValue:)),
           value != pushToTalkShortcut { pushToTalkShortcut = value }
        if let value = (settings["textSize"] as? NSNumber)?.doubleValue, value != cursorTextSize {
            cursorTextSize = value
            UserDefaults.standard.set(value, forKey: "cursorTextSize")
        }
    }

    /// Opens SYSTEM.md ("prompt") or settings.json ("settings") in the text editor; a save applies at once.
    func editSettingsFile(_ file: String) {
        engine.sendSettingsMessage(["type": "edit_file", "file": file])
    }
    let engine = JevdriveEngine()
    /// The model picker's state (jevdrive holds the settings).
    lazy var brainSettings = BrainSettings(sendToEngine: { [weak self] message in self?.engine.sendSettingsMessage(message) })

    /// Speech to text: "apple" (default), "hex" or "openai". Takes effect at the next hold.
    @Published var speechEngineChoice: String = UserDefaults.standard.string(forKey: "VoiceTranscriptionProvider")?.lowercased() ?? "apple" {
        didSet {
            if speechEngineChoice == "apple" {
                UserDefaults.standard.removeObject(forKey: "VoiceTranscriptionProvider")
            } else {
                UserDefaults.standard.set(speechEngineChoice, forKey: "VoiceTranscriptionProvider")
            }
            buddyDictationManager.reloadTranscriptionProvider()
            sendSetting("speech", speechEngineChoice)
        }
    }
    @Published private(set) var engineState: JevdriveEngine.State = .stopped
    private var engineStateCancellable: AnyCancellable?
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var agentHopCounter = 0
    private var agentIdleTask: Task<Void, Never>?
    private var agentIsWorking = false
    /// Released the hotkey; jevdrive is still planning what was said (spinner until work starts).
    private var awaitingAgent = false
    private var listeningUtterance: Int?

    // MARK: - Onboarding State (shared across all screen overlays)


    // MARK: - Onboarding Prompt Bubble

    /// Text streamed character-by-character on the cursor after the welcome text.
    @Published var onboardingPromptText: String = ""
    @Published var onboardingPromptOpacity: Double = 0.0
    @Published var showOnboardingPrompt: Bool = false

    let buddyDictationManager = BuddyDictationManager()
    let globalPushToTalkShortcutMonitor = GlobalPushToTalkShortcutMonitor()
    let overlayWindowManager = OverlayWindowManager()
    // Response text is now displayed inline on the cursor overlay via
    // streamingResponseText, so no separate response overlay manager is needed.

    private var shortcutTransitionCancellable: AnyCancellable?
    private var voiceStateCancellable: AnyCancellable?
    private var audioPowerCancellable: AnyCancellable?
    private var accessibilityCheckTimer: Timer?
    private var pendingKeyboardShortcutStartTask: Task<Void, Never>?
    /// Scheduled hide for transient cursor mode — cancelled if the user
    /// speaks again before the delay elapses.
    private var transientHideTask: Task<Void, Never>?

    /// True when all three required permissions (accessibility, screen recording,
    /// microphone) are granted. Used by the panel to show a single "all good" state.
    var allPermissionsGranted: Bool {
        hasAccessibilityPermission && hasMicrophonePermission
    }

    /// Whether the blue cursor overlay is currently visible on screen.
    /// Used by the panel to show accurate status text ("Active" vs "Ready").
    @Published private(set) var isOverlayVisible: Bool = false

    /// "Always show ultraclicky". Off (default): the cursor appears while you talk or it works,
    /// then fades. Persisted to UserDefaults.
    @Published var isClickyCursorEnabled: Bool = UserDefaults.standard.bool(forKey: "isClickyCursorEnabled")

    func setClickyCursorEnabled(_ enabled: Bool) {
        isClickyCursorEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isClickyCursorEnabled")
        sendSetting("alwaysShow", enabled)
        transientHideTask?.cancel()
        transientHideTask = nil

        if enabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        } else {
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        }
    }

    /// Whether the user has completed onboarding at least once. Persisted
    /// to UserDefaults so the Start button only appears on first launch.
    var hasCompletedOnboarding: Bool {
        get { UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") }
        set { UserDefaults.standard.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    func start() {
        refreshAllPermissions()
        print("🔑 Clicky start — accessibility: \(hasAccessibilityPermission), mic: \(hasMicrophonePermission), onboarded: \(hasCompletedOnboarding)")
        startPermissionPolling()
        bindVoiceStateObservation()
        bindAudioPowerLevel()
        bindShortcutTransitions()
        // A speech engine that hears pauses itself (Hex): jevdrive plans at each one.
        buddyDictationManager.onPause = { [weak self] text in self?.engine.partial(text, pause: true, marks: true) }
        // No intro video in this fork: the cursor shows as soon as permissions are in.
        hasCompletedOnboarding = true
        engine.onEvent = { [weak self] event in self?.handleEngineEvent(event) }
        engineStateCancellable = engine.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.engineState = state
                switch state {
                case .ready: break
                case .starting, .stopped, .failed:
                    self.awaitingAgent = false
                    self.agentIsWorking = false
                    self.listeningUtterance = nil
                    if self.voiceState != .listening { self.voiceState = .idle }
                }
                if case .failed(let message) = state { self.showReply(message) }
            }
        engine.start()

        // If the user already completed onboarding AND all permissions are
        // still granted, show the cursor overlay immediately. If permissions
        // were revoked (e.g. signing change), don't show the cursor — the
        // panel will show the permissions UI instead.
        if hasCompletedOnboarding && allPermissionsGranted && isClickyCursorEnabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }
    }

    /// Called by BlueCursorView after the buddy finishes its pointing
    /// animation and returns to cursor-following mode.
    /// Triggers the onboarding sequence — dismisses the panel and restarts
    /// the overlay so the welcome animation plays.
    func triggerOnboarding() {
        // Post notification so the panel manager can dismiss the panel
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

        // Mark onboarding as completed so the Start button won't appear
        // again on future launches — the cursor will auto-show instead
        hasCompletedOnboarding = true


        // Show the overlay for the first time — isFirstAppearance triggers
        // the welcome animation and prompt
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    /// Replays the onboarding experience from the "Watch Onboarding Again"
    /// footer link. Same flow as triggerOnboarding but the cursor overlay
    /// is already visible so we just restart the welcome animation.
    func replayOnboarding() {
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)
        // Tear down any existing overlays and recreate with isFirstAppearance = true
        overlayWindowManager.hasShownOverlayBefore = false
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    func clearDetectedElementLocation() {
        detectedElementScreenLocation = nil
        detectedElementDisplayFrame = nil
        detectedElementBubbleText = nil
    }

    func stop() {
        globalPushToTalkShortcutMonitor.stop()
        buddyDictationManager.cancelCurrentDictation()
        overlayWindowManager.hideOverlay()
        transientHideTask?.cancel()

        engine.stop()
        shortcutTransitionCancellable?.cancel()
        voiceStateCancellable?.cancel()
        audioPowerCancellable?.cancel()
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = nil
    }

    func refreshAllPermissions() {
        let previouslyHadAccessibility = hasAccessibilityPermission
        let previouslyHadMicrophone = hasMicrophonePermission
        let previouslyHadAll = allPermissionsGranted

        let currentlyHasAccessibility = WindowPositionManager.hasAccessibilityPermission()
        hasAccessibilityPermission = currentlyHasAccessibility

        if currentlyHasAccessibility {
            globalPushToTalkShortcutMonitor.start()
        } else {
            globalPushToTalkShortcutMonitor.stop()
        }

        let micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        hasMicrophonePermission = micAuthStatus == .authorized

        // Debug: log permission state on changes
        if previouslyHadAccessibility != hasAccessibilityPermission
            || previouslyHadMicrophone != hasMicrophonePermission {
            print("🔑 Permissions — accessibility: \(hasAccessibilityPermission), mic: \(hasMicrophonePermission)")
        }

        if !previouslyHadAll && allPermissionsGranted {
            // Permissions granted while running: show the buddy now (Clicky only did this at launch).
            if isClickyCursorEnabled && !isOverlayVisible {
                overlayWindowManager.hasShownOverlayBefore = true
                overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                isOverlayVisible = true
            }
        }
    }

    // MARK: - Private

    /// Triggers the system microphone prompt if the user has never been asked.
    /// Once granted/denied the status sticks and polling picks it up.
    private func promptForMicrophoneIfNotDetermined() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor [weak self] in
                self?.hasMicrophonePermission = granted
            }
        }
    }

    /// Polls all permissions frequently so the UI updates live after the
    /// user grants them in System Settings. Screen Recording is the exception —
    /// macOS requires an app restart for that one to take effect.
    private func startPermissionPolling() {
        accessibilityCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllPermissions()
            }
        }
    }

    private func bindAudioPowerLevel() {
        audioPowerCancellable = buddyDictationManager.$currentAudioPowerLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] powerLevel in
                self?.currentAudioPowerLevel = powerLevel
            }
    }

    private func bindVoiceStateObservation() {
        voiceStateCancellable = buddyDictationManager.$isRecordingFromKeyboardShortcut
            .combineLatest(
                buddyDictationManager.$isFinalizingTranscript,
                buddyDictationManager.$isPreparingToRecord
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording, isFinalizing, isPreparing in
                guard let self else { return }
                // Don't override .responding — the AI response pipeline
                // manages that state directly until streaming finishes.
                // Talking again while work runs shows the waveform again.
                guard self.voiceState != .responding || isRecording else { return }

                if isFinalizing {
                    self.voiceState = .processing
                } else if isRecording {
                    self.voiceState = .listening
                } else if isPreparing {
                    self.voiceState = .processing
                } else if self.awaitingAgent {
                    self.voiceState = .processing
                } else {
                    self.voiceState = self.agentIsWorking ? .responding : .idle
                    // Nothing more to show for this hold: schedule the transient hide
                    // so the overlay doesn't get stuck (it waits for agent work).
                    self.scheduleTransientHideIfNeeded()
                }
            }
    }

    private var doubleEscapeCancellable: AnyCancellable?

    /// Debug only (`defaults write com.awesamarth.ultraclicky debugHooks -bool YES`): another process
    /// posts the distributed notification "clicky.debug.speak" with an audio file path; Clicky behaves as if
    /// the user held push-to-talk and said it.
    private func bindDebugHooks() {
        guard UserDefaults.standard.bool(forKey: "debugHooks") else { return }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("clicky.debug.speak"), object: nil, queue: .main) { [weak self] note in
            guard let path = note.object as? String else { return }
            Task { @MainActor in
                guard let self else { return }
                self.buddyDictationManager.debugAudioFileURL = URL(fileURLWithPath: path)
                self.buddyDictationManager.onDebugAudioFinished = { [weak self] in
                    self?.buddyDictationManager.debugAudioFileURL = nil
                    self?.handleShortcutTransition(.released)
                }
                self.handleShortcutTransition(.pressed)
            }
        }
        // "clicky.debug.hold" with a number of seconds: hold push-to-talk with the real microphone.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("clicky.debug.hold"), object: nil, queue: .main) { [weak self] note in
            let seconds = Double(note.object as? String ?? "") ?? 3
            Task { @MainActor in
                self?.handleShortcutTransition(.pressed)
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                self?.handleShortcutTransition(.released)
            }
        }
        print("🧪 debug hooks on")
    }

    private var dictationErrorCancellable: AnyCancellable?

    private func bindShortcutTransitions() {
        bindDebugHooks()
        // Problems hearing the user show where they're looking, next to the cursor.
        dictationErrorCancellable = buddyDictationManager.$lastErrorMessage
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in self?.showReply(message) }
        doubleEscapeCancellable = globalPushToTalkShortcutMonitor
            .doubleEscapePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.cancelAgentWork() }
        shortcutTransitionCancellable = globalPushToTalkShortcutMonitor
            .shortcutTransitionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] transition in
                self?.handleShortcutTransition(transition)
            }
    }

    private func handleShortcutTransition(_ transition: BuddyPushToTalkShortcut.ShortcutTransition) {
        switch transition {
        case .pressed:
            guard !buddyDictationManager.isDictationInProgress else { return }

            // Cancel any pending transient hide so the overlay stays visible
            transientHideTask?.cancel()
            transientHideTask = nil

            // If the cursor is hidden, bring it back transiently for this interaction
            if !isOverlayVisible {
                overlayWindowManager.hasShownOverlayBefore = true
                overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                isOverlayVisible = true
            }

            // Dismiss the menu bar panel so it doesn't cover the screen
            NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

            // Stop speaking a reply from a previous utterance
            speechSynthesizer.stopSpeaking(at: .immediate)
            clearDetectedElementLocation()
            agentSayText = ""
            // A new request; work already running keeps going unless the user says stop.
            awaitingAgent = false
            engine.begin()
            if case .failed(let message) = engineState { showReply(message) }

            // Dismiss the onboarding prompt if it's showing
            if showOnboardingPrompt {
                withAnimation(.easeOut(duration: 0.3)) {
                    onboardingPromptOpacity = 0.0
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    self.showOnboardingPrompt = false
                    self.onboardingPromptText = ""
                }
            }
    


            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = Task {
                await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                    currentDraftText: "",
                    updateDraftText: { [weak self] partialTranscript in
                        // Live words go to jevdrive as they come: it starts work while you talk.
                        guard let self else { return }
                        self.engine.partial(partialTranscript, marks: self.buddyDictationManager.transcriptionMarksPauses)
                    },
                    submitDraftText: { [weak self] finalTranscript in
                        self?.lastTranscript = finalTranscript
                        print("🗣️ Companion received transcript: \(finalTranscript)")
                        self?.awaitingAgent = true
                        self?.engine.final(finalTranscript)
                    }
                )
            }
        case .released:
            // Cancel the pending start task in case the user released the shortcut
            // before the async startPushToTalk had a chance to begin recording.
            // Without this, a quick press-and-release drops the release event and
            // leaves the waveform overlay stuck on screen indefinitely.
            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = nil
            buddyDictationManager.stopPushToTalkFromKeyboardShortcut()
        case .none:
            break
        }
    }

    /// If the cursor is in transient mode (user toggled "Always show ultraclicky" off),
    /// waits for TTS playback and any pointing animation to finish, then
    /// fades out the overlay after a 1-second pause. Cancelled automatically
    /// if the user starts another push-to-talk interaction.
    private func scheduleTransientHideIfNeeded() {
        guard !isClickyCursorEnabled && isOverlayVisible else { return }

        transientHideTask?.cancel()
        transientHideTask = Task {
            // Wait for speech and agent work to finish
            while speechSynthesizer.isSpeaking || agentIsWorking || agentHop != nil || awaitingAgent
                    || !agentSayText.isEmpty || buddyDictationManager.isRecordingFromKeyboardShortcut {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Wait for pointing animation to finish (location is cleared
            // when the buddy flies back to the cursor)
            while detectedElementScreenLocation != nil {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Pause 1s after everything finishes, then fade out
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            overlayWindowManager.fadeOutAndHideOverlay()
            isOverlayVisible = false
        }
    }

    // MARK: - jevdrive events

    /// Typed request from the panel (same path as speech, without the live partials).
    func sendTypedRequest(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !isOverlayVisible {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }
        lastHeardText = trimmed
        engine.typed(trimmed)
    }

    /// Stop all agent work now (double Escape, or the panel).
    func cancelAgentWork() {
        engine.cancel()
        speechSynthesizer.stopSpeaking(at: .immediate)
        agentStatusText = "stopped"
    }

    private func handleEngineEvent(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }
        if type == "ready" { brainSettings.engineBecameReady() }
        if brainSettings.handleEngineEvent(event) { return }
        switch type {
        case "settings":
            if let settings = event["settings"] as? [String: Any] { applySettingsFile(settings) }
        case "listening":
            listeningUtterance = event["utterance"] as? Int
        case "heard":
            lastHeardText = event["text"] as? String ?? ""
        case "command":
            if let command = event["cmd"] as? [String: Any] {
                agentStatusText = Self.describe(command)
            }
        case "start":
            agentIsWorking = true
            awaitingAgent = false
            agentIdleTask?.cancel()
            // While the user is still talking the waveform stays; work shows through the hops.
            if voiceState != .listening { voiceState = .responding }
            transientHideTask?.cancel()
            if !isOverlayVisible {
                overlayWindowManager.hasShownOverlayBefore = true
                overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                isOverlayVisible = true
            }
        case "point":
            guard let frame = event["frame"] as? [String: Any],
                  let x = (frame["x"] as? NSNumber)?.doubleValue,
                  let y = (frame["y"] as? NSNumber)?.doubleValue,
                  let w = (frame["w"] as? NSNumber)?.doubleValue,
                  let h = (frame["h"] as? NSNumber)?.doubleValue else { return }
            // jevdrive frames are global screen points with a top-left origin (the main display's
            // top-left); AppKit's origin is the main display's bottom-left.
            let mainDisplayHeight = NSScreen.screens.first?.frame.height ?? 0
            let location = CGPoint(x: x + w / 2, y: mainDisplayHeight - (y + h / 2))
            agentHopCounter += 1
            let label = String((event["label"] as? String ?? "").prefix(40))
            agentHop = AgentHop(id: agentHopCounter, location: location, label: label)
        case "step":
            if let text = event["text"] as? String { agentStatusText = text }
        case "say":
            if let text = event["text"] as? String {
                agentStatusText = text
                showReply(text)
            }
        case "permission":
            // A browser jevdrive can't work inside yet: say so now, and keep it in the panel with a fix.
            if let browser = event["browser"] as? String, let message = event["message"] as? String {
                permissionProblems[browser] = message
                showReply(message)
            }
        case "done":
            if (event["status"] as? String) == "failed", let note = event["note"] as? String {
                agentStatusText = "couldn't: \(note)"
            }
        case "planned":
            guard (event["utterance"] as? Int) == listeningUtterance else { return }
            awaitingAgent = false
            if !agentIsWorking && voiceState == .processing { voiceState = .idle }
            scheduleTransientHideIfNeeded()
        case "idle", "cancelled":
            agentIsWorking = false
            if type == "cancelled" { awaitingAgent = false }
            agentIdleTask?.cancel()
            // Let the last click's bubble be seen, then fly home.
            agentIdleTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled, let self, !self.agentIsWorking else { return }
                self.agentHop = nil
                if (self.voiceState == .responding || (self.voiceState == .processing && !self.awaitingAgent)) && !self.speechSynthesizer.isSpeaking {
                    self.voiceState = .idle
                }
                self.scheduleTransientHideIfNeeded()
            }
        case "error":
            let message = event["message"] as? String ?? "something went wrong"
            print("⚠️ jevdrive: \(message)")
            agentStatusText = message
        default:
            break
        }
    }

    /// Bubble next to the cursor for as long as it takes to read, then it fades.
    private func showReply(_ text: String) {
        print("💬 \(text)")
        agentSayText = text
        if !isOverlayVisible {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }
        if speakReplies { speak(text) }
        agentSayClearTask?.cancel()
        let words = text.split(separator: " ").count
        let seconds = min(max(Double(words) * 0.35 + 1.5, 3.0), 12.0)
        agentSayClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            while self.speechSynthesizer.isSpeaking {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }
            self.agentSayText = ""
            self.scheduleTransientHideIfNeeded()
        }
    }

    /// The best English voice installed on this Mac (Premium > Enhanced > default). Free; users can
    /// download better ones in System Settings > Accessibility > Spoken Content.
    private lazy var replyVoice: AVSpeechSynthesisVoice? = {
        let preferred = Locale.preferredLanguages.first ?? "en-US"
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        return voices.max { a, b in
            if a.quality != b.quality { return a.quality.rawValue < b.quality.rawValue }
            return (a.language == preferred ? 1 : 0) < (b.language == preferred ? 1 : 0)
        }
    }()

    private func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = replyVoice
        speechSynthesizer.speak(utterance)
    }

    private static func describe(_ command: [String: Any]) -> String {
        switch command["op"] as? String {
        case "app": return "opening \(command["name"] as? String ?? "the app")"
        case "url": return "opening \(command["url"] as? String ?? "the page")"
        case "task": return command["goal"] as? String ?? "working"
        case "keys": return "pressing \(command["keys"] as? String ?? "keys")"
        case "say": return command["text"] as? String ?? ""
        case "self": return "changing my settings"
        case "stop": return "stopping"
        default: return ""
        }
    }

    /// After the welcome text on first start: how to talk to it, with the shortcut actually set.
    func startOnboardingPromptStream() {
        let message = "hold \(BuddyPushToTalkShortcut.pushToTalkDisplayText) and say what to do"
        onboardingPromptText = ""
        showOnboardingPrompt = true
        onboardingPromptOpacity = 0.0

        withAnimation(.easeIn(duration: 0.4)) {
            onboardingPromptOpacity = 1.0
        }

        var currentIndex = 0
        Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { timer in
            guard currentIndex < message.count else {
                timer.invalidate()
                // Auto-dismiss after 10 seconds
                DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                    guard self.showOnboardingPrompt else { return }
                    withAnimation(.easeOut(duration: 0.3)) {
                        self.onboardingPromptOpacity = 0.0
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        self.showOnboardingPrompt = false
                        self.onboardingPromptText = ""
                    }
                }
                return
            }
            let index = message.index(message.startIndex, offsetBy: currentIndex)
            self.onboardingPromptText.append(message[index])
            currentIndex += 1
        }
    }
}
