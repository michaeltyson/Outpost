<img src="Outpost/Outpost/Assets.xcassets/AppLogo.imageset/Outpost.svg" width="88" alt="Outpost lookout tower">

# Outpost

Use Codex on your Mac from your iPhone. Start a task at your desk, follow the changes from the couch, answer an approval request, or steer the next step while you're away. Your projects and running processes stay on the Mac.

Install Outpost on your Mac and iPhone, then scan a QR code to pair them over Wi-Fi. You can add [remote access](#use-outpost-away-from-home) with an existing VPN or [open a terminal](#use-the-terminal) in a project's working folder.

There's no Outpost account or subscription. Codex still uses your own sign-in, provider and usage limits.

## What you'll need

- An Apple silicon Mac with [Codex CLI](https://github.com/openai/codex) installed and signed in.
- An iPhone running iOS 18.6 or later on the same trusted network.
- Xcode and an Apple development team that can sign the iPhone app and widget.

Outpost is built from source. Codex can handle the build and guide you through the steps that need your approval.

## Set up with Codex

```text
Help me install Outpost on this Mac and my iPhone. If we're already in
the Outpost checkout, use it. Otherwise, ask me for the GitHub URL of
the Outpost repository and clone it for me. Verify that the checkout is Outpost.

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

## Pair your iPhone

1. Open Outpost on your Mac. In the menu bar, choose the Wi-Fi or Ethernet connection that reaches your iPhone and click **Start Outpost**.
2. Choose **At home**, then **Pair iPhone**. Scan the code in Outpost on your phone. Allow camera and Local Network access when prompted. Keep the code private.
3. Check that the Mac menu shows **Direct Wi-Fi**. Open a project on the phone and ask Codex to summarize its README.

**Before leaving home**, choose **Project folders → Add project folder…** on the Mac. Select a project you use, approve any folder prompts and click **Check again**. Outpost checks read access at startup. This list doesn't limit which folders Codex can use.

## Install manually

<details>
<summary>Build and sign both apps yourself</summary>

### 1. Build the Mac app

Use an Apple silicon Mac running macOS 14 or later with a compatible full Xcode installation. We use Xcode 27.2 for the iOS 27.1 SDK APIs. You'll also need Git, Node.js 18 or later and npm. Run `codex login` if you haven't signed in yet.

From the repository root, run **one** of the following commands. The [build script](Outpost/scripts/build-menubar-release.sh) creates the output directory, so choose a fresh name if `output` already exists.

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

The script automatically selects a unique **Developer ID Application** identity. If you have several, set `OUTPOST_SIGN_IDENTITY` to the desired certificate fingerprint. For a temporary local build without Developer ID, prefix the build command with `OUTPOST_SIGN_IDENTITY=-`. Ad hoc builds may trigger fresh macOS permission prompts after updates. Mac signing is separate from iPhone provisioning.

### 2. Install the iPhone app

1. Open `Outpost/Outpost.xcodeproj` in Xcode. Select the **Outpost** scheme.
2. Under **Signing & Capabilities**, select your team for **Outpost** and **OutpostWidget**. Give the app a unique bundle identifier, such as `com.example.myoutpost`, and append `.widget` for the widget. Use your own identifiers and keep them consistent across updates.
3. Choose your iPhone as the run destination. Follow Xcode's device trust and Developer Mode prompts, then choose **Product → Run**. Leave your personal signing changes out of commits.

If signing fails, check the provisioning error for **both** targets. A team that can't provision Push Notifications and Sign in with Apple won't be able to sign the project as configured.

### 3. Open Outpost

For a fresh install, move `output/OutpostMenuBar.app` into **Applications** and open it. Leave the app there so Outpost can start at login. Follow [Pair your iPhone](#pair-your-iphone).

If setup finds an existing installation, use the original app to manage your pairing. Don't delete its settings or start a second copy.

</details>

## Use Outpost away from home

Keep the Mac awake and connected. Start with a working local pairing and an existing IPv4 VPN between the Mac and iPhone. Outpost doesn't configure the VPN or need its private keys.

1. Connect both devices to the VPN while the iPhone is still on home Wi-Fi. In the Mac menu choose **Set up remote access**. During first pairing, the equivalent choice is **At home and away**.
2. Select the Mac's tunnel address, enter the iPhone's VPN address and choose the provider label. Use the addresses inside the tunnel. Keep Outpost open on the iPhone during **Check connection**. Before pairing, use **Check Mac setup**.
3. On the iPhone, turn Wi-Fi off, keep the VPN connected and choose **Settings → Remote access → Test connection**. Turn Wi-Fi back on and confirm the Mac reports **Direct Wi-Fi** again with **Prefer direct Wi-Fi** enabled.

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

Outpost is an independently maintained fork of [Remodex](https://github.com/Emanuele-web04/remodex), copyright 2025–2026 Emanuele Di Pietro. The project is distributed under the [Apache License 2.0](LICENSE). This fork changes the app identity, artwork, signing configuration and local setup, and adds VPN routing and a resumable terminal.

The [upstream snapshot](https://github.com/Emanuele-web04/remodex/tree/c06dcb16a7059603a41e26a2cb4a81b6d4b5514d) is the starting point for this fork. Bundled third-party components retain their own licences. See the [licences and icon credits](Outpost/Outpost/Resources/Licenses/) for Ghostty, Mermaid, Geist, JetBrains Mono and the icon sets.
