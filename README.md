<div align="center">

# Mayu Echo

**Chat with AI, and let an agent work on your code.**

A native macOS app for talking to AI models and handing an agent real work in your projects.<br>
Models run on your Mac (MLX or llama.cpp), on a local server such as Ollama, or through any OpenAI- or Anthropic-compatible API.

<p>
  <img alt="macOS 26.4+" src="https://img.shields.io/badge/macOS-26.4%2B-0A84FF">
  <img alt="Apple silicon" src="https://img.shields.io/badge/Apple%20silicon-arm64-0A84FF">
  <img alt="SwiftUI" src="https://img.shields.io/badge/UI-SwiftUI-34C759">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-6%20toolchain-F05138">
  <img alt="Local models" src="https://img.shields.io/badge/local%20models-MLX%20%C2%B7%20llama.cpp-8E8E93">
</p>

</div>

> [!NOTE]
> Models you download run entirely on your Mac and keep working without the internet. API models and local servers
> such as Ollama work side by side with them, chat by chat.

<p align="center">
  <img src="docs/screenshots/agent.png" width="100%" alt="The agent finding a bug in a project with Qwen3.5 4B on the Mac, and showing its fix as an edit to accept or reject" />
</p>

<p align="center">
  <img src="docs/screenshots/chat.png" width="49%" alt="A chat with Qwen3.5 4B running on the Mac, at 35 tokens a second" />
  <img src="docs/screenshots/editor.png" width="49%" alt="The file editor suggesting the rest of a function in gray as you type, next to the agent's chat" />
</p>

<p align="center">
  <img src="docs/screenshots/models.png" width="49%" alt="The Models screen, downloading Qwen3.5 4B from Hugging Face" />
  <img src="docs/screenshots/settings.png" width="49%" alt="Settings, with the Intelligence levels and how long models on this Mac may think" />
</p>

---

## Contents

