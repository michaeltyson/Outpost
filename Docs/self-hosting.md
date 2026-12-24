<!-- Modified by Michael Tyson for Outpost. -->

# Running Outpost locally

## What you need

- a Mac with Node.js 18 or later, npm and a signed-in Codex CLI
- an iPhone with an Outpost build installed
- both devices on the same local network

## Start everything locally

If the installed Mac companion is running, use its menu to pair instead. For development without the companion, run this from the repository root and leave the terminal open.

```sh
./run-local-outpost.sh
```

What this does:

- starts a local relay on your machine
- starts the Outpost bridge
- prints a pairing QR code for first-time trust bootstrap or recovery

Then:

1. Open the iPhone app
2. Scan the QR code from inside the app
3. Start a thread and send a message
4. On later launches, let the app try trusted reconnect before scanning again

## If your iPhone cannot reach the default hostname

Pass a hostname or IP address that the phone can actually reach:

```sh
./run-local-outpost.sh --hostname 192.168.1.10
```

## Health check

By default the local relay listens on port `9000`.

From the same Mac:

```sh
curl http://127.0.0.1:9000/health
```

You should get:

```json
{"ok":true}
```
