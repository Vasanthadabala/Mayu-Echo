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
  load and unload them on the Models screen. Stop a download with the × beside its progress. These are built in, or add any MLX repository or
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

**The web.** Models that can use tools can search the web (`web_search`) and open pages
(`fetch_url`), in every chat and mode, and link the pages they used. Each chat uses only its own
connection, never another one's key: a chat with a Google model searches Google through that
connection, with Gemini's Grounding with Google Search, and Google counts the searches toward its
usage. It searches with the chat's own model, or, since not every model can search, with another
model the connection offers, found the same way as image models. Every other chat, including ones with a model on this Mac, searches DuckDuckGo from your
Mac, with no key or account. Pages are opened from your Mac, without your cookies, and pages on
your Mac or your local network are never opened. Turn the web off in Settings › Agent.

**Pictures.** Ask for an image in a chat with a Google, OpenAI or OpenRouter model and the model
draws it: it calls a `generate_image` tool, and the picture appears in the chat with Save, Copy
and Open in Preview. Ask for a change and it edits the last picture. The picture is drawn with the
chat's own connection, never another one's key, and that provider charges for each one.

Which image model draws isn't fixed in the app, and the app knows no image model names. When a
reply starts, the app asks the chat's connection which image models it offers (once a day), and
lists them in the chat model's instructions, newest first: by release date when the connection gives
one for every model, as OpenAI's does, and otherwise by the version in the name, so Gemini 3.1 Flash
Image comes before Gemini 3 Pro Image. The chat model chooses from the three newest (a preview and
its finished release count as one), since older ones draw worse, and the chat's Intelligence says
which: at Low, the one that costs least and draws fastest; at Medium, the one with better quality
at a good speed; and at High and Max, the one with the best quality, unless you ask otherwise or
name a model ("draw it with Gemini 3 Pro Image"). Intelligence also sets the picture's size and quality, so the
same model draws differently: Low draws at 1K (about 1 megapixel) with low quality, Medium at 2K
with medium quality, and High and Max at 4K with high quality. Bigger pictures take longer and cost
more. A model that can't draw that big, like an older one, draws at its own size instead. The step in the chat names
the model: "Drawing a picture with … of …" while it draws, and the model that really drew it once
it's done.

