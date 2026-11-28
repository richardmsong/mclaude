# Notifications

How mclaude-server tells you a session needs you or finished, and how you act on it without opening the app. This is the one place for push rules; other docs link here.

## Decisions (Richard)

| Topic | Decision |
|---|---|
| Goal | Act from the notification, on the iPhone and the watch (2026-11-13). |
| Noise | A notification goes away once you've read it anywhere (2026-11-13). |
| Finished pushes | Every finished turn you haven't read gets one; no minimum duration (2026-11-13, replacing the 5-minute threshold: "Drop it entirely"). A reply that already fits is sent as is, so short turns cost no Haiku call. |
| Body length | Bodies are written to fit the banner: one or two Haiku-written sentences, at most 180 characters, about what a collapsed iPhone banner shows (2026-11-13; raised from 100: "180 is good"). |
| Tool permissions | The body shows the real command, never a summary: you decide on what will actually run (2026-11-13). |
| Plans | Approve from the notification only when the whole plan fits: at most 300 characters of plain text. Longer plans open the app (2026-11-13). |
| Read aloud | Use the system's Announce Notifications on AirPods; no read-aloud feature in the app for now (2026-11-13). |
| Order | Step 1: actions, clearing, Haiku bodies. Step 2 (not built yet): a notification service extension for one button per question option (2026-11-13). |

## Pushes

The server sends Apple push notifications to every registered device (the app registers its token after sign-in). All of them carry the session in the payload, are grouped by session, and replace the previous notification for the same session, so a session shows at most one notification. Title: the session name, unless noted.

| Kind | When | Body | Buttons |
|---|---|---|---|
| `finished` | A turn ends, however long it ran. Not for interrupted turns or peer turns, and not when the session was read by the time the push is ready (Skipped when stale). | The turn's last reply when it fits in 180 characters (markdown markers removed, whitespace collapsed), else a summary of it (Bodies). With no reply text: `Finished after N s` under a minute, else `Finished after N min`. | Reply · Mark read |
| `question` | A session starts waiting on a question. | The first question (Bodies). With exactly one question, a second line lists its options as written, joined with ` · `. | One question: Reply. Several: none. |
| `plan` | A session starts waiting on plan approval. | Short plan: the whole plan. Long plan: a summary. No plan text: `Approve the plan?` | Short plan: Approve · Reject. Otherwise none. |
| `tool` | A session starts waiting on a tool permission. | `Allow <tool>? <what it would run>`: the command, file path, pattern or prompt, whitespace collapsed, cut at 200 characters with `…`. Never summarized. | Allow · Deny |
| `blocked` | The first auto-mode denial in a turn (docs/design-claude-uplift.md → Permissions (auto mode)). At most one per turn. | `Blocked: <tool> · <rule>`, or `Blocked: <tool>` with no rule name. | Reply · Mark read |
| `ops` | The Ops service reports a finding (docs/plan-observability.md → Ops session), through `POST /push/notify`. | As sent by Ops. Title as sent. | Reply · Mark read when its session is on this server; otherwise none. |
| `test` | `POST /push/test`. | `Test notification from mclaude-server` | none |
| `bedrockKey` | The Bedrock key is 30 minutes from expiring, and again when it expires (docs/plan-bedrock-key.md → Expiry pushes). Not tied to a session: `sessionId` is `""`, thread and collapse id `mclaude-bedrock-key`. Tap opens Settings → Bedrock key. | As in that doc. Title as in that doc. | none |

`question`, `plan` and `tool` are the "needs you" pushes: one per pending request. A peer turn never sends `finished`. A pending request in a peer turn still sends its needs-you push, because it makes the turn no longer quiet.

