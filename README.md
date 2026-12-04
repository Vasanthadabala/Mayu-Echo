# Mayu Echo

A native macOS app for chatting with AI models and letting an agent work on your code. Models
can run on your Mac (MLX or llama.cpp), on a local server such as Ollama or LM Studio, or
through any OpenAI- or Anthropic-compatible API.

## Features

**Chat and Code.** The sidebar has two sides. **Chat** holds ordinary conversations, which you
can pin and sort into folders. **Code** holds projects (folders on your Mac) and the chats that
work on them.

**Models**
- **On this Mac:** MLX models from Hugging Face (Qwen2.5 Coder 7B and 14B are built in, or add
  any MLX repository), and GGUF models through llama.cpp (Llama 3.2 3B and Qwen2.5 Coder 7B are
  built in, or add a `.gguf` file from disk). Download, load and unload them on the Models screen.
- **Servers on this Mac:** Mayu Echo finds Ollama, LM Studio, the llama.cpp server, vLLM and Jan
  when they're running.
- **APIs:** connect any provider that speaks the OpenAI Chat Completions, OpenAI Responses or
  Anthropic Messages format. OpenRouter's free models can be set up from a list.

**Agent modes.** Choose how much the agent may do on its own (⇧⇥ cycles through them):

| Mode | What it does |
| --- | --- |
| Ask | Read-only: answers questions, never changes files |
| Plan | Read-only: researches the project and writes a plan for you to approve |
| Manual | Asks you to approve every edit and command |
| Accept edits | Applies edits automatically, asks before commands |
| Auto | Applies edits automatically; commands follow your confirmation setting |

The agent can read, list, find and search files, edit them, run terminal commands, and keep a
to-do list for longer tasks. Commands that could do damage (deleting files, force-pushing,
publishing packages and so on) always ask first, even in Auto. Other commands can be allowed
ahead of time in Settings → Agent. After editing, the agent can build the project and fix any
errors it caused.

**Slash commands.** Type `/` in the message box:

| Command | What it does |
| --- | --- |
| `/plan`, `/ask`, `/agent` | Switch to Plan, Ask or Manual mode |
| `/review` | Review uncommitted changes for bugs |
| `/fix` | Find and fix a bug or build error |
| `/explain` | Explain code or how something works |
| `/test` | Write tests |
| `/init` | Create an `AGENTS.md` with instructions for this project |
| `/terminal` | Run a shell command yourself |
| `/compact` | Summarize the chat to free up context |
| `/clear` | Delete every message in this chat |

A project can add its own: each `.md` file in `.mayu/commands`, `.cursor/commands` or
`.claude/commands` becomes a command, and `$ARGUMENTS` in it is replaced with what you type
after the command.

**Mentions.** Type `@` to add a file, a folder or a web page to your message. `@File.swift:10-20`
adds certain lines, and `@diff` adds the project's uncommitted changes. You can also attach
images and text files.

**Project rules.** The agent follows the first of `AGENTS.md`, `CLAUDE.md`, `.cursorrules` and
`.mayurules` it finds at the project root, plus the rule files in `.mayu/rules` and
`.cursor/rules`. Your own rules for every chat go in Settings → Rules.

**Project panels.** Review Changes (⇧⌘G) shows the project's uncommitted changes. From there
you can stage, discard and commit them, and have the model write the commit message. Browse
Files (⇧⌘E) shows the project's files. Each of your messages is a checkpoint: restoring one
puts the chat back to before that message and undoes the agent's edits since then. What
terminal commands changed can't be undone, and files changed outside the agent are left alone.

**Long chats.** When a chat no longer fits in the model's context, older tool results and then
the oldest messages are left out of requests. Nothing is deleted from the chat. Use `/compact`
to keep a summary instead.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘N / ⇧⌘N | New chat / new window |
| ⌘K | Search chats |
| ⌘1 / ⌘2 | Switch to Chat / Code |
| ⌘[ / ⌘] | Go back / forward |
| ⌘L | Go to the message box |
| ⌥⌘↑ / ⌥⌘↓ | Previous / next chat |
| ⇧⌘G | Review changes |
| ⇧⌘E | Browse files |
| ⌘. | Stop the agent |
| ↩ / ⇧↩ | Send (or queue while the agent is busy) / new line |
| ⇧⇥ | Switch agent mode |

