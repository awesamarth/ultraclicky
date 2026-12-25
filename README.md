# ultraclicky

> *"I am going... TO ULTRACLICK YOU!!!!"*<br>
> ~ John Ultraclick

ultraclicky does things on your Mac while you talk. Hold Shift+Control and say what you want done. It starts before you finish:

> "open chrome … go to youtube … and search for funny cat videos"

Each step runs as soon as you finish saying it: when you pause or move on to the next one, not when you let go. The blue cursor flies to every button it presses.

It works like OpenAI's Skydive, except you pick the model: your ChatGPT plan, or a key from OpenAI, Anthropic, OpenRouter and others.

It's a fork of [Clicky](https://github.com/farzaa/clicky) by [Farza](https://x.com/FarzaTV). Clicky points at things on your screen; ultraclicky clicks and types in them, with [jevdrive](https://github.com/awesamarth/jevdrive):

- **Any model.** Your speech goes to a model of your choice that turns it into steps as you talk: your ChatGPT plan (Sign in with ChatGPT, the default), an OpenAI or Anthropic key, OpenRouter, or any OpenAI-compatible server (Gemini, Groq, a local model).
- **Fast clicks.** Each click is picked by TypeSafe's Jev (about 0.3 s) from the app's accessibility tree, and done by Poltergeist, jevdrive's build of [Cua Driver](https://github.com/trycua/cua).
- **It looks when it has to.** Questions about the screen ("what does this say") are answered from a screenshot of the window. In apps that draw their content instead of describing it (video editors such as DaVinci Resolve, canvases), the model looks at a screenshot and clicks or drags at a point on it. Those screenshots go to the model you chose; ordinary clicks send none.
- **Your own browser**, with your logins. It works in the tab you are looking at.
- **Stop it any time:** double-tap Esc.

## Run it

Apple Silicon Mac.

