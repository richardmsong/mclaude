# MClaude for Apple Watch

Added 2026-11-06 (Richard: "Scaffold out a simple watch app that I can see updates for mclaude"). Reworked 2026-11-07 (Richard: the flat list "seems overwhelming"; "whenever I'm working on a session, the user needs to be somewhat reminded of [the] train of thought"; "My goal with the watch app is to not have to take my phone out of my pocket"; "Ship it all at once").

## Overview

The watch handles the whole check-in loop without the iPhone leaving your pocket:
1. **Know when to look:** a push when a session needs you (mirrored to the watch).
2. **See what matters:** one list in the order you last worked in each session, with a dot for what each is doing (needs you, working, background work, unread) and read sessions folded away.
3. **Get back into a session:** its screen opens on the conversation: what started the latest turn and Claude's thinking and reply as they're written, with past turns a tap away.
4. **Act on it:** answer a question, approve or deny, tell Claude to continue, or talk to it.

## Decisions (Richard)

| Topic | Decision |
|---|---|
| Purpose | Never having to take the phone out of your pocket (2026-11-07). |
| List | One list ordered by your last input, the same order as the iPhone drawer; status shows only as dots, never as sections or order (2026-11-09, replacing the 2026-11-07 Needs you / Working / Unread sections). Read sessions stay behind one row (2026-11-07). |
| Read vs unread | The split that matters is read vs unread, not idle vs active (2026-11-07). A session that just finished is unread until you look at it. Read state lives on the server and is shared by every device (2026-11-09). |
| Recap | Not in the list; only on the detail screen (2026-11-07). |
| Rows | Two lines (2026-11-07). |
| Scope | Ship everything at once (2026-11-07). |
| Complication | Not yet (2026-11-06). |
| New session | Start one from the watch with a + button in the session list's bottom bar, picking the project from your recent ones; it starts empty and opens its screen, where Compose sends the first message (2026-11-12). |
| Look | Black background with Claude accents (2026-11-06). |
| Data path | The watch never talks to the network or holds the server token; the iPhone app relays (2026-11-06). |
| Full message | A button on the session screen shows Claude's last answer in full, rendered (2026-11-07; replaced 2026-11-12: the turn view shows the whole turn). |
| Compose | One compose button opens the system text input, which offers dictation, keyboard and Scribble; current watchOS always shows that picker (2026-11-12). No private APIs to force dictation. |
| Talk | Talk to the session on its screen: tap to start recording, your words appear as you speak, tap Send to send (2026-11-12). The watch records; the Mac transcribes. watchOS dictation drops everything before your last pause when you tap Done, even though its screen showed it all (Apple's Messages app has the same bug), and an iPhone app can't run speech recognition reliably while it's in your pocket, so neither does the transcribing. It has to work with the iPhone locked in a pocket. Compose stays beside it (2026-11-12). |
| Live view | While a session works, follow its train of thought: Claude's thinking and text as they're written, not its commands. As little delay as possible, pushed rather than polled (2026-11-10). |
| Session screen | One conversation-style screen that never swaps layouts: the latest turn (what started it, then Claude's thinking and reply) streams in while Claude works and simply stops growing when it's done, with the recap as one line on top and a Past turns button to review earlier turns (2026-11-11: the swap between the recap and the live feed was "jarring/disjointed"; replaced 2026-11-12 by the turn view). |
| List summary | No summary line of counts at the top of the list (2026-11-11: "I don't even like that one unread message. I don't really care."). |
| Session screen top | The conversation starts at the top: no project name or recap line; Past turns is a small title-bar button (2026-11-11: "the actual important stuff is not right at the top of the screen"; still true of the 2026-11-12 turn view). |
| Turn view | Tapping a session opens straight into one turn, the one streaming or the last completed, read top-down: the prompt first, then the whole turn. A new prompt clears the screen to that prompt. A small History button lists past prompts; tapping one shows that turn the same way (2026-11-12, replacing the 2026-11-11 screen and its Past turns list). |
| Tools in a turn | Each run of tools shows what ran ("Read 3 files · ran 2 commands"); tapping it shows each call and its output (2026-11-12). |
| Images | Photos attached to a prompt and images a tool call returned (a screenshot Claude read) show on the watch, not their file paths; tapping one shows it full screen, where the Digital Crown zooms (2026-11-13: "if there's a screenshot or image, can it be embedded in the watch display?"). |
| Course correction | What you say while Claude works goes through the same queue as on the phone, no cut-in. One button stops Claude; with something queued it reads Send now, because stopping delivers the queue anyway (2026-11-10). |

## Server

### Recap

Every session with a conversation carries a **recap**: three short lines that remind you where it stands.

- `goal`: what you're trying to get done in this session overall (≤ 80 characters).
- `progress`: where it is now, what's done or what just happened (≤ 120 characters).
- `next`: what happens next (≤ 120 characters), and `nextBy`: `"you"` when it's waiting on you (a question, an approval, or Claude asked you something), `"claude"` when Claude proposed a next step it can take itself, `"none"` when the work is finished.

**When it's made:** whenever a turn ends, and whenever a session starts waiting on a question, plan approval or tool permission. One recap runs per session at a time; a trigger that arrives while one is running causes one more run after it finishes. A failed or timed-out run (60 s) keeps the previous recap.

**How it's made:** a one-shot call to the Haiku model outside the session (like session titles), so the session's own context isn't touched. The input is the session's first real prompt (up to 1,000 characters), the most recent user and assistant messages (newest kept, up to 6,000 characters, tool calls and thinking left out; answers to Claude's questions and plan approvals count as user messages, so the model knows a follow-up is based on real answers), and the pending question or request if there is one. The model returns JSON `{"goal","progress","next","nextBy"}`; anything that doesn't parse, or is missing a field, counts as a failed run. Fields over their limits are cut at a word boundary with "…".

**Stored:** with the session, so it survives server restarts. Ended sessions drop it.

**In the sessions list:** each session gains an optional `recap`:

```
"recap": {"goal": "...", "progress": "...", "next": "...", "nextBy": "you" | "claude" | "none", "at": "<ISO date>"}
```

Omitted until the first recap exists, and for k8s sessions. Older app builds ignore it.

### Pending prompt detail

The session's `prompt` object gains two optional fields so the watch can answer every question:

- `kind`: `"question"`, `"plan"` or `"tool"`.
- `questions`: for `kind: "question"`, every question of the pending AskUserQuestion as `{"question", "options": [labels], "multiSelect": bool}`.

`question` and `options` keep their current meaning (the first question), so older builds are unaffected.

### Live stream

The server passes on Claude's main-thread thinking and text while a turn runs, from Claude Code's partial-message stream (subagent output is left out).

- **Live turn:** per session, the server keeps the current turn's blocks in order. A block is `thinking` (its text grows as Claude thinks; redacted thinking has none), `text` (Claude's reply as it's written) or `tool` (any tool call: no text, only when it started, plus `tool: {"id": "<tool_use id>", "name": "<tool name>"}`). A block is `done` when the next block starts or the turn ends; a tool block counts as running until then, which covers the tool's run time. A new turn (the session starts working again) replaces the previous turn's blocks; after a turn ends its blocks stay until the next one starts.
- **WebSocket `live` frames**, to the same clients that receive the session's events (same ownership rule), at most one per session every 200 ms (the first change after a quiet spell goes out at once), carrying everything new since the last frame:

```
{"type": "live", "data": "<the JSON below, as a string, like every other frame's data>"}

{"id": "s12", "turn": 7, "ended": false,
 "blocks": [{"index": 3, "kind": "thinking", "append": "…new text…", "new": false},
            {"index": 4, "kind": "tool", "append": "", "new": true, "startedAt": "<ISO date>",
             "tool": {"id": "toolu_01…", "name": "Bash"}}]}
```

  `turn` counts up from 1 per session; `index` counts blocks within the turn from 0; `new` marks a block's first appearance (with `startedAt`, and `tool` for a tool block); `append` is text added since the last frame. When the turn ends, one more frame carries `"ended": true`.
- **What started the turn:** the live turn also carries `prompt`, the turn's first main-thread user message: `{"text": "…", "from": null}` for your message, or `{"text": "…", "from": "<peer session name>"}` for a message from another session. The text is what was typed (uploaded file paths removed), at most 1,000 characters (cut with "…"). It's `null` until that message arrives. A message that was only an attachment has empty `text`. When the message attached photos or videos, the prompt also carries `"images": ["/tmp/mclaude-screenshots/screenshot-….png", …]` in the message's order: each photo's path, and for a video the poster saved beside it (`video-….mov` → `video-…-poster.jpg`); the key is absent when there are none. A peer message has none. A frame carries `"prompt"` once, in the first frame after it's known. A peer's name is the one the viewer would see for that session (its MClaude name if they can see it, otherwise its last known name, or "Another session").
- **`GET /sessions/:id/live`** returns the live turn as it stands: `{"turn": 7, "active": true|false, "prompt": {…} | null, "blocks": [{"index", "kind", "text", "startedAt", "done", "tool"?}]}`. It keeps the last 30 blocks, each with at most 4,000 characters of text (a cut block is "…" and its last 3,999 characters). `active` is false once the turn has ended. Before the session's first turn: `{"turn": 0, "active": false, "prompt": null, "blocks": []}`. 404 for an unknown session; same ownership rule as the session's other endpoints.

### Talk (voice from the watch)

A **talk** is one recording from the watch's Talk screen, identified by a talk id the watch makes up (a UUID). The server transcribes it while it's recorded and sends the transcript to the session when you tap Send. Same ownership rule as the session's other endpoints; 404 for an unknown session.

- **Audio:** 16 kHz mono, 8-bit G.711 μ-law, in numbered chunks (`seq` from 0, about half a second each). Chunks may arrive out of order or twice; the server puts them in order and ignores a chunk it already has.
- **Transcription:** on the Mac, with Apple's on-device long-form dictation (punctuation on, the server's language), with live results while you speak. Pauses don't end it. The speech model is installed when the server starts if it's missing. The transcript is the finished segments joined in order (a space between them unless the next starts with punctuation), followed by the segment still being heard.
- **`POST /sessions/:id/talk/:talkId/audio?seq=<n>`**, body: one chunk's bytes (at most 64 KB). The first chunk of a talk id starts the talk. Replies `{"text": "<transcript so far>", "through": <the highest seq with every chunk up to it received; -1 before chunk 0>}`. 409 once the talk was sent or cancelled; 413 for a body over 64 KB or audio past 10 minutes; 501 when this Mac can't transcribe (macOS before 26, or no speech model for the language). Every reply carries a `Server-Timing` header, `body;dur=<ms reading the request body>, handle;dur=<ms handling the chunk>`, for telemetry (docs/plan-observability.md → Voice input → Watch Talk).
- **`POST /sessions/:id/talk/:talkId/send`**, body `{"chunks": <how many the watch recorded>}`: waits up to 3 seconds for any missing chunk. Still missing → 409 `{"missing": [<seq>, …]}` and the talk stays open. Otherwise it finishes the transcription and sends the transcript to the session exactly like `POST /sessions/:id/input` (queued while Claude works). Replies `{"text": "…", "status": "sent" | "queued", "queueId"?}`, or `{"text": "", "status": "empty"}` without sending anything when nothing was heard. Sending a talk again replies with the same result without sending twice (the result is kept for 2 minutes).
- **`DELETE /sessions/:id/talk/:talkId`** discards the talk.
- A talk with no new chunk and no send for 60 seconds is discarded.

### "Needs you" push

When a session starts waiting on a question, a plan approval or a tool permission, the server sends a push (docs/spec-notifications.md → Pushes). It mirrors to the watch, where its buttons work too.

## iPhone app

### Read state

Read state is kept on the server and shared by every device (docs/design-claude-uplift.md → Session order, read state and background work). The server's `unread` flag is the only source; the iPhone app keeps no seen times of its own.

- The iPhone app marks a session read (`POST /sessions/:id/read`) when its screen is shown with the app in the foreground, and when a sessions update says the session on screen is unread or notified (docs/spec-notifications.md → Clearing notifications) while the app is in the foreground.
- Opening a session's screen on the watch, and any watch action on a session, marks it read too (the watch asks the iPhone app, which calls the server).
- A session is **unread** when the server says so: a turn that wasn't started by a peer message finished, and the session is now idle with no background work running.

### Relay

The watch sends requests; the iPhone app (woken in the background if needed) handles them and replies.

- **Refresh** (`{"type":"refresh"}`): the iPhone app fetches `GET /sessions`, plus each session's last assistant message from `GET /sessions/:id/history?limit=40` (reused when the session isn't working and its last activity hasn't changed), and replies with a snapshot. It also stores the snapshot as the watch's "last known state".
- **Mark read** (`{"type":"markRead","id":"s12"}`): calls `POST /sessions/:id/read` and replies `{"ok":true|false}` plus a fresh snapshot.
- **Action** (`{"type":"action","id":"s12","action":...}`), replying `{"ok":true|false}` plus a fresh snapshot:
  - `"answer"` with `"answers": {"<question>": "<answer>"}` → `POST /sessions/:id/answer`.
  - `"approve"` → `POST /sessions/:id/approve`.
  - `"deny"` → `POST /sessions/:id/cancel`.
  - `"continue"` → sends the message "Continue." (`POST /sessions/:id/input`).
  - `"reply"` with `"text"` → sends that text as a message. It also carries `"input"`, what the watch's text input returned, which the iPhone app logs (docs/plan-observability.md → Voice input): `"pieces"` (each `{"type", "text"}` as returned, in order), `"openMs"` (how long the input was open), `"watchBuild"` and `"watchOS"`.
  - `"stop"` → `POST /sessions/:id/cancel` (interrupts the running turn; the turn ends and anything queued is delivered, as usual).
  - `"sendNow"` → `POST /sessions/:id/queue/flush` (interrupts Claude's current step so it reads the queue now, like the phone's Send now).
  - An action also marks the session read.
  - `"answer"`, `"approve"` and `"deny"` may carry `"requestId"` (from a notification button); it's passed to the server call. When the server answers 409 (the request is no longer pending), the reply is `{"ok": false, "error": "stale"}` (docs/spec-notifications.md → Stale requests).
- **Queued notification button** (`transferUserInfo`, used when the watch handles a notification button and the iPhone isn't reachable): the same `action` or `markRead` message plus `"title"` (the notification's title) and `"button"` (the button id). The iPhone app runs it when it arrives; nothing is replied, so the iPhone app posts the failure notification itself (docs/spec-notifications.md → What a button does).
- **Projects** (`{"type":"projects"}`): calls `GET /projects` and replies `{"projects": [{"name", "path", "lastUsed"}]}`, most recently used first (projects with no `lastUsed` last, then by name), at most 15. `lastUsed` is seconds since 1970, or absent when unknown. Replies `{"error":"signedOut"}` when not signed in and `{"error":"server"}` when the request fails.
- **Create** (`{"type":"create","cwd":"/Users/…/proj"}`): calls `POST /sessions` with that `cwd` and replies `{"id":"s85"}` plus a fresh snapshot that includes the new session, or `{"error":"server"}` (with a snapshot) when it fails or the server returns no id.
- **Live** (`{"type":"live","id":"s12"}`): replies `{"live": <GET /sessions/:id/live, as JSON data>}` (or `{"error":"server"}`), and subscribes the watch to that session for 10 seconds from this request. While subscribed, the iPhone app keeps its own WebSocket to the server open and forwards each `live` frame for that session to the watch the moment it arrives, as `{"type":"liveFrame","frame":<the frame's data>}`. The watch repeats the request every 3 seconds while a session's screen is open, which renews the subscription; when it lapses, the iPhone app closes that WebSocket.
- **Turns from history:** these requests read `GET /sessions/:id/history?limit=1000` and group it into turns. A turn starts at a main-thread user message (yours, or another session's, with that session's name as `from`; slash-command echoes, Claude Code's "[Request interrupted…]" markers and the server's restart nudge don't start turns). Its id is that message's event id. Its prompt is `{"text", "from", "images"?}` the same as the live turn's: the text with uploaded file paths and video notes removed, and `images` for attached photos and video posters. Its blocks are Claude's main-thread thinking, text and tool calls in order (subagent output is left out), each with its time; a tool block carries `tool: {"id", "name", "summary"}` (summary: the command, file or pattern, as the server records it). On failure every one of them replies `{"error": "server"}`.
  - **Prompts** (`{"type":"prompts","id":"s12"}`): replies `{"prompts": [{"id", "text", "from", "at"}]}`, newest first, up to 50, text capped at 200 characters (cut with "…").
  - **Turn** (`{"type":"turn","id":"s12","turn":"<turn id>" | "latest"}`): replies `{"turn": {"id", "prompt": {"text", "from"}, "at", "blocks": [{"index", "kind", "text", "startedAt", "done": true, "tool"?}]}}` for that turn (`latest` = the newest), or `{"turn": null}` when there's none. Thinking blocks keep at most their last 4,000 characters (starting with "…"), text blocks their first 8,000 (ending with "…"); if the turn is still over 60,000 characters, the oldest thinking is dropped first.
  - **Tools** (`{"type":"tools","id":"s12","ids":["toolu_01…", …]}`): replies `{"tools": [{"id", "name", "input", "output", "isError"}]}` in the order asked: what the call ran (its command, file path, pattern with its path, URL or query; otherwise its full input as the server records it; at most 1,500 characters) and its result (at most 3,000, cut with "…"; `null` while it's still running), plus `"images": [<path>, …]` when the result included images (for example Claude read a screenshot; absent otherwise).
- **Image** (`{"type":"image","path":"/tmp/mclaude-screenshots/…"}`): fetches `GET /screenshots/<file name>`, scales it so its longer side is at most 640 pixels (never up), and replies `{"image": <JPEG data>}` at quality 0.7; if that's over 60,000 bytes it tries quality 0.5, then 480 pixels at 0.5, and replies `{"error": "server"}` if it's still too big. A path outside `/tmp/mclaude-screenshots/`, a failed fetch or data that isn't an image replies `{"error": "server"}`.
- **Talk** (Server → Talk above). Each is answered as it arrives, also when the iPhone app was woken in the background for it:
  - **Chunks** (`{"type":"talkChunk","id":"s12","talk":"<talk id>","sentAt":<the watch's clock when it sent this, Unix ms>,"chunks":[{"seq":3,"audio":<bytes>}, …]}`, up to 4, in order): `POST /sessions/:id/talk/:talkId/audio?seq=<n>` for each, one after another; replies `{"text", "through", "delivered": [<seq>, …]}` (the transcript and `through` from the last chunk the server took, and every seq it took), or `{"error": "unsupported"}` on a 501, or `{"error": "server", "delivered": [<seq>, …]}` when any failed. Every reply also carries `"phoneMs"`: the iPhone's ms from receiving the message to replying (telemetry).
  - **Send** (`{"type":"talkSend","id":"s12","talk":"<talk id>","chunks":24,"info":{…}}`): `POST /sessions/:id/talk/:talkId/send`; replies `{"ok": true, "text", "status"}` plus a fresh snapshot, `{"ok": false, "missing": [<seq>, …]}` on a 409, or `{"ok": false, "error": "server"}`. It also marks the session read, like an action. `info` is the watch's record of the talk, which the iPhone app logs (docs/plan-observability.md → Voice input).
  - **Cancel** (`{"type":"talkCancel","id":"s12","talk":"<talk id>","info":{…}}`): `DELETE /sessions/:id/talk/:talkId`; replies `{}`.
- If the iPhone app isn't signed in, every request replies with `error: "signedOut"`.

### Snapshot

```
{
  "fetchedAt": <date>,
  "error": "signedOut" | "server" | null,
  "sessions": [
    {
      "id": "s12",
      "name": "<display name>",
      "project": "<project name>",
      "state": "waiting" | "working" | "idle" | "starting" | "restarting" | "notRunning",
      "since": <date>,                      // when the state began (last status change)
      "inputAt": <date>,                    // your last input (the server's lastInputAt; else `since`)
      "unread": true | false,               // the server's unread flag
      "background": <n>,                    // background tasks still running (0 when none)
      "kind": "question" | "plan" | "tool" | null,
      "question": "<first question / request>" | null,
      "questions": [{"question", "options", "multiSelect"}] | null,
      "recap": {"goal", "progress", "next", "nextBy", "at"} | null,
      "lastText": "<last assistant message, Markdown, ≤ 600 chars>" | null,
      "queue": [{"id": "q3", "text": "<queued message>"}] | null   // the server's queue, oldest first
    }
  ]
}
```

- `state` follows the drawer's rules: `starting` / `restarting` / `notRunning` while the process isn't running; otherwise `working`, `waiting` (waiting for input, needs approval, plan ready) or `idle` (idle, unknown).
- `sessions` is ordered like the iPhone drawer: newest `inputAt` first, with the Ops session last.
- `lastText` keeps the message's Markdown. Past 600 characters it's cut at the last line break (or else word boundary) before the limit and ends with "…"; a code block left open by the cut is closed.
- `error: "server"`: the session list couldn't be fetched; `sessions` is the last good list.

## Watch app

### Session list

```
┌──────────────────────┐
│ MClaude         9:41 │
│ ● Fix deploy         │  ← blue dot
│   2m                 │
│ ● Weekly meals       │  ← green dot
│   5m                 │
│ ○ mclaude-v1 watch   │  ← clay ring
│   20m                │
│ ● Drawer/resume      │  ← clay dot
│   1h                 │
│ Read · 14          › │
│ Updated 9:41         │
└──────────────────────┘
```

- **One list, no sections:** every session that needs you, is working, has background work running or is unread, in the snapshot's order (newest `inputAt` first, Ops last). Status never changes the order.
- **Row** (two lines): a dot and the name (one line, semibold); then the age of your last input (`inputAt`), muted (`now`, `14s`, `2m`, `3h`, `2d`). Tapping a row opens the session.
- **Dot**, the first that applies: blue (filled) = needs you; clay (filled) = working; clay ring (hollow) = background work running; green (filled, `#65BB30`) = unread.
- **Read row:** `Read · <count>` with a chevron, shown when any read session exists; it opens the Read list.
- **Footer:** `Updated <time>`, or `iPhone not reachable · updated <time>`, or `Can't reach the Mac · updated <time>`.
- **New session** (`plus`, a round clay button in the bottom bar, labelled "New session"): opens the New session screen. Shown whenever the list is (a snapshot exists and you're signed in).
- **States:** no snapshot yet → spinner and "Connecting to iPhone…" (or "iPhone not reachable" once a refresh failed); `signedOut` → "Sign in to MClaude on your iPhone."; no sessions at all → "No sessions".

### New session

```
┌──────────────────────┐
│ ‹ New session   9:41 │
│ mclaude-v1           │
│   2m                 │
│ me                   │
│   1h                 │
│ dotfiles             │
│   3d                 │
└──────────────────────┘
```

- Titled "New session". A spinner while the projects load (`projects` request), then one row per project: the name (one line, semibold), then when it was last used, muted, in the list's age format (no second line when unknown).
- **Tapping a project** creates a session there (`create` request). The row shows a spinner and the other rows are disabled meanwhile. Success plays the success haptic and opens the new session's screen in place of this one, so Back returns to the session list. Failure plays the failure haptic and shows "Couldn't start the session. Try again." at the top, and the rows work again.
- The new session starts empty; its screen shows no turn until you send something with Compose.
- "No projects" when the list is empty; "Couldn't load projects" with a Retry button when the request fails or the iPhone isn't reachable.

### Read list

Titled "Read". Every other session (idle, read, no background work, or its process isn't running), in the snapshot's order, with the same two-line rows (no dot). Tapping opens the session.

### Turn view (the session screen)

Tapping a session opens straight into one turn: the one Claude is streaming, or the last completed one. It reads top-down like a short conversation: the prompt first, then the whole turn.

```
┌──────────────────────┐
│ ‹ Fix deploy     (⟲) │  ← History: small title-bar button
│ ● Working · 2m       │  ← one small status line
│        ┌───────────┐ │
│        │ fix the   │ │  ← the prompt that started the turn
│        │ retry bug │ │
│        └───────────┘ │
│ The retry fires      │  ← thinking: muted
│ before the token…    │
│ ▸ Read 3 files · ran │  ← a run of tool calls: tap for what ran
│   2 commands · 41s   │
│ Found it: the retry  │  ← Claude's text: full brightness
│ ignores 401s…▌       │
│ QUEUED               │
│  ┆ use the new token ┆│
│ (■)    (⌨)     (🎤)  │  ← bottom toolbar: Stop, Compose, Talk
└──────────────────────┘
```

- **Above the turn** there's only:
  - **Title bar:** the session name, and **History** as a small round button beside it (`clock.arrow.circlepath`), which opens the History screen.
  - **Status line:** one small muted line: dot, state label (`Needs you`, `Working`, `Idle`, `Starting`, `Restarting`, `Not running`) · age.
- **Which turn:** while Claude works, the live turn (streaming). Otherwise the newest turn, loaded whole from history (`turn` request, `latest`, retried every 3 seconds while the iPhone can't be reached); until it arrives, the live turn's blocks if it has any, else Claude's last message (the snapshot's `lastText`). When a new turn starts (the live turn's number goes up), the screen clears to that turn.
- **The prompt** first: a right-aligned bubble (raised card colour, 12pt radius), in full. A message from another session gets a small muted `From <name>` label above it. Its images (attached photos, or a video's poster with a small `play.fill` badge) sit above the bubble, right-aligned, as 44pt square thumbnails (cropped to fill, 8pt radius), wrapping to more rows. An attachment-only message shows just the thumbnails, with no bubble; one with no images and no text reads "Attachment" (muted). Tapping a thumbnail opens the Image screen.
- **Then the turn, in order, nothing trimmed** beyond the relay's caps:
  - **Thinking** in the muted text colour with inline Markdown.
  - **Text** in the primary colour with its full formatting (headings, lists, bold, code).
  - **Tool runs:** each run of consecutive tool blocks is one tappable line (muted, with a `chevron.right`): what ran, joined with " · ", then its time. What ran counts the run's tools by kind: `Read`/`Grep`/`Glob` → "read N files" / "searched N times"; `Bash` → "ran N commands"; `Edit`/`Write`/`NotebookEdit` → "edited N files"; `WebFetch`/`WebSearch` → "searched the web"; `Agent`/`Task` → "ran N agents"; anything else → its name ("used Playwright"). The first part is capitalised ("Read 3 files · ran 2 commands"). The time is `⋯ 12s` counting up while the run is going, then `41s` (or `2m 5s`). Tapping it opens the Tool run screen for those calls.
  - A block still being written ends with a clay cursor. While a turn is starting and nothing has arrived yet: "Starting…".
- **Sending a prompt** (Compose or Talk) while Claude isn't working clears the screen at once to your prompt as the first message, with "Starting…" below it, until the new turn arrives. While Claude is working, what you send joins the queue (shown under the turn) and the screen switches when it becomes the next turn.
- **Queued:** under the turn, when the session's queue isn't empty: a small muted `QUEUED` label, each queued message (oldest first) as a muted bubble with a dashed outline, and "Claude reads these at its next step".
- **Waiting on you**, under the turn:
  - **Question** (`kind: "question"`): a card per question with its text and its options as rows (radio for single-select, checkbox for multi-select), plus **Other…**, which opens text input (dictation, Scribble or keyboard) and selects Other with that text. **Send** (clay capsule) is enabled once every question has an answer; it sends `answer`. Single-select: the option label (or the Other text). Multi-select: ticked labels in option order, Other text last, joined with ", ".
  - **Plan or tool permission** (`kind: "plan"` / `"tool"`): the request text, then **Approve** (clay capsule) and **Deny** (secondary) buttons.
- **Continue** (secondary capsule, under the turn): when the session isn't working or waiting and its recap's `nextBy` is `"claude"`.
- **Bottom toolbar** (the watch's bottom bar, always in view), round buttons:
  - **Stop / Send now** (leading), only while Claude works: `stop.fill` in the danger colour, labelled Stop, sending `stop` when nothing is queued; `paperplane.fill` in clay, labelled Send now, sending `sendNow` when something is queued. Either way Claude's current work is interrupted; with a queue, Claude reads the queued messages next.
  - **Compose** (`keyboard`, secondary, labelled "Compose"): see Compose below.
  - **Talk** (`mic.fill`, clay, labelled "Talk"), trailing: see Talk below.
  - Compose and Talk are hidden while a question is pending (answer it with the card).
- **In flight:** a button shows a spinner while its action runs, and the action buttons are disabled meanwhile. Success plays the watch's success haptic and refreshes; failure plays the failure haptic and shows "Couldn't send. Try again." under the turn, keeping any selections.
- **Scrolling:** the screen opens on the latest message. While Claude works, that's the newest line, just above the toolbar. Otherwise it's the start of Claude's last message at the top of the screen (Claude's last item when the turn has no text; at the bottom when the message is short), and above it you can scroll back to the prompt. Until the whole turn has loaded from history, each thing that arrives (Claude's last message from the snapshot, the live turn, then the whole turn) moves the screen to the latest message again, unless you've already scrolled yourself. While Claude writes, the newest line stays in view just above the toolbar (following). On watchOS 11 and later, scrolling it yourself (a drag or the Digital Crown) stops following, and coming to rest at the bottom follows again; a new turn starts at its prompt and follows again. When a followed turn ends and its whole version arrives from history, the newest line stays in view. On watchOS 10 it always follows while Claude writes.
- **Push, then poll:** while the screen is open the watch asks the iPhone for the live turn (`live` request) when it opens and every 3 seconds, and applies each pushed `liveFrame` as it arrives. A frame applies only when its `turn` matches and it continues from the blocks the watch has (no gap in `index`); otherwise the watch re-requests the live turn. If no frame has arrived for 1.5 seconds while the turn is active, the watch requests the live turn every second until frames resume. When a turn ends, the watch refreshes so the state catches up and loads the finished turn whole from history.
- **Read:** opening the screen marks the session read (and again when an update arrives while it's open).
- The screen updates in place and goes back to the list if the session ends.

### History

Titled "History". A spinner while it loads, then your past prompts (`prompts` request), newest first. Each row: the prompt in up to 2 lines (another session's message starts with a muted "From <name>:") and its age. Tapping one opens that turn in the turn view, read-only: the same prompt and turn rendering (loaded with the `turn` request), opening on Claude's last message the same way, with no toolbar and no Stop, Continue or cards. "No prompts yet" when there are none; "Couldn't load history" with a Retry button when the request fails or the iPhone isn't reachable.

### Tool run

Titled with the run's summary ("Read 3 files · ran 2 commands"). A spinner while it loads (`tools` request for the run's calls), then each call in order:
- its tool name in a small semibold line, then what it ran (the command, file or pattern) in a small monospaced font;
- its output in a small monospaced font on a raised card (wrapping, not scrolling sideways), in the danger colour when it was an error; "Running…" while it has no result yet. An empty output with images shows no card;
- the images the result included, each the full width, scaled to fit (at most 140pt tall, 8pt radius). Tapping one opens the Image screen.
"Couldn't load the tools" with a Retry button when the request fails or the iPhone isn't reachable.

### Images

Images load only when they're on screen (`image` request, one per image), and the watch keeps the last 30 it loaded in memory, so scrolling back or reopening the turn doesn't fetch them again. While loading, an image's place is a raised rounded box with a small spinner; if it fails, the box shows `photo` (muted), and tapping it tries again.

**Image screen:** the image on black, fitted to the screen. Turning the Digital Crown zooms from 1× to 4×; while zoomed, dragging pans it (within the image's edges); a double tap goes back to 1×. Back returns to where you were.

### Compose

- Tapping **Compose** opens the watch's system text input, which offers dictation, the keyboard and Scribble. With dictation, the text appears as you speak, and you tap **Done** when you're finished. The transcription happens on the watch; the iPhone only relays the message.
- **Done** with non-blank text sends it right away as `reply` (while Claude is working, the server queues it as usual). The button shows a spinner while sending; success plays the success haptic; failure plays the failure haptic, shows "Couldn't send. Try again." and keeps the text: the next tap of Compose offers it as a suggestion at the top of the input, so one tap sends it again. A successful send clears it.
- **Cancel**, or Done with nothing entered, sends nothing.
- If the text input can't be opened, the failure haptic plays.

### Talk

```
┌──────────────────────┐
│ (✕)        ● 0:42    │  ← Cancel; red recording dot and time
│ I want the session   │  ← your words, transcribed as you speak
│ screen to show what  │
│ commands were run…   │
│                      │
│ (      Send       )  │  ← clay capsule
└──────────────────────┘
```

- **Tapping Talk** opens the Talk screen over the session screen and starts recording at once (the start haptic). The first time, watchOS asks for microphone access; refused → "Allow the microphone for MClaude in Settings." with a Close button.
- **While recording:** a red dot and the elapsed time (`0:42`), and the transcript so far in the primary colour, newest line kept in view. Before any words: "Listening…" (muted). The audio goes to the Mac in half-second chunks through the iPhone (Relay → Talk), up to 4 chunks per message and up to 4 messages at a time, so a slow link to the iPhone still carries more than real time; each reply carries the transcript so far, and the screen shows the reply with the highest `through` it has had.
  - Chunks with no reply within 10 seconds, or that weren't delivered, are sent again after a second, up to 3 times.
  - While the iPhone can't be reached, recording goes on and a muted "iPhone not reachable · still recording" line shows; the chunks go when it's back.
  - `unsupported` → recording stops and "This Mac can't transcribe. Use Compose." shows with a Close button.
  - Recording stops by itself at 10 minutes (the stop haptic); Send still works.
  - Lowering your wrist doesn't stop recording (the app keeps the microphone in the background). If watchOS interrupts the microphone (a call, Siri), recording stops and what was recorded is kept; Send still works.
- **Send** (clay capsule): stops recording, sends every chunk the Mac hasn't confirmed yet (no try limit now) and waits while they keep arriving, until all are confirmed or none has been for 5 seconds; then `talkSend`. The button shows a spinner meanwhile. `missing` → those chunks again the same way and another `talkSend`, at most twice.
  - `sent` or `queued` → the success haptic, the screen closes and the session screen shows your prompt as with Compose (a sent prompt clears the screen to it; a queued one shows in the queue).
  - `empty` → the screen closes with nothing sent.
  - Failure (no reply within 20 seconds, `error`, or still missing) → the failure haptic and "Couldn't send. Try again." with Send still there; the recording is kept. The transcript so far becomes Compose's retry suggestion.
- **Cancel** (✕, top left): stops recording, sends `talkCancel` and closes. Nothing is sent to the session.
- Stop/Send now, Compose and Talk are on the session screen behind it; the Talk screen has only Cancel and Send.

### Notifications

Tapping a MClaude notification on the watch opens the app on that session's screen. A notification for the session whose screen is already open shows no banner and marks the session read. A notification's buttons (Allow, Reply, …) are handled by the watch app when the tap reaches it: it sends the matching relay action to the iPhone app (docs/spec-notifications.md → Acting from a notification).

### Refreshing

While the app is on screen it refreshes when it appears and every 15 seconds. A request with no reply within 10 seconds counts as "iPhone not reachable" (a late reply still applies). Refreshing stops while the app isn't on screen.

### Formatting

Claude's text keeps its Markdown everywhere on the watch, never shown as raw `**`, `#` or backticks:
- **Block formatting** (headings; paragraphs with inline bold, italic, inline code and links; bulleted and numbered list items with their marker and a hanging indent; quotes muted with a bar; code blocks in a small monospaced font on a raised card, wrapping; tables as their rows in a small monospaced font; horizontal rules as a thin divider): Claude's text in the turn view.
- **Inline formatting** (bold, italic, inline code, links): thinking, prompts, question text, option labels, and plan/tool request text.

## Look

Black background. Text `#FAF9F5` / `#C2C0B6` / `#9C9A92`; raised cards `#30302E` with a 12pt radius; clay `#D97757` (working dot, primary buttons, tint); link blue `#5BA4E6` (needs-you dot); green `#65BB30` unread dot. System fonts (SF Pro).

## Packaging

A watchOS 10+ app embedded in the iPhone app (bundle id + `.watchkitapp`), same version and build number, shipped in the same TestFlight build.

## Scope

Not in this version: a complication, talking to the hub from the list, ending sessions from the watch, and a recap card on the iPhone.
