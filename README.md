<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/outpost-dark.svg">
  <img src="Outpost/Outpost/Assets.xcassets/AppLogo.imageset/Outpost.svg" width="88" alt="Outpost lookout tower">
</picture>

# Outpost

Use Codex on your Mac from your iPhone. Start a task from your phone, follow the changes, answer an approval request, or steer the next step while you're away. Your projects and running processes stay on the Mac.

Install Outpost on your Mac and iPhone, then scan a QR code to pair them over Wi-Fi. You can add [remote access](#use-outpost-away-from-home) with an existing VPN or [open a terminal](#use-the-terminal) in a project's working folder.

Outpost is an independent fork of [Remodex](https://github.com/Emanuele-web04/remodex), created by Emanuele Di Pietro. I’m grateful to Emanuele and the original contributors for the foundation they built.

There's no Outpost account or subscription. Codex still uses your own sign-in, provider and usage limits.

![Outpost in landscape with a project sidebar and a Codex conversation about offline trail maps](Docs/outpost-preview.png)

*Generated preview of Outpost on iPhone with fictional projects and chat history.*

## Features

### Work with Codex

- **Real-time progress** — Follow streamed replies, commands, tool calls and subagent activity as they happen.
- **[Voice mode](#talk-to-codex)** — Talk through a change with Codex and ask it to work on the current project. Use the waveform for a conversation or the microphone for on-device dictation.
- **Approvals and steering** — Review permission requests, answer questions and redirect a running task. Queue follow-ups while Codex works.
- **Plans and goals** — Review a plan, follow completed steps and pause or resume a long-running goal. Track its progress and token budget.
- **Composer and model controls** — Attach images and files, mention skills and choose a model, reasoning effort and access permissions. Enable Fast Mode on supported models.
- **Live Activities** — Check task status on the Lock Screen or Dynamic Island and jump back into the chat.
- **OpenCode** — With OpenCode set up on your Mac, choose it when starting a chat and select an available OpenCode model.

### Work on your project

- **[Multiple terminal sessions](#use-the-terminal)** — Run a build in one shell and inspect logs in another. Keep a terminal open alongside the chat and reconnect to running shells after a disconnect. Requires the optional Mac terminal helper and separate permission.
- **File browsing and previews** — Browse the project's folders on your Mac or open a file linked in a reply to inspect source code, text and images.
- **Git and code review** — Inspect diffs, revert changes, switch branches, commit, push and open pull requests.
- **Worktrees** — Start parallel tasks from a branch of your choice and move a chat between a worktree and your local checkout.
- **Project organisation** — Group chats by project and [reconnect them to a moved or renamed folder](#relocate-a-project-folder) without losing their history.

### Stay connected

- **Local-first connections** — [Pair by QR code](#pair-your-iphone) over Wi-Fi or use [your existing VPN](#use-outpost-away-from-home) when away. Messages between your phone and the Mac bridge are encrypted end to end after pairing. The relay runs on your Mac.
- **Multiple Macs** — Switch between paired Macs without scanning a new code each time.
- **Reconnection** — Catch up on running tasks after sleep, an app restart or a network change.
- **Adaptive layouts** — Outpost adapts to the space available on iPhone, iPhone Duo and iPad. In wider windows, keep the project sidebar open alongside your conversation.

## What you'll need

Outpost is built from source. Choose [guided setup with Codex](#set-up-with-codex) or [manual installation](#install-manually), then [pair your iPhone](#pair-your-iphone).

- **Mac** — Apple silicon, macOS 14 or later, and the full Xcode app. We tested with Xcode 27.2. Your Xcode version may require a newer macOS.
- **Build tools** — Git, Node.js 18 or later, and npm. The optional terminal also needs Zig 0.17.0.
- **Codex** — Install [Codex CLI](https://github.com/openai/codex) on your Mac and run `codex login` to sign in.
- **iPhone** — iOS 18.6 or later, on the same trusted network as your Mac for initial pairing.
- **Signing** — An Apple development team that can sign the iPhone app and widget and provision Push Notifications and Sign in with Apple for the app. The Mac build supports Developer ID or local ad hoc signing.

**Clone the repository with Git.** The Mac build uses `git ls-files` to package the bridge and relay. GitHub’s **Download ZIP** omits the Git metadata that step needs.

## Set up with Codex

Paste this prompt into Codex on your Mac. If you haven’t cloned the repository yet, Codex can do that for you.

```text
Help me install Outpost on this Mac and my iPhone. If we're already in
the Outpost checkout, use it. Otherwise, clone the repository from
https://github.com/michaeltyson/Outpost.git and use that checkout.

Read AGENTS.md and the manual install section of README.md. Check the
prerequisites and look for an existing bridge or companion app.
Preserve any existing pairing and ask before replacing an installation.

Start with home Wi-Fi. Ask whether I want the optional terminal before
building. Build both apps from this checkout, keep signing settings out
of Git, and verify both builds before installing. Confirm which iPhone
to use if more than one is available. Don't publish or push anything.

Walk me through signing, permissions and QR pairing. Keep credentials
and pairing codes private. Help me verify a live chat over direct Wi-Fi.
```

## Install manually

Clone Outpost in Terminal. If you already have a checkout, start in its root directory and skip this step.

```sh
git clone https://github.com/michaeltyson/Outpost.git
cd Outpost
```

### 1. Build the Mac app

The [build script](Outpost/scripts/build-menubar-release.sh) uses a **Developer ID Application** certificate if exactly one is available. If you have several, set `OUTPOST_SIGN_IDENTITY` to the fingerprint of the one you want. For a local build without Developer ID, run this first in the same Terminal window. macOS may ask for permissions again after updates.

```sh
export OUTPOST_SIGN_IDENTITY=-
```

Run **one** of the following commands. The script creates a new output directory. If `output` already exists, use a fresh name here and in step 3.

**Chat, Git and project access**

```sh
Outpost/scripts/build-menubar-release.sh output
```

**Include the resumable terminal** (requires Zig 0.17.0)

```sh
zig version
OUTPOST_INCLUDE_TERMINAL=1 Outpost/scripts/build-menubar-release.sh output
```

The terminal build fetches a pinned Ghostty source revision. If Zig isn’t on your path, set `ZIG` to the absolute path of the 0.17.0 executable. Including the helper leaves shell access off until you explicitly allow it after pairing.

### 2. Install the iPhone app

1. Open `Outpost/Outpost.xcodeproj` in Xcode. Select the **Outpost** scheme.
2. Under **Signing & Capabilities**, select your team for **Outpost** and **OutpostWidget**. Give the app a unique bundle identifier, such as `com.example.myoutpost`, and append `.widget` for the widget. Use your own identifiers and keep them consistent across updates.
3. Choose your iPhone as the run destination. Follow Xcode's device trust and Developer Mode prompts, then choose **Product → Run**. Leave your personal signing changes out of commits.

If signing fails, check the provisioning error for **both** targets. A team that can't provision Push Notifications and Sign in with Apple won't be able to sign the project as configured.

### 3. Open Outpost

For a fresh install, move `output/OutpostMenuBar.app` into **Applications** and open it. Leave the app there so Outpost can start at login.

If setup finds an existing installation, use the original app to manage your pairing. Don't delete its settings or start a second copy.

## Pair your iPhone

1. Open Outpost on your Mac. In the menu bar, choose the Wi-Fi or Ethernet connection that reaches your iPhone and click **Start Outpost**.
2. Choose **At home**, then **Pair iPhone**. In Outpost on your iPhone, tap **Scan QR Code** and scan the code on your Mac. Allow camera and Local Network access when prompted. Keep the code private.
3. Check that the Mac menu shows **Direct Wi-Fi**. Open a project on the phone and ask Codex to summarize its README.

**Before leaving home**, choose **Project folders → Add project folder…** on the Mac. Select a project you use, approve any folder prompts and click **Check again**. Outpost checks read access at startup. This list doesn't limit which folders Codex can use.

## What pairing allows

The Mac companion runs the bridge and relay locally. After pairing, the iPhone and bridge encrypt messages end to end. The relay can see connection metadata and handshake messages. Codex still sends requests to your configured model provider.

Keep the QR code private. Anyone who scans a valid code can pair a phone and use Codex with the access it has on your Mac. The phone remembers the Mac for future connections. [Terminal access](#use-the-terminal) requires separate permission and lets the phone run shell commands as your Mac user.

## Use Outpost away from home

Keep the Mac awake and connected. Start with a working local pairing and an existing IPv4 VPN between the Mac and iPhone. Outpost doesn't configure the VPN or need its private keys.

1. Connect both devices to the VPN while the iPhone is still on home Wi-Fi. In the Mac menu choose **Set up remote access**. During first pairing, the equivalent choice is **At home and away**.
2. Select the Mac's tunnel address, enter the iPhone's VPN address and choose the provider label. Use the addresses inside the tunnel. Keep Outpost open on the iPhone during **Check connection**. Before pairing, use **Check Mac setup**.
3. On the iPhone, turn Wi-Fi off, keep the VPN connected and choose **Settings → Remote access → Test connection**. Turn Wi-Fi back on and confirm the Mac reports **Direct Wi-Fi** again with **Prefer direct Wi-Fi** enabled.

## Talk to Codex

Native voice mode is experimental and available by default. Build both the Mac companion and the iPhone app from this checkout. Tap the waveform in a Codex chat or a new draft. The microphone button still dictates text on the phone.

- Voice uses the Mac’s signed-in Codex daemon for setup. The iPhone sends audio directly to OpenAI over WebRTC. The conversation can use your thread and workspace context. Your unsent draft stays unsent.
- **Mute** silences outgoing speech while you listen. **End voice call** closes audio. Use the separate task stop button to interrupt coding work. Approvals stay in the chat.
- Stay in the chat with Outpost in the foreground. Leaving the chat, disconnecting a headset or losing the connection can end the call. Tap the waveform to start again.
- If setup fails, check microphone access, Mac connectivity and whether the network permits WebRTC. A Desktop-only mirror or a thread in use by another voice session may need to be reopened on the phone. OpenCode chats do not support Codex voice.

The [implementation and verification plan](Docs/codex-voice-mode.md) lists the remaining device checks.

## Relocate a project folder

After moving or renaming a folder on your Mac, wait for its chats to finish. On the phone, press and hold the old sidebar folder, choose **Relocate Folder…**, open the new location and tap **Use**. Check both paths and tap **Relocate**.

Use an updated Mac companion and local Codex runtime. Close chats in the folder first. If Codex still has a chat loaded, wait for it to release the chat before retrying. The Mac resumes each matching chat without starting a turn, checks its working directory and runtime workspace roots, and verifies the saved chat list and project registration. Codex keeps the original chat IDs and history. The bridge also saves verified routes in its local state directory so another phone can use them.

This applies to the exact folder. Subfolders, separate worktrees, files and open shells stay where they are. If interrupted, refresh and repeat the same move. Some chats may already have moved. The Mac retains their IDs for verification on retry.

## Use the terminal

If you built the Mac app with terminal support, choose **Allow Terminal…** in the Mac menu after pairing. This grants the paired phone shell access as your Mac user. The thread's folder is a starting directory, not a security boundary.

Open a thread and tap the terminal icon. Run `pwd` to check the folder and `echo $$` to see the shell's process ID. Close the app, reopen the same thread and check the ID again. The Mac host keeps the shell running across phone disconnects. Logging out of the Mac, rebooting or stopping the terminal host can end the session.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Mac setup can't find Codex | Verify the CLI works under the same Mac user as the menu bar app. Refresh setup after installation. |
| The QR code scans but the phone won't connect | Check Local Network permission, the selected Mac interface and whether your Wi-Fi isolates clients. Scan a fresh code if it expired. |
| A project stalls while you're away | Check the Mac for a hidden permission prompt. Use **Project folders → Check again** before leaving home. |
| The terminal permission is missing | Check that the iPhone is paired and the Mac app was built with `OUTPOST_INCLUDE_TERMINAL=1`. |
| Codex asks for approval on the phone | **Approve for me** uses Codex's reviewer. Requests that still reach the phone require an explicit response. |

## For developers

Want to adapt Outpost for your own installation? See the [architecture and local development guide](CONTRIBUTING.md#how-the-mac-app-works).

## License and attribution

The original software is copyright 2025–2026 Emanuele Di Pietro. Michael Tyson modified it for Outpost. See the [modification notices](NOTICE). The project is distributed under the [Apache License 2.0](LICENSE). This fork changes the app identity, artwork, signing configuration and local setup, and adds VPN routing and a resumable terminal.

The [upstream snapshot](https://github.com/Emanuele-web04/remodex/tree/c06dcb16a7059603a41e26a2cb4a81b6d4b5514d) is the starting point for this fork. Bundled third-party components retain their own licences. See the [licences and icon credits](Outpost/Outpost/Resources/Licenses/) for Ghostty, Mermaid, Geist, JetBrains Mono and the icon sets.
