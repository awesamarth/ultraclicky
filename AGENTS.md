# ultraclicky - Agent Instructions

<!-- This is the single source of truth for all AI coding agents. CLAUDE.md is a symlink to this file. -->
<!-- AGENTS.md spec: https://github.com/agentsmd/agents.md — supported by Claude Code, Cursor, Copilot, Gemini CLI, and others. -->

A fork of Farza's Clicky (MIT) that does things on the Mac while you talk. Menu bar app (no dock icon, no
main window): hold the push-to-talk shortcut and speak; the blue cursor follows the work, and replies show
in a bubble and can be spoken.

## Architecture

- **Engine: jevdrive voice.** `JevdriveEngine.swift` starts `jevdrive voice` as a child process and talks
  to it over stdin/stdout, one JSON object per line (protocol: jevdrive's `docs/voice.md`). The app sends
  `begin`, `partial`, `final`, `text`, `cancel`; jevdrive plans commands with a model of the user's choice
  and runs them (Jev picks clicks, Cua Driver performs them), and sends back events the app shows
  (`command`, `point`, `step`, `say`, `idle`, ...). The app itself calls no AI API.
- **Speech to text** (`BuddyTranscriptionProvider.swift`): Apple Speech by default
  (`AppleSpeechTranscriptionProvider.swift`, on-device, with name hints from `SpeechNameHints.swift`).
  Options, chosen with `defaults write com.awesamarth.ultraclicky VoiceTranscriptionProvider <name>`:
  `hex` (Hex's local transcription streams; it reports pauses itself, which jevdrive plans at), `openai`
  (OpenAI Realtime transcription, `gpt-live-transcribe`, live text over a WebSocket; the OpenAI key jevdrive
  saved in the Keychain, else `~/.config/openai/api-key`). Chosen in the panel (Speech). A choice that
  can't work falls back to Apple Speech.
- **Model picker** (`BrainSettings.swift`, `ModelSettingsView.swift`): provider (ChatGPT plan, OpenAI /
  Anthropic / OpenRouter key, your server) and model, from the provider's own list. jevdrive owns these
  settings and the keys (Keychain); the app asks over the same stdin/stdout (`brain_get`, `models`,
  `brain_set`, `key_set`, `login`).
- **Microphone**: `MicrophoneCapture.swift` records the chosen input with AVCaptureSession (16 kHz mono
  float), so Bluetooth headphones keep full-quality output.
- **Replies out loud**: the system voice (`speakReplies` setting).
- **Menu bar panel**: `NSStatusItem` + a custom borderless non-activating `NSPanel` (`MenuBarPanelManager`,
  `CompanionPanelView`): permissions, shortcut, microphone, speak replies, cursor visibility.
- **Cursor overlay**: a full-screen transparent non-activating `NSPanel` on all Spaces (`OverlayWindow`)
  draws the cursor, waveform, reply bubble and pointing animations.
- **Push-to-talk**: a listen-only `CGEvent` tap (`GlobalPushToTalkShortcutMonitor`); double Escape stops
  work.
- **Transient cursor**: with "Always show ultraclicky" off, the cursor shows while you talk or work runs,
  then fades.
- No analytics, no accounts, no keys in the app.

## Key Files

| File | Lines | Purpose |
|------|-------|---------|
| `CompanionManager.swift` | ~900 | Central state: permissions, push-to-talk, dictation, the jevdrive engine and its events, overlay, replies |
| `OverlayWindow.swift` | ~960 | Cursor overlay, bubble, waveform, pointing animation, onboarding |
| `BuddyDictationManager.swift` | ~920 | Push-to-talk recording and transcription sessions, keyterms, debug audio hook |
| `CompanionPanelView.swift` | ~780 | Menu bar panel UI |
| `DesignSystem.swift` | ~880 | Colors, fonts, shared UI pieces |
| `JevdriveEngine.swift` | ~170 | The `jevdrive voice` child process and its line protocol |
| `BuddyTranscriptionProvider.swift` | ~90 | Speech engine protocol and choice |
| `AppleSpeechTranscriptionProvider.swift` | ~180 | Apple Speech (SFSpeechRecognizer, on-device) |
| `HexTranscriptionProvider.swift` | ~250 | Hex local streams (optional) |
| `OpenAITranscriptionProvider.swift` | ~310 | OpenAI Realtime transcription (optional, the user's key) |
| `BrainSettings.swift`, `ModelSettingsView.swift` | ~210, ~280 | Model picker: state and panel rows (also the Speech row) |
| `SpeechNameHints.swift` | ~50 | App and Desktop names given to speech recognition |
| `MicrophoneCapture.swift`, `Microphones.swift` | ~60, ~130 | Recording and microphone choice |
| `MenuBarPanelManager.swift` | ~240 | Status item and panel window |
| `GlobalPushToTalkShortcutMonitor.swift` | ~150 | Push-to-talk event tap |
| `CompanionResponseOverlay.swift`, `WindowPositionManager.swift` | ~220, ~260 | Reply bubble and window placement |
| `leanring_buddyApp.swift` | ~90 | App entry point |

## Build & Run

```bash
./scripts/release.sh 1.0.0   # Release build -> dist/ultraclicky-macos-arm64.zip (+ .sha256), signed with the
                             # release certificate; publish both on a GitHub release
./scripts/install.sh         # what users run (curl | sh): latest release, checks SHA-256 + certificate
./scripts/install-local.sh   # builds, installs ~/Applications/ultraclicky.app, signs it with the local
                             # "ultraclicky (awesamarth)" certificate (keeps permissions across rebuilds)
```

The bundle id is `com.awesamarth.ultraclicky`. Logs: `~/Library/Logs/ultraclicky.log`; the engine's
messages: `~/.jevdrive/voice.log`.

Known non-blocking warnings: Swift 6 concurrency warnings, deprecated onChange in OverlayWindow.swift.

## Code Style & Conventions

### Variable and Method Naming

IMPORTANT: Follow these naming rules strictly. Clarity is the top priority.

- Be as clear and specific with variable and method names as possible
- **Optimize for clarity over concision.** A developer with zero context on the codebase should immediately understand what a variable or method does just from reading its name
- Use longer names when it improves clarity. Do NOT use single-character variable names
- Example: use `originalQuestionLastAnsweredDate` instead of `originalAnswered`
- When passing props or arguments to functions, keep the same names as the original variable. Do not shorten or abbreviate parameter names. If you have `currentCardData`, pass it as `currentCardData`, not `card` or `cardData`

### Code Clarity

- **Clear is better than clever.** Do not write functionality in fewer lines if it makes the code harder to understand
- Write more lines of code if additional lines improve readability and comprehension
- Make things so clear that someone with zero context would completely understand the variable names, method names, what things do, and why they exist
- When a variable or method name alone cannot fully explain something, add a comment explaining what is happening and why

### Swift/SwiftUI Conventions

- Use SwiftUI for all UI unless a feature is only supported in AppKit (e.g., `NSPanel` for floating windows)
- All UI state updates must be on `@MainActor`
- Use async/await for all asynchronous operations
- Comments should explain "why" not just "what", especially for non-obvious AppKit bridging
- AppKit `NSPanel`/`NSWindow` bridged into SwiftUI via `NSHostingView`
- All buttons must show a pointer cursor on hover
- For any interactive element, explicitly think through its hover behavior (cursor, visual feedback, and whether hover should communicate clickability)

### Do NOT

- Do not add features, refactor code, or make "improvements" beyond what was asked
- Do not add docstrings, comments, or type annotations to code you did not change
- Do not try to fix the known non-blocking warnings (Swift 6 concurrency, deprecated onChange)
- Build with `scripts/install-local.sh` (an ad-hoc signed build loses the app's permissions)
- Do not rename the project directory or scheme (the "leanring" typo is intentional/legacy)

## Git Workflow

- Branch naming: `feature/description` or `fix/description`
- Commit messages: imperative mood, concise, explain the "why" not the "what"
- Do not force-push to main

## Self-Update Instructions

<!-- AI agents: follow these instructions to keep this file accurate. -->

When you make changes to this project that affect the information in this file, update this file to reflect those changes. Specifically:

1. **New files**: Add new source files to the "Key Files" table with their purpose and approximate line count
2. **Deleted files**: Remove entries for files that no longer exist
3. **Architecture changes**: Update the architecture section if you introduce new patterns, frameworks, or significant structural changes
4. **Build changes**: Update build commands if the build process changes
5. **New conventions**: If the user establishes a new coding convention during a session, add it to the appropriate conventions section
6. **Line count drift**: If a file's line count changes significantly (>50 lines), update the approximate count in the Key Files table

Do NOT update this file for minor edits, bug fixes, or changes that don't affect the documented architecture or conventions.
