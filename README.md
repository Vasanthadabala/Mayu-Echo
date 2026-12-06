# Mayu Echo

A native macOS app for chatting with AI models and letting an agent work on your code. Models
can run on your Mac (MLX or llama.cpp), on a local server such as Ollama or LM Studio, or
through any OpenAI- or Anthropic-compatible API.

## Features

**Chat and Code.** The sidebar has two sides. **Chat** holds ordinary conversations, which you
can pin and sort into folders. **Code** holds projects (folders on your Mac) and the chats that
work on them.

**Models**
- **On this Mac:** MLX models from Hugging Face, and GGUF models through llama.cpp. Download,
  load and unload them on the Models screen. These are built in, or add any MLX repository or
  `.gguf` file:

  | Model | Engine | Download | For Macs with |
  | --- | --- | --- | --- |
  | Qwen3.5 4B | MLX | 3.1 GB | 8 GB+ |
  | Qwen3.5 9B | MLX | 6.0 GB | 16 GB+ |
  | Qwen3.8 27B | MLX | 16 GB | 32 GB+ (best answers) |
  | Qwen3.6 35B-A3B | MLX | 20 GB | 32 GB+ (fastest of the large ones) |
  | Qwen3 4B Instruct | llama.cpp | 2.5 GB | 8 GB+ |
  | Qwen3 Coder 30B-A3B | llama.cpp | 18.6 GB | 32 GB+ |

  MLX models think before answering only at High Intelligence and above. Thinking can take most
  of a reply's time, so Low and Medium answer straight away. GGUF models think as their own
  template says; Intelligence only changes how long their replies can be.

  The context window, how much a model can keep in mind at once, depends on your Mac's memory.
  On Auto, Mayu Echo picks the most that fits, up to 32K for MLX models and 16K for GGUF models.
  To choose a size yourself, up to 128K, go to Settings › Context › Context window. It says what
  Auto gives each model, and warns when a size may not fit. Bigger windows take longer to read
  before each reply.
- **Servers on this Mac:** Mayu Echo finds Ollama, LM Studio, the llama.cpp server, vLLM and Jan
  when they're running.
- **APIs:** choose Add › API…, pick a provider and paste your key. Mayu Echo lists the
  models that key can use:
  - **OpenRouter:** its free models.
  - **Google Gemini:** a key from Google AI Studio.
  - **Vertex AI:** a Vertex AI API key, or a service account key (the JSON file from the
    Cloud console; the account needs the Vertex AI User role). With an API key, the project
    is found from the key. With a service account, Mayu Echo signs in and renews the
    hour-long access token itself.
  - **OpenAI** and **Anthropic:** a key from their consoles.
  - **Other:** any service that speaks the OpenAI Chat Completions, OpenAI Responses or
    Anthropic Messages format.

