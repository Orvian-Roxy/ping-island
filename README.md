<h1 align="center">
  <img src="docs/images/ping-island-icon.svg" width="64" height="64" alt="Ping Island app icon" valign="middle">&nbsp;
  Ping Island
</h1>
<p align="center">
  <b>AI coding session monitor for the macOS menu bar</b><br>
  <a href="https://erha19.github.io/">Website</a> •
  <a href="#installation">Install</a> •
  <a href="#features">Features</a> •
  <a href="#supported-tools">Supported Tools</a> •
  <a href="#build-from-source">Build</a> •
  <a href="docs/privacy-policy.md">Privacy</a><br>
  English | <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="https://github.com/erha19/ping-island/releases">
    <img src="https://img.shields.io/github/v/release/erha19/ping-island?display_name=tag&style=flat-square" alt="Latest release">
  </a>
  <a href="https://github.com/erha19/ping-island/releases">
    <img src="https://img.shields.io/github/downloads/erha19/ping-island/total?style=flat-square" alt="Release downloads">
  </a>
  <img src="https://img.shields.io/badge/macOS-14%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Swift-6.1-FA7343?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.1">
  <img src="https://img.shields.io/badge/License-Apache%202.0-4F46E5?style=flat-square" alt="Apache 2.0 license">
</p>

<p align="center">
  <img src="docs/images/notch-panel.png" width="480" alt="Ping Island preview">
</p>

<p align="center">
  <sub>Watch active coding sessions, answer follow-up questions, and jump back to the right terminal or IDE window.</sub>
</p>

<p align="center">
  <img src="docs/images/mascots/claude.gif" width="36" alt="Claude mascot" title="Claude Code">&nbsp;
  <img src="docs/images/mascots/codex.gif" width="36" alt="Codex mascot" title="Codex">&nbsp;
  <img src="docs/images/mascots/gemini.gif" width="36" alt="Gemini CLI mascot" title="Gemini CLI">&nbsp;
  <img src="docs/images/mascots/hermes.gif" width="36" alt="Hermes Agent mascot" title="Hermes Agent">&nbsp;
  <img src="docs/images/mascots/qwen.gif" width="36" alt="Qwen Code mascot" title="Qwen Code">&nbsp;
  <img src="docs/images/mascots/kimi.gif" width="36" alt="Kimi CLI mascot" title="Kimi CLI">&nbsp;
  <img src="docs/images/mascots/openclaw.gif" width="36" alt="OpenClaw mascot" title="OpenClaw">&nbsp;
  <img src="docs/images/mascots/cursor.gif" width="36" alt="Cursor mascot" title="Cursor">&nbsp;
  <img src="docs/images/mascots/qoder.gif" width="36" alt="Qoder mascot" title="Qoder">&nbsp;
  <img src="docs/images/mascots/codebuddy.gif" width="36" alt="CodeBuddy mascot" title="CodeBuddy">&nbsp;
  <img src="docs/images/mascots/copilot.gif" width="36" alt="GitHub Copilot mascot" title="GitHub Copilot">
</p>
<p align="center">
  <sub>Claude Code · Codex · Gemini CLI · Hermes Agent · Qwen Code · Kimi CLI · OpenClaw · Cursor · Qoder · CodeBuddy · GitHub Copilot</sub>
</p>

## What is Ping Island?

Ping Island is a macOS menu bar app that expands into a compact session surface when your coding agents need attention. It listens to Claude-style hooks, Codex hooks, Gemini CLI hooks, Hermes Agent plugin hooks, Qwen Code hooks, Kimi CLI hooks, OpenClaw internal hooks, the Codex app-server, and compatible IDE integrations so approvals, input requests, completions, and session summaries show up without babysitting terminal tabs.

## Features

- **Attention-first UI** - Stay compact until a session needs approval, input, review, or intervention.
- **Act from the notch** - Approve tools, deny requests, and answer follow-up prompts without hunting through tabs.
- **Auto-approve** - Turn on per-session auto-approval for Claude Code and Codex (including Codex Desktop auto mode).
- **One-click return** - Jump back to the right iTerm2, Ghostty, Terminal.app, tmux pane, or IDE window.
- **SSH remote support** - Bootstrap a remote PingIslandBridge over SSH, forward remote Codex app-server activity, and keep remote terminal activity visible in the same local Island UI.
- **Multi-agent coverage** - Track Claude Code, Codex, Gemini CLI, Hermes Agent, Qwen Code, Kimi CLI, OpenClaw, Cursor, Qoder, CodeBuddy, GitHub Copilot, and other compatible sessions in one place.
- **Custom sounds** - Pick per-event macOS sounds or import local sound packs.
- **Custom mascots** - Give each client its own animated mascot override.

<a id="supported-tools"></a>
## Supported Tools

<p align="center">
  <img src="docs/images/ping-island-mascot-poster.png" width="960" alt="Ping Island supported tools poster">
</p>

| Tool | Hook Config | Notes |
|------|-------------|-------|
| Claude Code | `~/.claude/settings.json` | Managed hooks + bridge launcher |
| Codex CLI | Hook events + app-server | CLI hooks, live WebSocket threads, rollout fallback |
| Gemini CLI | `~/.gemini/settings.json` | Regex-based hook matchers |
| Hermes Agent | `~/.hermes/plugins/ping_island/` | Plugin-based `ctx.register_hook()` integration |
| Qwen Code | `~/.qwen/settings.json` | Official event names, capybara mascot |
| Kimi CLI | `~/.kimi/config.toml` | TOML `[[hooks]]` entries, keyboard-orb mascot |
| OpenClaw | `~/.openclaw/hooks/` + transcripts | Internal hooks + session log backfill |
| Cursor | VS Code-compatible extension | IDE focus extension |
| Qoder | `~/.qoder/settings.json` | Separate IDE/CLI profiles |
| CodeBuddy | `~/.codebuddy/settings.json` | Separate IDE/CLI profiles |
| GitHub Copilot | VS Code-compatible extension | IDE focus extension |

SSH support is a core workflow. Ping Island can bootstrap a bridge onto a remote macOS or Linux host, rewrite remote hook configs, and forward remote events back into the local menu-bar UI.

<a id="installation"></a>
## Installation

### Homebrew Cask

```bash
brew tap erha19/tap
brew install --cask ping-island
```

### Download a Release

1. Visit [Releases](https://github.com/erha19/ping-island/releases).
2. Download the latest DMG.
3. Move `Ping Island.app` into your Applications folder.

> On first launch, macOS may ask you to confirm the app or grant Accessibility / Apple Events permissions.

<a id="build-from-source"></a>
### Build from Source

Requires macOS 14+ and Xcode with Swift 6.1+.

```bash
git clone https://github.com/erha19/ping-island.git
cd ping-island

# Debug build
xcodebuild -project PingIsland.xcodeproj -scheme PingIsland -configuration Debug build

# Release build
xcodebuild -project PingIsland.xcodeproj -scheme PingIsland -configuration Release build

# Unsigned package for local testing
./scripts/package-unsigned.sh
```

## Testing

```bash
# Full regression
./scripts/test.sh

# Prototype tests only
swift test --package-path Prototype

# App unit tests
xcodebuild -project PingIsland.xcodeproj -scheme PingIsland -configuration Debug CODE_SIGNING_ALLOWED=NO test -only-testing:PingIslandTests
```

## Requirements

- macOS 14.0 or later
- Best experience on MacBooks with a notch, but external displays are supported too

## License

Apache 2.0 - see [LICENSE.md](LICENSE.md).