## Requirements

- A Mac with Apple silicon. MLX only runs on Apple silicon, and builds are arm64 only.
- macOS 26.4 or later.
- Xcode 27.2 or later, to build it.

## Building and running

1. Open `Mayu Echo.xcodeproj` in Xcode. Swift packages resolve on their own.
2. Under the **Mayu Echo** target → Signing & Capabilities, choose your team.
3. Run the **Mayu Echo** scheme.

Run the unit tests serially:

```bash
xcodebuild test -project "Mayu Echo.xcodeproj" -scheme "Mayu Echo" \
  -destination 'platform=macOS,arch=arm64' -skipMacroValidation \
  -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
  -only-testing:"Mayu EchoTests"
```

## Making a DMG

Sign the app with your **Apple Development** certificate, never ad-hoc (`CODE_SIGN_IDENTITY=-`).
With Hardened Runtime on, macOS only loads the bundled `llama.framework` if it and the app have
the same Team ID. An ad-hoc build passes `codesign --verify` but fails at launch with "Mayu Echo
cannot be opened because of a problem".

```bash
xcodebuild build -project "Mayu Echo.xcodeproj" -scheme "Mayu Echo" -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/DerivedData -skipMacroValidation \
  ARCHS=arm64 CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
```

`CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO` leaves out the debugging entitlement, but it also drops
the sandbox entitlements. Sign the app again with them: put
`com.apple.security.app-sandbox`, `com.apple.security.files.user-selected.read-write` and
`com.apple.security.network.client`, each set to true, in a plist such as
`.build/release.entitlements`. Then:

```bash
APP=".build/DerivedData/Build/Products/Release/Mayu Echo.app"
codesign --force --sign "Apple Development" --options runtime \
  --entitlements .build/release.entitlements "$APP"
mkdir -p .build/stage .build/release && ditto "$APP" ".build/stage/Mayu Echo.app" && ln -s /Applications .build/stage/Applications
hdiutil create -volname "Mayu Echo" -srcfolder .build/stage -fs HFS+ -format UDZO \
  ".build/release/Mayu Echo-1.0.dmg"
```

Open the app from the mounted DMG to check that it launches before sharing it. A DMG signed
for development isn't notarized, so other Macs block it unless you sign it with a Developer ID
and notarize it.

## Where things are kept

Mayu Echo is sandboxed, so its data lives in `~/Library/Containers/com.piggylabs.Mayu-Echo/`:

- **Chats** are in a SwiftData store.
- **Downloaded models** are in `Data/Library/Application Support/Mayu Echo/AI Models` (MLX) and
  `GGUF Models` (llama.cpp).
- **API keys** are in your keychain.

Projects and `.gguf` files you add from elsewhere are reached through the sandbox's
security-scoped bookmarks, so access lasts across relaunches.

## Project layout

```
Mayu Echo/
  Mayu_EchoApp.swift  App entry point
  Item.swift   A saved chat or project (SwiftData)
  App/         Menu commands
  Core/
    AI/        Engines (MLX, llama.cpp, remote APIs), providers, models, agent, tools, context
    Files/     Attachments, file mentions and project file access
    Git/       Git client and the uncommitted-changes model
    Security/  Keychain
    Settings/  App settings
    Terminal/  Running shell commands
    Text/      Markdown, syntax highlighting, line diffs
  Features/    AI Models, Chat, Project panels, Search, Settings, Sidebar
  Shared/      Reusable views and the theme
Mayu EchoTests/    Unit and agent integration tests
Mayu EchoUITests/  Launch tests
Tools/             make-app-icon.swift, which creates the app icon
```

## Built with

- [MLX Swift](https://github.com/ml-explore/mlx-swift) and [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm)
- [LLM.swift](https://github.com/eastriverlee/LLM.swift), for llama.cpp
- [swift-transformers](https://github.com/huggingface/swift-transformers), for tokenizers
- SwiftUI and SwiftData