1. Install jevdrive: `bun add -g jevdrive && jevdrive setup`. Setup asks for a [TypeSafe](https://typesafe.ai) API key (for Jev), installs the driver and walks you through its permissions (see the [jevdrive README](https://github.com/awesamarth/jevdrive)).
2. Install ultraclicky:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/awesamarth/ultraclicky/main/scripts/install.sh | sh
   ```

   It downloads the latest release, checks its checksum and signature, installs it in `~/Applications` and opens it. Run it again to update; macOS keeps the app's permissions across updates. Allow the microphone and accessibility when asked (and speech recognition, for Apple's).
3. Pick your model in ultraclicky's menu bar panel: your ChatGPT plan (Sign in with ChatGPT), or an OpenAI, Anthropic or OpenRouter key, or your own server (Ollama, LM Studio, Groq, ...). The list comes from the provider itself, and keys are saved in your Mac's Keychain. The same works from a terminal: `jevdrive voice login`, `jevdrive voice key openrouter`, `jevdrive voice use openrouter <model>` ([details](https://github.com/awesamarth/jevdrive/blob/main/docs/voice.md)).

To build it yourself instead: `scripts/install-local.sh` builds into `~/Applications`, signed with a certificate from your keychain (`ULTRACLICKY_SIGN_IDENTITY`; one fixed certificate keeps the app's permissions across rebuilds). `scripts/release.sh <version>` makes the release zip.

The push-to-talk shortcut, the microphone, the model and the speech engine can be changed in the panel, and replies can be spoken with the Mac's voice. Logs: `~/Library/Logs/ultraclicky.log` (the app) and `~/.jevdrive/voice.log` (every message to and from jevdrive).

The app starts `jevdrive voice` itself and talks to it over stdin/stdout (no local port). If `jevdrive` isn't on your login shell's PATH, set the command with `defaults write com.awesamarth.ultraclicky jevdriveCommand "/path/to/jevdrive voice"`.

### Change it by asking

ultraclicky can change itself. Hold the shortcut and say:

- "Change your model to Haiku": it looks through the models your accounts have, tries the new one, and keeps the old one if that fails. A model your ChatGPT plan includes is used there, not billed elsewhere.
- "Make your text bigger", "talk out loud from now on", "wait longer before you act"
- "Remember that my mail means Gmail", "from now on reply in Hinglish"
- "Undo that", "go back to your default prompt"

It's all plain files in `~/.ultraclicky`, and a save applies right away (**Edit prompt** and **Edit settings** in the panel open them):

| File | What it does |
|---|---|
| `settings.json` | model, effort, speech, text size, spoken replies, shortcut, how long a pause it waits for |
| `SYSTEM.md` | replaces the prompt that decides how it behaves. While you have one, updates to the built-in prompt don't reach you; delete it to go back. The list of commands it can give is always added. |
| `APPEND_SYSTEM.md` | added to the prompt: what it should remember and how it should talk |

The call that makes the change gets only your spoken words and these files, never what's on the screen, so a web page can't rewrite its prompt. API keys can only be pasted in the panel.

### Speech to text

Apple's speech recognition, on your Mac, is the default. It is given your app and Desktop names so it spells them right. Dictation must be on (System Settings › Keyboard).

Optional, chosen under Speech in the panel:

- Hex: [Hex](https://github.com/anomalyco/hex)'s local transcription, if Hex is installed and running. Hex reports each pause itself, so plans start right then. Live text needs a streaming model in Hex (Parakeet, Nemotron).
- OpenAI: OpenAI's live transcription (`gpt-live-transcribe`) in the cloud. Your voice streams to OpenAI while you hold the shortcut and the text comes back as you talk; billed per minute to your OpenAI account. It uses the OpenAI API key saved in the panel (Provider › OpenAI API key).

A choice that can't work falls back to Apple's.

## What changed from Clicky

- Push-to-talk streams the live transcript to jevdrive instead of sending one screenshot to Claude after you let go.
- The cursor hops to each element jevdrive acts on, with its label.
- Replies show in a bubble next to the cursor (spoken if you turn that on). The model knows what it is: which model, which app, what it can see.
- No Cloudflare Worker, Claude, ElevenLabs or AssemblyAI; no analytics, email form, auto-update or login item. The app holds no keys and calls no AI API itself.
- The app needs the microphone, accessibility and speech recognition. Screenshots, when needed, are taken by jevdrive's driver, which has its own Screen Recording permission.
- Bluetooth headphones keep full-quality audio: if the system input is a Bluetooth headset, ultraclicky listens with the Mac's microphone instead (a headset mic switches the headphones to call audio). Any microphone can be picked in the panel.

MIT, like Clicky. Thanks, Farza.

---

# Original README

## Get HeyClicky for Mac and Windows

The official app is **[HeyClicky](https://www.heyclicky.com/)**, an AI buddy for Mac and Windows, made by me and the team.

- **Mac:** [download HeyClicky for Mac](https://www.heyclicky.com/for-mac) (macOS 14.2 or later)
- **Windows:** [download HeyClicky for Windows](https://www.heyclicky.com/for-windows) (Windows 10 and 11)

Those are the only official downloads. Other Windows apps built from this repo are community ports, not made by us.

---

Update: April 27, 2026.

Hi there! I'm Farza, the guy that made Clicky.

The existing codebase remains open source. Tinker with it, make it yours, start a company out of it, do whatever you want I don't mind. But, for all the new stuff I'm hacking on, gonna keep it private. To get the latest version, HeyClicky for Mac or Windows, go to [heyclicky.com](https://www.heyclicky.com/).

I also tweeted about this [here](https://x.com/FarzaTV/status/2043402737828962489).

Go crazy with this repo!! It's an MIT license.

# Hi, this is Clicky.
It's an AI teacher that lives as a buddy next to your cursor. It can see your screen, talk to you, and even point at stuff. Kinda like having a real teacher next to you.

Download HeyClicky for free for [Mac](https://www.heyclicky.com/for-mac) or [Windows](https://www.heyclicky.com/for-windows).

Here's the [original tweet](https://x.com/FarzaTV/status/2041314633978659092) that kinda blew up for a demo for more context.

![Clicky — an ai buddy that lives on your mac](clicky-demo.gif)

This is the open-source version of Clicky for those that want to hack on it, build their own features, or just see how it works under the hood.

The original setup instructions (a Cloudflare Worker with Claude, AssemblyAI and ElevenLabs keys) are for code this fork has removed; they're in [farzaa/clicky](https://github.com/farzaa/clicky).

Got feedback on Clicky itself? DM Farza on X [@farzatv](https://x.com/farzatv).