Other chats, including ones with a model on this Mac, have no image model, so they draw
illustrations, icons and diagrams as SVG instead, which the chat shows as a picture, never as code
(while it's being written, its place shows "Drawing an illustration…"), with a button to download
it. Asked for a photo, the model says it can't make one there.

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

**Selecting text.** Drag across a reply or one of your messages to select it, paragraphs and lists
included, then copy it (⌘C or right-click) or drag it into another app. Code blocks and tables have
their own copy buttons.

**Finding text.** ⌘F finds text in the chat on screen. Every place it appears is highlighted, and
the bar says how many messages have it. Return goes back through them, oldest last, and ⇧Return
comes forward again. A message found with ⌘K opens its chat at that message, with the same text
in the Find bar. ⇧⌘C copies the newest reply.

**Details.** The list button in the toolbar (⌥⌘I) shows a chat's details on the right:
how full the context window is (with what fills it) and the files the agent wrote and
pictures it drew. In a project, it also shows the folder, Git branch, your instructions, the
terminal switch, and the uncommitted changes. Background tasks shows this chat's work, one line each: what's running, named for the step it's on, with how long it has taken and a
stop button, and the commands that finished, with how many failed. Open a row to see what the
agent is doing, or a command and its output. The panel button next to it opens Changes, Files and
Terminal as tabs, each with a close button, and + opens another. The terminal (⌘J) is a real one,
like Terminal's: zsh runs in the project folder, with colors, tab completion, history, and programs
like vim, top and less. It keeps running while the panel is hidden, and offers to restart if the
shell exits. Inside the app's sandbox a shell can't take control of its terminal, so the app turns
Control-C into an interrupt itself, and there's no job control (Control-Z, `fg`). Programs that
ask for a password on the terminal itself, like `sudo`, can't ask there.

**Agent modes.** Choose how much the agent may do on its own (⇧⇥ cycles through them, or press
1–5 in the mode menu):

| Mode | What it does |
| --- | --- |
| Ask | Read-only: answers questions, never changes files |
| Plan | Read-only: researches the project and writes a plan for you to approve |
| Manual | Asks you to approve every edit and command |
| Accept edits | Applies edits automatically, asks before commands |
| Auto | Applies edits automatically; commands follow your confirmation setting |

The agent can read, list, find and search files, edit them, delete, rename and move them, run
terminal commands, and keep a to-do list for longer tasks. The list shows in the conversation,
just above what the agent is doing now, and goes once every step is done. Deleting and moving are asked about and
applied like edits. A deleted file goes to the Trash, and a move never replaces a file that's
already there. They work on one text file at a time, not folders. It keeps going until the task is done or you stop
it (⌘.).

An edit that changes several places in a file can be reviewed part by part, as in Cursor: each
part has Keep and Skip, and the card's button says how many will be applied ("Accept 2 of 3").
After an edit is applied, opening it from the chat shows the same parts, each with Undo, so one
part can be taken back while the rest stays.

When a decision is yours, like which of two approaches to take, the agent asks with a question
card (`ask_user`), as Claude does: a button for each choice, the one it recommends first, and a
field for your own answer. The turn waits for it; Skip lets the agent carry on with its best
guess.

Long-running commands, like a dev server or a watcher, can run in the background
(`run_in_background`). The agent gets an ID at once, reads the output when it wants
(`read_background_output`), and stops the command when it's done (`stop_background_command`).
They show in Background tasks with a stop button, and stop when the chat is cleared or the app
quits.

Besides searching for exact text, the agent can search the project by meaning
(`semantic_search`), for questions like "where are API keys stored?". Mayu Echo builds the index
on your Mac when a project opens, with Apple's on-device sentence embeddings mixed with keyword
ranking, so nothing is sent anywhere. It stops by itself only if it makes the same request three times in a row, and pauses
after 200 steps so nothing runs forever. If a reply stops just before the step it said it would
take ("Let me search the file:") without taking it, or its tool call can't be read, the agent is
asked to carry on, up to three times a turn.

The network never ends the work, so nothing that's been done is lost. While a reply is on its
way, the app keeps the connection to the server busy with a tiny request every few seconds, since
a connection that's quiet for about 20 seconds (while a model thinks) can be closed along the way. If the connection drops, the
step is tried again, waiting a little longer each time (up to a minute) and counting down, and a
reply that dropped after a long think tries again with less thinking. Without internet, the agent
and its helpers wait for it to come back, then carry on from the same step. Only Stop ends it.
Pictures are tried again too when the image service is busy ("Resource exhausted"), for about two
minutes, before they're marked as failed.

Downloaded models (MLX and GGUF) work without the internet. When it's there, they can search
DuckDuckGo and open pages from your Mac, but never use your API connections. Offline, no chat
draws or searches, and the model is told why.

While the agent works, the Mac doesn't go to sleep, since
sleep would drop the connection; it can sleep again while the agent waits for your approval.

Messages you send while the agent works wait in a queue above the message box, numbered in the
order they'll be sent. Point at one to send it now, edit it, or remove it. Sending one now doesn't
stop the agent: as in Claude Code, it joins the work at the agent's next step, once the step it's on
is done, and the agent reads it before carrying on. If the agent finishes first, it's the next
message sent. Commands like `/clear` or `$ ls` go first when the agent finishes.

**Helper agents.** For big jobs that split into independent parts, like scanning the whole
project for memory and performance problems, the agent can run up to 6 helper agents at the same
time. Each helper starts fresh, can only read the project, uses at
most Medium Intelligence, and sends back a short report with file paths and line numbers. The
agent then combines the reports. Helpers show up in Background tasks while they work, and their reports stay
under Finished. They need an API model, since a model on this Mac writes one reply at a time, and
they use more tokens in total. Turn them off in Settings › Agent › Helper agents.

Commands that could do damage (deleting files, force-pushing,
publishing packages and so on) always ask first, even in Auto. Other commands can be allowed
ahead of time in Settings › Agent. After editing, the agent can build the project and fix any
errors it caused.

**MCP servers.** Settings › MCP servers connects the agent to tools from Model Context Protocol
servers, such as GitHub, a database or a browser. Add a server that runs on your Mac (a command,
like `npx -y @modelcontextprotocol/server-github`, with its environment variables) or one on the
web (a URL, with its headers), or paste the `mcpServers` JSON from another app's setup with
Import JSON…. Each server shows whether it's connected and how many tools it has. Keys in
environment variables and headers are kept in your keychain. A server starts the first time a
chat needs its tools and keeps running until its settings change or the app quits.

The agent sees the tools as `mcp__server__tool`. Tools a server marks as read-only run without
asking, and are the only ones offered in Ask and Plan. Any other tool asks first, with Allow,
Reject and Always Allow, unless the chat is in Auto.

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

A project can add its own: each `.md` file in `.mayu/commands` becomes a command, and
`$ARGUMENTS` in it is replaced with what you type after the command. Command folders set up for
other coding tools work too.

**Mentions.** Type `@` to add a file, a folder or a web page to your message. `@File.swift:10-20`
adds certain lines, and `@diff` adds the project's uncommitted changes. You can also attach
images and text files.

**Sent messages.** In an empty message box, ↑ brings back the last message you sent in the chat,
and ↑ again the one before. ↓ comes back, ending with the empty box. Once you change the text, the
arrows move the cursor as usual.

**Project rules.** The agent follows `AGENTS.md` or `.mayurules` at the project root, plus the rule
files in `.mayu/rules`. Instructions and rules set up for other coding tools are read too. Your own
instructions for every chat go in Settings › Instructions.

**Project panels.** Review Changes (⇧⌘G) shows the project's uncommitted changes. From there
you can stage, discard and commit them, and have the model write the commit message. To
discard one file's changes, right-click it: a file Git tracks goes back to the last commit,
and a new file moves to the Trash. Browse Files (⇧⌘E) shows the project's files. Each of your messages is a checkpoint: restoring one
puts the chat back to before that message and undoes the agent's edits since then, puts back
the files it deleted, and moves back the ones it moved. What
terminal commands changed can't be undone, and files changed outside the agent are left alone.

**Editing files.** A file opened in Browse Files is an editor, with the same code styling as the
chat. ⌘S saves (File › Save File), ⌘F finds and replaces, and the button beside Copy hides the
file list so the file fills the panel. Unsaved changes are kept when you open another file,
close it or switch chats, marked with a dot in the list; quitting asks about them. If the file
changes on disk, say because the agent edited it, the editor shows the new version, or keeps
your unsaved changes and says so. The editor writes code with the chat's model, as Cursor does:

- **Suggestions.** Pause while typing at the end of a line and what might come next appears in
  gray. Tab accepts it, Escape hides it, and typing what it says keeps the rest. Turn this off
  in Settings › Agent › Suggest code as you type.
- **⌘K.** Select some lines (or put the cursor where new code should go), press ⌘K, and say
  what to do. The new lines show in place, green, with the old ones in red. Accept (⌘↩) keeps
  them as one step you can undo; Reject (⎋) leaves the file as it was.

API models get their own connections for these, so they work while the agent does. A model on
this Mac writes one reply at a time, so suggestions pause while the chat is writing one.

**Long chats.** When a chat nearly fills the model's context window, Mayu Echo summarizes the
earlier messages before the next reply. Your message shows right away,
the summary goes in just above it, and the reply carries on from there. Nothing is deleted from the
chat. To summarize sooner, use `/compact`. If you turn off Settings › Context › Summarize
automatically, older tool results and then the oldest messages are left out of requests instead.
Click the ring under the message box to see how full the context window is.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘N / ⇧⌘N | New chat / new window |
| ⌘K | Search chats |
| ⌘F | Find in the chat |
| ⇧⌘C | Copy the last reply |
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
| ↑ / ↓ | In an empty message box: earlier / later messages you sent |
| ⇧⇥ | Switch agent mode |
| ⌘S | In the file editor: save |
| ⇥ | In the file editor: accept a suggestion |
| ⌘K | In the file editor: edit the selected lines, or write code at the cursor |
| ⌘↩ / ⎋ | In the file editor: accept / reject an edit |
| ⌘F | In the file editor: find and replace |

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
  DEVELOPMENT_TEAM=<your team ID> CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
```

`DEVELOPMENT_TEAM` has to be on the command line: the Swift packages' resource bundles are signed
too, and without it the build fails with "requires a development team".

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
    AI/        Engines (MLX, llama.cpp, remote APIs), providers, models, agent, tools, context,
               MCP servers, and the codebase index for searching by meaning
    Files/     Attachments, file mentions and project file access
    Git/       Git client and the uncommitted-changes model
    Security/  Keychain
    Settings/  App settings
    Terminal/  Running shell commands
    Text/      Markdown, syntax highlighting, line diffs
  Features/    AI Models, Chat, Project panels (with the file editor), Search, Settings, Sidebar
  Shared/      Reusable views and the theme
Mayu EchoTests/    Unit and agent integration tests
Mayu EchoUITests/  Launch tests
Tools/             make-app-icon.swift, which creates the app icon
```

## Built with

- [MLX Swift](https://github.com/ml-explore/mlx-swift) and [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm)
- [LLM.swift](https://github.com/eastriverlee/LLM.swift), for llama.cpp
- [swift-transformers](https://github.com/huggingface/swift-transformers), for tokenizers
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm), for the terminal
- SwiftUI and SwiftData