- [What's inside](#whats-inside)
- [Features](#features)
- [How it works](#how-it-works)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Getting started](#getting-started)
- [Making a DMG](#making-a-dmg)
- [Where things are kept](#where-things-are-kept)
- [Project map](#project-map)
- [Built with](#built-with)

---

## What's inside

| | Part | In one line |
|---|---|---|
| 💬 | **Chat** | Conversations with any model, pinned and sorted into folders. |
| 🧑‍💻 | **Code** | Projects on your Mac, with an agent that reads, edits, runs commands and asks before it acts. |
| 🧠 | **Models** | MLX and GGUF models on your Mac, local servers, and APIs from OpenRouter, Google, OpenAI, Anthropic and others. |
| ✏️ | **Editor** | A code editor with suggestions as you type and ⌘K edits, as in Cursor. |
| 🌐 | **Web** | Searching and opening pages, in every chat. |
| 🎨 | **Pictures** | Images drawn by Google, OpenAI or OpenRouter models, and SVG illustrations everywhere else. |
| 📄 | **Documents** | PDF, Word, web page or Markdown, laid out as a clean report. |
| 🔌 | **MCP** | Tools from Model Context Protocol servers, such as GitHub or a database. |

---

## Features

### 💬 Chat and Code

- **Two sides.** **Chat** holds ordinary conversations, which you can pin and sort into folders.
  **Code** holds projects (folders on your Mac) and the chats that work on them.
- **Model, Intelligence and mode** are under the message box. Each chat keeps its own, so changing
  them in one chat doesn't change the others. New chats start with the ones you chose last, and new
  chats in a project with the ones you chose for that project. The model menu lists the four models
  you used most recently (press 1–4 while it's open), with Intelligence (Low, Medium, High or Max)
  and every other model in submenus. Higher Intelligence gives more thorough answers, but replies
  take longer and use more tokens. Replies can be up to 8K, 32K, 64K or 128K tokens long, and each
  level says what it does for the chosen model: Gemini's thinking stops at high, so Max is the same
  as High there.
- **Selecting text.** Drag across a reply or one of your messages to select it, paragraphs and lists
  included, then copy it (⌘C or right-click) or drag it into another app. Code blocks and tables
  have their own copy buttons.
- **Finding text.** ⌘F finds text in the chat on screen. Every place it appears is highlighted, and
  the bar says how many messages have it. Return goes back through them, oldest last, and ⇧Return
  comes forward again. A message found with ⌘K opens its chat at that message, with the same text
  in the Find bar. ⇧⌘C copies the newest reply.
- **Sent messages.** In an empty message box, ↑ brings back the last message you sent in the chat,
  and ↑ again the one before. ↓ comes back, ending with the empty box. Once you change the text,
  the arrows move the cursor as usual.
- **Windows.** A chat can be open in several windows (⇧⌘N opens another), which share its
  conversation, its agent and what you're writing. Closing one leaves the agent working in the others.
- **Settings** (⌘, or Settings at the bottom of the sidebar) opens over the window: sections on the
  left with a search field, and each setting with what it does on the right.

### 🧠 Models

**On this Mac:** MLX models from Hugging Face, and GGUF models through llama.cpp. Download, load
and unload them on the Models screen. A download shows how much has arrived ("1.25 GB of 15.4 GB"),
and the × beside it stops it. What arrived is kept: the row says how much ("3.66 GB of 16.5 GB
downloaded"), Resume carries on from there, and its … menu deletes the downloaded part to free the
space. If the connection drops, the download tries again by itself. A `.gguf` file you added can be
moved or renamed; if it can't be found, Locate… points to where it is now. These are built in, or add any MLX repository or `.gguf` file:

| Model | Engine | Download | For Macs with |
| --- | --- | --- | --- |
| Qwen3.5 4B | MLX | 3.1 GB | 8 GB+ |
| Qwen3.5 9B | MLX | 6.0 GB | 16 GB+ |
| Qwen3.8 27B | MLX | 16 GB | 32 GB+ (best answers) |
| Qwen3.6 35B-A3B | MLX | 20 GB | 32 GB+ (fastest of the large ones) |
| Qwen3 4B Instruct | llama.cpp | 2.5 GB | 8 GB+ |
| Qwen3 Coder 30B-A3B | llama.cpp | 18.6 GB | 32 GB+ |

**Thinking on this Mac.** MLX models answer straight away at Low Intelligence, without thinking,
which is much faster on a Mac. From Medium up they think first, until they're done or reach the
level's limit:

| Level | Thinks up to | Answers up to | With a 128K context window |
| --- | --- | --- | --- |
| Low | No thinking | 8K tokens | 8K answer |
| Medium | 4K tokens | 8K tokens | 4K thinking, 16K answer |
| High | 6K tokens | 8K tokens | 8K thinking, 16K answer |
| Max | 8K tokens | 8K tokens | 12K thinking, 16K answer |

- At the limit, the thinking finishes the line or sentence it's on, Mayu ends it, and the model
  answers from what it has, the way Qwen limits thinking for its own models. So a long think never
  leaves a reply without an answer, and the line under the answer says "Thinking reached its limit".
- A 64K window keeps the same limits as 32K. When a long chat leaves less room, the thinking gets
  shorter first, and never takes more than half of what's left.
- Max also asks for the model's deepest thinking, if it has levels (Qwen3.5 4B and 9B only have
  thinking on or off).
- GGUF models think as their own template says, and any thinking shares the level's limit with the
  answer.

**Context window.** How much a model can keep in mind at once depends on your Mac's memory. On
Auto, Mayu Echo picks the most that fits, up to 32K for MLX models and 16K for GGUF models. To
choose a size yourself, up to 128K, go to Settings › Context › Context window. It says what Auto
gives each model, and warns when a size may not fit. Bigger windows take longer to read before each
reply.

**Servers on this Mac:** Mayu Echo finds Ollama, LM Studio, the llama.cpp server, vLLM and Jan when
they're running.

**APIs:** choose Add › API…, pick a provider and paste your key. Mayu Echo lists the models that
key can use:

- **OpenRouter:** its free models.
- **Google Gemini:** a key from Google AI Studio.
- **Vertex AI:** a Vertex AI API key, or a service account key (the JSON file from the Cloud
  console; the account needs the Vertex AI User role). With an API key, the project is found from
  the key. With a service account, Mayu Echo signs in and renews the hour-long access token itself.
- **OpenAI** and **Anthropic:** a key from their consoles.
- **Other:** any service that speaks the OpenAI Chat Completions, OpenAI Responses or Anthropic
  Messages format. `localhost:1234` is enough for its address: `http://` and `/v1` are filled in.

Downloaded models (MLX and GGUF) work without the internet. When it's there, they can search
DuckDuckGo and open pages from your Mac, but never use your API connections. Offline, no chat draws
or searches, and the model is told why.

### 🤖 The agent

Choose how much the agent may do on its own (⇧⇥ cycles through them, or press 1–5 in the mode
menu):

| Mode | What it does |
| --- | --- |
| Ask | Read-only: answers questions, never changes files |
| Plan | Read-only: researches the project and writes a plan for you to approve |
| Manual | Asks you to approve every edit and command |
| Accept edits | Applies edits automatically, asks before commands |
| Auto | Applies edits automatically; commands follow your confirmation setting |

- **Tools.** The agent can read, list, find and search files, edit them, delete, rename and move
  them, run terminal commands, and keep a to-do list for longer tasks. The list shows in the
  conversation, just above what the agent is doing now, and goes once every step is done. Deleting
  and moving are asked about and applied like edits. A deleted file goes to the Trash, and a move
  never replaces a file that's already there. They work on one text file at a time, not folders. It
  keeps going until the task is done or you stop it (⌘.).
- **Reviewing edits part by part.** An edit that changes several places in a file can be reviewed
  part by part, as in Cursor: each part has Keep and Skip, and the card's button says how many will
  be applied ("Accept 2 of 3"). After an edit is applied, opening it from the chat shows the same
  parts, each with Undo, so one part can be taken back while the rest stays.
- **Questions.** When a decision is yours, like which of two approaches to take, the agent asks
  with a question card (`ask_user`): a button for each choice, the one it recommends
  first, and a field for your own answer. The turn waits for it; Skip lets the agent carry on with
  its best guess.
- **Background commands.** Long-running commands, like a dev server or a watcher, can run in the
  background (`run_in_background`). The agent gets an ID at once, reads the output when it wants
  (`read_background_output`), and stops the command when it's done (`stop_background_command`).
  They show in Background tasks with a stop button, and stop when the chat is cleared, the last
  window with the chat closes or the app quits. Closing that window or quitting asks first while
  anything is still running or a message is waiting to be sent.
- **Searching by meaning.** Besides searching for exact text, the agent can search the project by
  meaning (`semantic_search`), for questions like "where are API keys stored?". Mayu Echo builds the
  index on your Mac when a project opens, with Apple's on-device sentence embeddings mixed with
  keyword ranking, so nothing is sent anywhere.
- **Staying on track.** It stops by itself only if it makes the same request three times in a row,
  and pauses after 200 steps so nothing runs forever. If a reply stops just before the step it said
  it would take ("Let me search the file:") without taking it, or its tool call can't be read, the
  agent is asked to carry on, up to three times a turn.
- **Safe commands.** Commands that could do damage (deleting files, force-pushing, publishing
  packages and so on) always ask first, even in Auto. Other commands can be allowed ahead of time
  in Settings › Agent. After editing, the agent can build the project and fix any errors it caused.

**The network never ends the work**, so nothing that's been done is lost. While a reply is on its
way, the app keeps the connection to the server busy with a tiny request every few seconds, since
a connection that's quiet for about 20 seconds (while a model thinks) can be closed along the way.
If the connection drops, the step is tried again, waiting a little longer each time (up to a
minute) and counting down, and a reply that dropped after a long think tries again with less
thinking. Without internet, the agent and its helpers wait for it to come back, then carry on from
the same step. Only Stop ends it. Pictures are tried again too when the image service is busy
("Resource exhausted"), for about two minutes, before they're marked as failed. While the agent
works, the Mac doesn't go to sleep, since sleep would drop the connection; it can sleep again while
the agent waits for your approval.

**Messages you send while it works** wait in a queue above the message box, numbered in the order
they'll be sent. Each one joins the work at the agent's next step, once the
step it's on is done, and the agent reads it before carrying on. If the agent finishes first, it's
the next message sent. But while the reply is still only thinking, with no words on screen yet, a
message you send starts it again with your message included, since it's most likely a correction
("tell me a joke", then "about an ant and a lion" gives one ant-and-lion joke). Only the thinking
so far is redone. Point at one to send it now, edit it, or remove it. Sending one now doesn't wait:
if the model is thinking or writing, that reply is cut short and the step starts again with your
message, and the agent is told it cut the reply short. What the reply had written stays. A step
that's already running, like a command, helper agents or a picture being drawn, is never cut: the
message joins as soon as it's done. Commands like `/clear` or `$ ls` go first when the agent
finishes.

**Helper agents.** For big jobs that split into independent parts, like scanning the whole project
for memory and performance problems, the agent can run up to 6 helper agents at the same time.
Each helper starts fresh, can only read the project, uses at most Medium Intelligence, and sends
back a short report with file paths and line numbers. The agent then combines the reports. Helpers
show up in Background tasks while they work, and their reports stay under Finished. They need an
API model, since a model on this Mac writes one reply at a time, and they use more tokens in total.
Turn them off in Settings › Agent › Helper agents.

### 🔌 MCP servers

Settings › MCP servers connects the agent to tools from Model Context Protocol servers, such as
GitHub, a database or a browser. Add a server that runs on your Mac (a command, like
`npx -y @modelcontextprotocol/server-github`, with its environment variables) or one on the web (a
URL, with its headers), or paste the `mcpServers` JSON from another app's setup with Import JSON….
Each server shows whether it's connected and how many tools it has. Keys in environment variables
and headers are kept in your keychain. A server starts the first time a chat needs its tools and
keeps running until its settings change or the app quits.

The agent sees the tools as `mcp__server__tool`. Tools a server marks as read-only run without
asking, and are the only ones offered in Ask and Plan. Any other tool asks first, with Allow,
Reject and Always Allow, unless the chat is in Auto.

### ✏️ Editing files

A file opened in Browse Files is an editor, with the same code styling as the chat. ⌘S saves
(File › Save File), ⌘F finds and replaces, and the button beside Copy hides the file list so the
file fills the panel. Unsaved changes are kept when you open another file, close it or switch
chats, marked with a dot in the list; quitting asks about them. If the file changes on disk, say
because the agent edited it, the editor shows the new version, or keeps your unsaved changes and
says so. If it's deleted, you can save it again or let it go. Revert can be undone. The editor writes code with the chat's model, as Cursor does:

- **Suggestions.** Pause while typing at the end of a line and what might come next appears in
  gray. Tab accepts it, Escape hides it, and typing what it says keeps the rest. Turn this off in
  Settings › Agent › Suggest code as you type.
- **⌘K.** Select some lines (or put the cursor where new code should go), press ⌘K, and say what to
  do. The new lines show in place, green, with the old ones in red. Accept (⌘↩) keeps them as one
  step you can undo; Reject (⎋) leaves the file as it was.

API models get their own connections for these, so they work while the agent does. A model on this
Mac writes one reply at a time, so suggestions pause while the chat is writing one.

### 🗂️ Projects

- **Details.** The list button in the toolbar (⌥⌘I) shows a chat's details on the right: how full
  the context window is (with what fills it) and the files the agent wrote and pictures it drew. In
  a project, it also shows the folder, Git branch, your instructions, the terminal switch, and the
  uncommitted changes. Background tasks shows this chat's work, one line each: what's running,
  named for the step it's on, with how long it has taken and a stop button, and the commands that
  finished, with how many failed. Open a row to see what the agent is doing, or a command and its
  output.
- **Panels.** The panel button next to it opens Changes, Files and Terminal as tabs, each with a
  close button, and + opens another. Review Changes (⇧⌘G) shows the project's uncommitted changes.
  From there you can stage, discard and commit them, and have the model write the commit message.
  If Git doesn't know who you are, the first commit asks for a name and email. The message and the
  open file are still there after hiding the panel or visiting another project.
  To discard one file's changes, right-click it: a file Git tracks goes back to the last commit,
  and a new file moves to the Trash. Browse Files (⇧⌘E) shows the project's files.
- **Terminal.** The terminal (⌘J) is a real one, like Terminal's: zsh runs in the project folder,
  with colors, tab completion, history, and programs like vim, top and less. It keeps running while
  the panel is hidden, and offers to restart if the shell exits. Inside the app's sandbox a shell
  can't take control of its terminal, so the app turns Control-C into an interrupt itself, and
  there's no job control (Control-Z, `fg`). Programs that ask for a password on the terminal
  itself, like `sudo`, can't ask there.
- **Checkpoints.** Each of your messages is a checkpoint: restoring one puts the chat back to
  before that message and undoes the agent's edits since then, puts back the files it deleted, and
  moves back the ones it moved. What terminal commands changed can't be undone, and files changed
  outside the agent are left alone.
- **Project rules.** The agent follows `AGENTS.md` or `.mayurules` at the project root, plus the
  rule files in `.mayu/rules`. Instructions and rules set up for other coding tools are read too.
  Your own instructions for every chat go in Settings › Instructions.
- **Mentions.** Type `@` to add a file, a folder or a web page to your message.
  `@File.swift:10-20` adds certain lines, and `@diff` adds the project's uncommitted changes. You
  can also attach images and text files.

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

A project can add its own: each `.md` file in `.mayu/commands` becomes a command, and `$ARGUMENTS`
in it is replaced with what you type after the command. Command folders set up for other coding
tools work too.

### 🌐 The web

Models that can use tools can search the web (`web_search`) and open pages (`fetch_url`), in every
chat and mode, and link the pages they used. Each chat uses only its own connection, never another
one's key: a chat with a Google model searches Google through that connection, with Gemini's
Grounding with Google Search, and Google counts the searches toward its usage. It searches with the
chat's own model, or, since not every model can search, with another model the connection offers,
found the same way as image models. Every other chat, including ones with a model on this Mac,
searches DuckDuckGo from your Mac, with no key or account. Pages are opened from your Mac, without
your cookies, and pages on your Mac or your local network are never opened. Turn the web off in
Settings › Agent.

### 🎨 Pictures

Ask for an image in a chat with a Google, OpenAI or OpenRouter model and the model draws it: it
calls a `generate_image` tool, and the picture appears in the chat with Save, Copy and Open in
Preview. Ask for a change and it edits the last picture. The picture is drawn with the chat's own
connection, never another one's key, and that provider charges for each one.

- **Which model draws** isn't fixed in the app, and the app knows no image model names. When a
  reply starts, the app asks the chat's connection which image models it offers (once a day), and
  lists them in the chat model's instructions, newest first: by release date when the connection
  gives one for every model, as OpenAI's does, and otherwise by the version in the name, so Gemini
  3.1 Flash Image comes before Gemini 3 Pro Image. The chat model chooses from the three newest (a
  preview and its finished release count as one), since older ones draw worse, and the chat's
  Intelligence says which: at Low, the one that costs least and draws fastest; at Medium, the one
  with better quality at a good speed; and at High and Max, the one with the best quality, unless
  you ask otherwise or name a model ("draw it with Gemini 3 Pro Image").
- **Size and quality** follow Intelligence too, so the same model draws differently: Low draws at
  1K (about 1 megapixel) with low quality, Medium at 2K with medium quality, and High and Max at 4K
  with high quality. Bigger pictures take longer and cost more. A model that can't draw that big,
  like an older one, draws at its own size instead.
- **While it draws**, the chat says "Drawing a picture with … of …". Once it's done, the picture
  takes that line's place, with About this picture under it, which opens to say which model really
  drew it and from what prompt.
- **Other chats**, including ones with a model on this Mac, have no image model, so they draw
  illustrations, icons and diagrams as SVG instead, which the chat shows as a picture, never as
  code (while it's being written, its place shows "Drawing an illustration…"), with a button to
  download it. Asked for a photo, the model says it can't make one there.

### 📄 Documents

Ask for a report, summary, guide, resume or any document to keep or share, and the agent makes it
with `create_document`: as a PDF, or as a Word file, a web page or Markdown if you ask. The model
writes the content in Markdown and Mayu Echo lays it out in a clean report style: a title and date,
a clear hierarchy of headings, real tables with a shaded header row, bulleted, numbered and task
lists, shaded quotes and code, links, and page numbers. The PDF is drawn on your Mac's paper size
and only breaks between lines. The document shows in the chat as a card, with its first page, to
open (in Preview, Pages or Word) or save, and in the chat's Outputs. It isn't put in the project,
so it works in every chat and every mode, Ask included, and with every model. It's made entirely
on your Mac, so it works offline too.

### 📚 Long chats

When a chat nearly fills the model's context window, Mayu Echo summarizes the earlier messages
before the next reply. Your message shows right away, the summary goes in just above it, and the
reply carries on from there. Nothing is deleted from the chat. To summarize sooner, use `/compact`.
If you turn off Settings › Context › Summarize automatically, older tool results and then the
oldest messages are left out of requests instead. Click the ring under the message box to see how
full the context window is.

---

## How it works

```mermaid
flowchart LR
    You["✋ Your message"] --> Agent["🤖 Agent loop"]
    Agent --> Engine{"Engine"}
    Engine --> MLX["🍎 MLX<br/>(on this Mac)"]
    Engine --> Llama["🦙 llama.cpp<br/>(GGUF)"]
    Engine --> Remote["☁️ APIs and<br/>local servers"]
    MLX --> Reply["💬 Reply"]
    Llama --> Reply
    Remote --> Reply
    Reply -- "asks for tools" --> Tools["🛠️ Files, terminal, web,<br/>pictures, documents, MCP"]
    Tools -- "results" --> Agent
    Reply -- "done" --> Chat["🗂️ Chat<br/>(SwiftData)"]
```

- **Each step is one reply.** The agent sends the chat to the chosen model. If the reply asks for
  tools, they run (asking you first when the mode says so), their results go back to the model, and
  the next step starts. The turn ends when a reply asks for nothing more, or you stop it.
- **API models** use their provider's own tool calls. **Models on this Mac** get the tools as text
  instructions, and Mayu Echo reads their tool calls back out of the reply.
- **Thinking** from models on this Mac is limited per Intelligence level, and ended cleanly at the
  limit, so every reply ends with an answer (see [Models](#-models)).
- **Chats** are saved in a SwiftData store on your Mac.

---

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘N / ⇧⌘N | New chat / new window |
| ⌘W | Close the window |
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

---

## Getting started

### You'll need

- A Mac with Apple silicon. MLX only runs on Apple silicon, and builds are arm64 only.
- macOS 26.4 or later.
- Xcode 27.2 or later, to build it.

### Run it

1. Open `Mayu Echo.xcodeproj` in Xcode. Swift packages resolve on their own.
2. Under the **Mayu Echo** target → Signing & Capabilities, choose your team.
3. Run the **Mayu Echo** scheme.

### Testing

Run the unit tests serially:

```bash
xcodebuild test -project "Mayu Echo.xcodeproj" -scheme "Mayu Echo" \
  -destination 'platform=macOS,arch=arm64' -skipMacroValidation \
  -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
  -only-testing:"Mayu EchoTests"
```

---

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

> [!IMPORTANT]
> Open the app from the mounted DMG to check that it launches before sharing it. A DMG signed for
> development isn't notarized, so other Macs block it unless you sign it with a Developer ID and
> notarize it.

---

## Where things are kept

Mayu Echo is sandboxed, so its data lives in `~/Library/Containers/com.piggylabs.Mayu-Echo/`:

| What | Where |
| --- | --- |
| 💬 **Chats** | A SwiftData store. |
| 🧠 **Downloaded models** | `Data/Library/Application Support/Mayu Echo/AI Models` (MLX) and `GGUF Models` (llama.cpp). |
| 🔑 **API keys** | Your keychain, along with Vertex AI service account keys and MCP server secrets. |

Projects and `.gguf` files you add from elsewhere are reached through the sandbox's
security-scoped bookmarks, so access lasts across relaunches.

---

## Project map

```
Mayu Echo/
  Mayu_EchoApp.swift  App entry point
  Item.swift   A saved chat or project (SwiftData)
  App/         Menu commands
  Core/
    AI/        Engines (MLX, llama.cpp, remote APIs), providers, models, agent, tools, context,
               MCP servers, and the codebase index for searching by meaning
    Documents/ Making PDF, Word, web page and Markdown documents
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
docs/screenshots/  The pictures in this README
```

---

## Built with

- [MLX Swift](https://github.com/ml-explore/mlx-swift) and [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm)
- [LLM.swift](https://github.com/eastriverlee/LLM.swift), for llama.cpp
- [swift-transformers](https://github.com/huggingface/swift-transformers), for tokenizers
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm), for the terminal
- SwiftUI and SwiftData
