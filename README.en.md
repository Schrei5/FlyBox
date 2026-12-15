# FlyBox

FlyBox is a lightweight native macOS AI-agent switcher and collaboration hub. Keep working in your existing agent apps; use FlyBox to route tasks, follow dependencies, hand off results and review progress.

This is an early 0.x local preview. It is not an official client for any third-party platform.

## Features

- Floating native desktop switcher with reorderable shortcuts and a compact rail.
- Groups with a default contact, optional verified project binding, responsibilities and native model selection.
- Direct single-member assignment with a leading `@member`, otherwise coordinator-led task planning.
- Three-column workspace with conversation and a persistent task list; filter by status, view history, safely resume, stop, or explicitly start a new attempt.
- Dependency-ordered execution, structured result receipts, project-relative artifact references and acceptance checks.
- Local checkpoints: continue only from confirmed steps, never replay an ambiguous native operation.
- Native stop controls for supported DSH, Codex and Gemini CLI connectors: match the active turn, report the native receipt, never claim cancellation without confirmation. Restart older connectors to load this capability.
- Explicit opt-in pairing, independent of desktop shortcuts.

## Build

On macOS with recent Xcode/Command Line Tools and Swift, clone this repository and run:

```sh
./build.sh
open FlyBox.app
```

The local build is ad-hoc signed, not notarized. Accessibility is optional for window minimization. See the [Chinese README](README.md) for smoke tests, onboarding and current limitations.

## Integrations

DeepSeek Harness has a desktop connector with native project binding. Codex (ChatGPT Work) and Gemini CLI are separate local integrations; their current adapters accept only unbound groups. Gemini CLI is not the Gemini desktop app, and Codex is not ordinary ChatGPT chat. Other providers can implement the [local bridge protocol](Integrations/AGENT_CONNECT.md). Real multi-platform workflows and cross-device dispatch are not yet fully validated.

## Security

FlyBox uses private same-user local files and explicit pairing, not a network listener or security sandbox. See [SECURITY.md](SECURITY.md).

[MIT License](LICENSE).