**The web.** Models that can use tools can search Google (`web_search`) and open pages
(`fetch_url`), in every chat and mode, and link the pages they used. Searches go through your
Gemini API or Vertex AI connection, with Gemini's Grounding with Google Search, so the web is
offered only when you have one, and Google counts searches toward that connection's usage.
(Google's own search API takes no new customers and ends on 1 January 2027.) Pages on your Mac
or local network are never opened. Turn it off in Settings › Agent.

**Pictures.** Ask for an image in any chat and the model draws it: it calls a `generate_image`
tool, and the picture appears in the chat with Save, Copy and Open in Preview. Ask for a change and it edits the last picture. Pictures are drawn by
your Google Gemini or Vertex AI connection (or OpenAI, if you have no Google one), and your
provider charges for each one. There's nothing to set: Low and Medium Intelligence use the fast
image model, and High and above use the best one. SVG that a model writes is shown as a picture too, with a
button to download it.

**Settings** (⌘, or Settings at the bottom of the sidebar) opens over the window:
sections on the left with a search field, and each setting with what it does on the
right.

**Model, Intelligence and mode.** They're under the message box. Each chat keeps its own model,
Intelligence and mode, so changing them in one chat doesn't change the others. New chats start
with the ones you chose last, and new chats in a project with the ones you chose for that project. The model menu lists the
four models you used most recently (press 1–4 while it's open), with Intelligence (Low, Medium,
High or Max) and every other model in submenus. Higher Intelligence gives more thorough
answers, but replies take longer and use more tokens. Replies can be up to 8K, 32K, 64K or 128K
tokens long, and each level says what it does for the chosen model: Gemini's thinking stops at
high, so Max is the same as High there.

**Details.** The list button in the toolbar (⌥⌘I) shows a chat's details on the right:
how full the context window is (with what fills it) and the files the agent wrote and
pictures it drew. In a project, it also shows the folder, Git branch, your instructions, the
terminal switch, and the uncommitted changes. Tasks shows this chat's work, like Claude's
background tasks: what's running, named for the step it's on, with how long it has taken and a
stop button, and the commands that finished, with how many failed. Open a row to see what the
agent is doing, or a command and its output. The panel button next to it opens Changes, Files and
Terminal as tabs, each with a close button, and + opens another. The terminal (⌘J) runs commands in
the project, and remembers `cd`. Programs that take over the whole screen, like vim, don't work there.

**Agent modes.** Choose how much the agent may do on its own (⇧⇥ cycles through them, or press
1–5 in the mode menu):

| Mode | What it does |
| --- | --- |
| Ask | Read-only: answers questions, never changes files |
| Plan | Read-only: researches the project and writes a plan for you to approve |
| Manual | Asks you to approve every edit and command |
| Accept edits | Applies edits automatically, asks before commands |
| Auto | Applies edits automatically; commands follow your confirmation setting |

The agent can read, list, find and search files, edit them, run terminal commands, and keep a
to-do list for longer tasks. It keeps going until the task is done or you stop
it (⌘.). It stops by itself only if it makes the same request three times in a row, and pauses
after 200 steps so nothing runs forever. If a reply stops just before the step it said it would
take ("Let me search the file:") without taking it, or its tool call can't be read, the agent is
asked to carry on, up to three times a turn.

**Helper agents.** For big jobs that split into independent parts, like scanning the whole
project for memory and performance problems, the agent can run up to 6 helper agents at the same
time, like Claude Code's subagents. Each helper starts fresh, can only read the project, uses at
most Medium Intelligence, and sends back a short report with file paths and line numbers. The
agent then combines the reports. Helpers show up in Tasks while they work, and their reports stay
under Finished. They need an API model, since a model on this Mac writes one reply at a time, and
they use more tokens in total. Turn them off in Settings › Agent › Helper agents.

Commands that could do damage (deleting files, force-pushing,
publishing packages and so on) always ask first, even in Auto. Other commands can be allowed
ahead of time in Settings › Agent. After editing, the agent can build the project and fix any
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
`.cursor/rules`. Your own instructions for every chat go in Settings › Instructions.

**Project panels.** Review Changes (⇧⌘G) shows the project's uncommitted changes. From there
you can stage, discard and commit them, and have the model write the commit message. Browse
Files (⇧⌘E) shows the project's files. Each of your messages is a checkpoint: restoring one
puts the chat back to before that message and undoes the agent's edits since then. What
terminal commands changed can't be undone, and files changed outside the agent are left alone.

**Long chats.** When a chat nearly fills the model's context window, Mayu Echo summarizes the
earlier messages before the next reply, like Claude and ChatGPT. Your message shows right away,
the summary goes in just above it, and the reply carries on from there. Nothing is deleted from the
chat. To summarize sooner, use `/compact`. If you turn off Settings › Context › Summarize
automatically, older tool results and then the oldest messages are left out of requests instead.
Click the ring under the message box to see how full the context window is.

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
| ⌘J | Show the terminal |
| ⌥⌘I | Show chat details |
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
- **API keys**, and Vertex AI service account keys, are in your keychain.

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
