<!-- Modified by Michael Tyson for Outpost. -->

# Working on Outpost

Outpost is local-first. See [CONTRIBUTING.md](CONTRIBUTING.md) for architecture and development setup, and [README.md](README.md) for installation.

## Verification

- For bridge or relay changes, run `npm test` in `bridge/` or `relay/` respectively.
- The installed Mac companion runs a bundled bridge. Check which copy you're testing before starting another process.
- Run Xcode tests only when explicitly requested.

## Repository conventions

- Keep pairing credentials and live session IDs out of logs. Keep personal signing settings out of Git.
- Use the configured build number for development and device installs. Change it only for releases.
- Review the staged diff and commit verified changes separately from unrelated work.
- Keep `AGENTS.md` and `CLAUDE.md` identical.