- **Short plan:** the plan with markdown markers (`**`, `__`, `` ` ``, `#`, `> `, leading `- ` / `* `) removed, blank lines dropped and spaces inside each line collapsed. It's short when that text is at most 300 characters, newlines not counted. The body is that text, lines kept.
- **Skipped when stale:** a push isn't sent if, by the time its body is ready (right away, or after Bodies), its request is no longer pending (needs-you) or the session was read (`finished`).

### Bodies

`finished` replies, long plans, and questions over 180 characters are rewritten by a one-shot call to the Haiku model, run outside the session like session titles and recaps. It's a separate call from the recap, so a push never waits for a recap. A call takes about 8–12 seconds, so these pushes arrive that much later than the event.

- **Input:** what the push is about (the turn's last reply, the question, or the plan), up to 6,000 characters (a longer text keeps its first and last 3,000 characters).
- **Output:** one or two short sentences, at most 180 characters together: what happened or what's being asked, and what's next when the text says so, in the session's own terms. No preamble, no quotes, no markdown. Line breaks in the reply become spaces; a longer reply is cut at a word boundary with `…`.
- **Fallback:** if the call fails, returns nothing, or takes more than 25 seconds, the body is the input with markdown markers removed and whitespace collapsed, cut at 220 characters with `…`.
- Option labels, tool commands, Blocked and Ops bodies are never rewritten.

### Payload

```
{"aps": {"alert": {"title": "...", "body": "..."}, "sound": "default",
         "thread-id": "<session id>", "category": "<category>"},
 "sessionId": "s12", "kind": "finished|question|plan|tool|blocked|ops|test|bedrockKey",
 "requestId": "<pending request id>",     // question, plan, tool
 "question": "<exact question text>"}     // question with one question
```

`category` is omitted when the push has no buttons. Older app builds ignore the extra fields.

## Acting from a notification

### Buttons

| Category | Buttons |
|---|---|
| `MCLAUDE_TOOL` | **Allow**, **Deny** (destructive) |
| `MCLAUDE_PLAN` | **Approve**, **Reject** (destructive) |
| `MCLAUDE_QUESTION` | **Reply** (text input, placeholder "Your answer") |
| `MCLAUDE_REPLY` | **Reply** (text input, placeholder "Message"), **Mark read** |

- Allow, Approve and Reply require an unlocked device: on the iPhone lock screen they ask for Face ID first. On the watch, being on your wrist and unlocked is enough.
- On the watch, Reply opens the system text input (dictation, Scribble, keyboard).
- Tapping the notification itself opens that session, as before.

### What a button does

The iPhone app runs the action in the background without opening, using the same server calls as the watch's actions (docs/plan-watch-app.md → Relay):

| Button | Server call |
|---|---|
| Allow, Approve | `POST /sessions/:id/approve` with `{"requestId"}` |
| Deny, Reject | `POST /sessions/:id/cancel` with `{"requestId"}` |
| Reply (question) | `POST /sessions/:id/answer` with `{"answers": {"<question>": "<text>"}, "requestId"}` |
| Reply (other) | Sends the text as a message to the session |
| Mark read | `POST /sessions/:id/read` |

- After a successful action other than Mark read, the app also marks the session read.
- When the watch app is the one that receives the button tap, it sends the action to the iPhone app through the relay (`action` with `approve`, `deny`, `answer` or `reply`, plus `requestId`; or `markRead`), and the iPhone app makes the same call. If the iPhone isn't reachable at that moment, the watch queues the message instead and the iPhone app runs it when it arrives (docs/plan-watch-app.md → Relay → Queued notification button). The watch marks the session seen locally right away.
- **Who reports a failure:** the watch, when it got a reply saying the action failed or no reply within 20 seconds (it doesn't retry, so an action never runs twice); the iPhone app for its own buttons and for queued watch buttons.
- Empty Reply text does nothing.
- **Failure:** if the call fails (no network, server error), the app posts a local notification for that session: title = the session name, body `Couldn't <allow|deny|approve|reject|send your reply|mark it read>. Tap to open.` When the server answers 409 because the request was already handled, the body is `No longer waiting. Tap to open.` Tapping it opens the session.

### Stale requests

`approve`, `cancel` and `answer` accept an optional `requestId`. When it's given and the session isn't waiting on that request (it was answered elsewhere, or a newer one replaced it), the server does nothing and answers 409 `{"error":"request no longer pending"}`. In particular `cancel` with a `requestId` never interrupts a running turn. Without `requestId` the endpoints behave as before.

## Clearing notifications

A session's notification counts as read once the server's `notified` flag for it clears.

- **Set** when the server sends a push for that session (any kind except `test`; `ops` only when its session id is a session on this server).
- **Cleared** when any device marks the session read (`POST /sessions/:id/read`, also when it isn't unread), when you give the session input (a message, an answer, an approval or denial, a key), when the pending request ends in any way, and when the session is ended.
- **In the sessions list:** each session gains `"notified": true`, omitted when false. k8s sessions omit it.

Removal happens in three ways:

1. **The iPhone app** removes its delivered notifications for every session in a sessions list it receives (WebSocket update or fetch) that has no `notified` flag, and for sessions no longer in the list. Notifications without a session (test) stay.
2. **A silent push:** when a session's `notified` flag clears, the server sends a background push (`content-available`, low priority) `{"aps": {"content-available": 1}, "clear": ["s12"]}` to every device; the iPhone app removes that session's delivered notifications. iOS may delay or drop these, so this is best effort.
3. (Step 2, not built yet: each new push also removes stale ones.)

Removing a notification on the iPhone also removes its mirrored copy on the watch.

- The iPhone app marks a session read when its screen is shown with the app in the foreground and the session is unread **or notified**, so a notification for the session you're looking at goes away.
- On the iPhone, a notification for the session on screen shows no banner (unchanged).
- On the watch, a notification for the session whose screen is open (watch app in front) shows no banner and marks the session read, which clears it everywhere.

## Read aloud

There's no read-aloud feature in the app. With AirPods connected to the iPhone or the watch, Siri can read MClaude notifications aloud: iPhone Settings → Notifications → Announce Notifications → on, then MClaude → on. The short bodies keep it brief.

## Scope

Not built yet (step 2): a notification service extension that turns each question option into a button and removes stale notifications whenever a new push arrives.
