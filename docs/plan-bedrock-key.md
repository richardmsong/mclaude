# Claude backend and Bedrock key (switch and update from the phone)

## Overview

Every Claude process on the laptop, including every MClaude session, reaches Claude through one of two **backends**:

- **Subscription:** the laptop's Claude Code sign-in to an Anthropic subscription, or a session's own Claude OAuth token. A session's token is passed to Claude only when it is one (it starts `sk-ant-oat`). The app's own MClaude session token (`mcs_…`), which sessions may carry from when they were created, is never passed: the Anthropic API rejects it with `401 Invalid bearer token`, so such a session uses the laptop's sign-in.
- **Bedrock:** Amazon Bedrock with a **short-term Bedrock API key**. The key lives in `~/.claude/settings.json` → `env.AWS_BEARER_TOKEN_BEDROCK`. A short-term key lasts at most 12 hours. When it expires, every turn in every session on Bedrock fails.

The backend is `env.CLAUDE_CODE_USE_BEDROCK` in the same file, so it's laptop-wide: it applies to terminal sessions too. MClaude lets Richard switch it from the phone. Switching to the subscription keeps the Bedrock key in the file, so switching back is one tap while the key is still valid.

Generating a key means signing in to the AWS console with a passkey. Browser automation on the laptop can't do that sign-in: AWS rejects it even with the right password and passkey. Signing in on the phone works. So the phone is where a new key comes from:

1. On Bedrock, MClaude warns that the key is about to expire, or a session shows that it has.
2. Richard opens the AWS console from MClaude, generates a short-term key and copies it.
3. He pastes it into MClaude. The server checks it with Bedrock, installs it, switches to Bedrock, and continues every session that died on the old key.

The laptop is headless, so none of this needs a step on the Mac. The scope is the iOS app and mclaude-server.

## Decisions

| Decision | Choice | Rationale |
|----------|--------|-----------|
| Where the key comes from | **Pasted on the phone** after generating it in the AWS console (Richard). | Automated sign-in on the laptop fails; the phone's sign-in works. |
| Entry points | A **Claude backend** row in Settings (the backend picker and the key on one screen, Richard 2026-12-03), plus a **warning row at the top of the drawer** when on Bedrock and the key has expired or has under an hour left (Richard). | |
| Backend scope | **Laptop-wide**, through `env.CLAUDE_CODE_USE_BEDROCK` in the user `settings.json`. | `settings.json` env overrides any env the server passes to a Claude process, so a per-session backend can't win over it. |
| Subscription value | `CLAUDE_CODE_USE_BEDROCK` is written as `"0"`, never removed. | Observed on CLI 2.1.335: a running process that loaded `"1"` keeps using Bedrock when the variable is deleted from the file, but its next turn uses the Anthropic API when the value becomes `"0"`. |
| Key expires while on Bedrock | **Stay on Bedrock and warn** (Richard 2026-12-03). No automatic fallback to the subscription. | |
| Installing a key | **Switches to Bedrock** (Richard 2026-12-03). | Pasting a key means he wants to use it. |
| Expiry warnings on the subscription | **Silenced** (Richard 2026-12-03). The pushes and the drawer row are only for the Bedrock backend. The screen still shows the key's status. | |
| Expiry warning | A push **30 minutes before** expiry and another **at expiry**. Tapping either opens the Claude backend screen (Richard). | |
| Failed turns | A **Bedrock key expired** card in the transcript with an **Update key** button (Richard). | |
| Continuing afterwards | **Automatic.** Installing a key, or switching to the subscription, continues every session whose last turn failed on the old key, without any per-session step (Richard: "I don't want to have to continue everything manually"). | Several sessions die at once when the key expires. |
| Restarting sessions | **Not needed**, for a new key or a backend switch. | Observed on CLI 2.1.322: a running Claude process reloads `settings.json` env vars when the file changes, and reads the key again for every request. A bogus key installed mid-session made the next request fail with 403; a good one makes the next request succeed. On CLI 2.1.335 the backend switches the same way, in both directions, from the next turn. A turn whose retries are already running finishes on the backend it started on. |
| Who can use it | The **laptop owner** only, like MCP servers. | It changes laptop-wide config. |
| Showing the key | **Never.** The server never sends the key to the app, and never logs or echoes it. | It's a credential. |

## Background: the key

- **Format:** `bedrock-api-key-` followed by base64 (standard alphabet, padding optional) of a SigV4-presigned URL without its scheme, e.g. `bedrock.amazonaws.com/?Action=CallWithBearerToken&X-Amz-Algorithm=…&X-Amz-Credential=…&X-Amz-Date=20261128T031500Z&X-Amz-Expires=43200&…`.
- **Issued / expires:** `X-Amz-Date` (UTC, `yyyyMMdd'T'HHmmss'Z'`) is when it was issued; adding `X-Amz-Expires` seconds gives when it expires. A key whose URL lacks either is **unrecognized**: it may still work, but its expiry is unknown.
- **Region:** Claude uses `env.AWS_REGION` from the same file. Today that's `us-east-1`.
- **When it fails:** Claude retries a failed request 10 times over about 4 minutes (`api_retry`, `error_status` 403, `error` `authentication_failed`). Then the turn ends with an assistant message from model `<synthetic>`, marked `isApiErrorMessage` with `error: "authentication_failed"`, whose text starts `AWS authentication failed · refresh your AWS credentials`. A key installed during the retries is picked up by the next retry, so that turn recovers by itself.

## Server

### Key state

The server reads the key from `~/.claude/settings.json` whenever it needs the state; it doesn't cache the key. The state is one of:

- `missing`: no `env.AWS_BEARER_TOKEN_BEDROCK`, or it's empty.
- `unrecognized`: a value that doesn't decode as above.
- `expired`: the expiry has passed.
- `ok`: the expiry is in the future.

### Backend

The server also reads the backend from the same file each time:

- `bedrock`: `env.CLAUDE_CODE_USE_BEDROCK` is `"1"` or `"true"` (any case).
- `subscription`: anything else, including missing or `"0"`.

**Subscription sign-in:** the laptop counts as signed in when the login keychain has a generic password with service `Claude Code-credentials`. The check only looks the item up; it never reads the secret, so macOS shows no prompt.

### Endpoints

All three use the same auth as the MCP server routes: **403** `{"error":"forbidden"}` for a signed-in user who isn't the laptop owner.

**`GET /bedrock/key`** → 200:

```
{"backend": "bedrock|subscription",
 "subscriptionSignedIn": true,
 "state": "ok|expired|missing|unrecognized",
 "issuedAt": "2026-11-28T03:15:00Z",      // ok, expired
 "expiresAt": "2026-11-28T15:15:00Z",     // ok, expired
 "region": "us-east-1",                   // env.AWS_REGION, default "us-east-1"
 "consoleUrl": "https://us-east-1.console.aws.amazon.com/bedrock/home?region=us-east-1#/api-keys?tab=short-term"}
```

**`PUT /claude/backend`** with body `{"backend": "bedrock|subscription"}`:

1. Any other value: **400** `{"error":"backend must be bedrock or subscription"}`.
2. **Guards:**
   - To `bedrock` with a key that's `missing`: **409** `{"error":"No Bedrock key is installed. Paste a key below to use Bedrock."}`.
   - To `bedrock` with a key that's `expired`: **409** `{"error":"The Bedrock key has expired. Paste a new key below to use Bedrock."}`.
   - An `unrecognized` key is allowed: it may still work.
   - To `subscription` when the laptop isn't signed in: **409** `{"error":"This Mac isn't signed in to a Claude subscription. Stay on Bedrock, or sign in to Claude Code on the Mac."}`.
3. **Already on that backend:** nothing is written; 200 with the `GET` body and `"continued": []`.
4. **Write:** set `env.CLAUDE_CODE_USE_BEDROCK` to `"1"` for Bedrock or `"0"` for the subscription, the same way an install writes the key: backup to `settings.json.bak-bedrock`, only that value changes (byte for byte when the variable already exists, otherwise it's added and the file is pretty-printed), written through a temporary file and renamed. The key and `AWS_REGION` are never removed. Unreadable or non-JSON file: **500** `{"error":"Couldn't update settings.json: <reason>"}`, nothing written.
5. **Continue failed sessions** (below), only when switching to `subscription`.
6. **200**: the `GET` body after the switch, plus `"continued": [...]`.

Switches and key installs are serialized together, like two installs. Logging: `mclaude.claude.backend_switched` with the new backend and the count continued.

**`PUT /bedrock/key`** with body `{"key": "<pasted text>"}`:

1. **Clean up:** trim whitespace and newlines.
2. **Format check:** the text must start with `bedrock-api-key-` and decode as above. Otherwise **400** `{"error":"That isn't a Bedrock API key. Copy the whole key from the AWS console, starting with bedrock-api-key-."}`. If it decodes but has already expired: **400** `{"error":"That key has already expired. Generate a new one."}`.
3. **Check with Bedrock:** one Converse call in the region (`env.AWS_REGION`, default `us-east-1`) to `us.anthropic.claude-haiku-4-5-20251001-v1:0`, with the message `hi` and `maxTokens` 1, authorized with `Authorization: Bearer <key>`, timing out after 20 seconds. Any 2xx passes. Otherwise **422** `{"error":"Bedrock didn't accept the key: <AWS's message, or HTTP status>"}`. A timeout or network error is **502** `{"error":"Couldn't reach Bedrock to check the key: <reason>"}`. Nothing is installed when the check fails.
4. **Install:**
   - Copy the current file to `~/.claude/settings.json.bak-bedrock` (mode 600).
   - Write the file with `env.AWS_BEARER_TOKEN_BEDROCK` set to the new key and `env.CLAUDE_CODE_USE_BEDROCK` set to `"1"`, so an install also switches the backend to Bedrock. Every other key keeps its value. When the key variable, `CLAUDE_CODE_USE_BEDROCK` and `AWS_REGION` all exist already, only those two values change and the rest of the file stays byte for byte as it was. Otherwise the missing ones are added (`AWS_REGION` `"us-east-1"`) and the file is rewritten pretty-printed.
   - Write through a temporary file in the same folder, then rename it over the original (mode 600), so no Claude process ever reads a half-written file.
   - If the file can't be read or parsed as JSON, nothing is written: **500** `{"error":"Couldn't update settings.json: <reason>"}`.
5. **Continue failed sessions** (below).
6. **200**: the `GET` body for the new key (so `backend` is `bedrock`), plus `"continued": ["s12", "s40"]`, the ids of the sessions continued, and `"switched": true` when the backend was `subscription` before the install.

Logging: `mclaude.bedrock.key_installed` with `expiresAt` and the count continued, and `mclaude.bedrock.key_rejected` with the reason. Never the key, nor any part of it.

### Continuing failed sessions

Right after a key is installed, or the backend is switched to the subscription, the server goes through every open managed session on this server (k8s sessions aren't covered):

- **Which sessions:** a session qualifies when it isn't running a turn, has no pending request, and its newest event is a Bedrock auth failure. Finding the newest event skips user messages and turn-duration rows. An auth failure is a text event from model `<synthetic>` whose text, trimmed, starts with `AWS authentication failed`.
- **What it gets:** after an install, the message `The previous turn failed because the Bedrock API key had expired. A new key is installed, so continue where you left off.` After a switch to the subscription, `The previous turn failed because the Bedrock API key had expired. Claude now runs on the subscription instead, so continue where you left off.` Either is sent like the server-restart resume message. It's **hidden from the transcript**, live and in history, so the conversation reads on from the error.
- A session without a running process gets it as soon as its process is up, like the restart message.
- **Queued messages:** a session with queued messages gets the continue message first. The queue then drains as usual.
- **Sessions still in Claude's retries** don't qualify yet. Their next retry uses the new key.

### Expiry pushes

A check runs every minute. For the current key's expiry it sends at most one of each push, for a key that's `ok` or has just expired:

| When | Title | Body |
|---|---|---|
| 30 minutes before `expiresAt` | `Bedrock key expires in 30 min` | `Tap to update it before sessions stop.` |
| At `expiresAt` | `Bedrock key expired` | `Sessions can't reach Claude until you update it. Tap to update.` |

- **Payload:** kind `bedrockKey`, with `sessionId` `""` and thread and collapse id `mclaude-bedrock-key`. So the second push replaces the first, and neither replaces a session's notification. The push has no buttons.
- **Once per key:** pushes are tracked by the key's `expiresAt`. A new key re-arms both.
- **Server restart:** after a restart, a threshold already past isn't sent again, except "expired" when the key expired while the server was down and no new key has been installed. That one is sent once at startup.
- `missing` and `unrecognized` keys send nothing.
- **Subscription backend:** nothing is sent while the backend is `subscription`. A threshold that passes while on the subscription counts as sent, so switching back to Bedrock doesn't fire it late.

## iOS app

### Settings row

- A **Claude backend** row in Settings, in its own section directly above **MCP servers**. Icon `key.horizontal`. It's hidden when `GET /bedrock/key` answers 403, like MCP servers.
- The trailing value, muted:
  - Subscription backend: **Subscription**.
  - Bedrock backend: `Bedrock · ` followed by the key's state:
    - `ok`: the time left, as `8 h 12 m left`, or `42 m left` under an hour. In the warning color under an hour.
    - `expired`: **Expired**, in the danger color.
    - `missing`: **Not set**.
    - `unrecognized`: **Unknown expiry**.
- Tapping it pushes the **Claude backend** screen.

### Claude backend screen

```
┌──────────────────────────────────────────┐
│ ‹ Settings        Claude backend         │
├──────────────────────────────────────────┤
│ BACKEND                                  │
│ [   Subscription   |     Bedrock     ]   │
│ New turns in every session use Bedrock,  │
│ including terminal sessions on the Mac.  │
├──────────────────────────────────────────┤
│ CURRENT KEY                              │
│ Status                  ● 8 h 12 m left  │
│ Expires                 Today 3:15 PM    │
│ Issued                  Today 3:15 AM    │
├──────────────────────────────────────────┤
│ NEW KEY                                  │
│ [ Open AWS console                    ↗ ]│
│ ┌──────────────────────────────────────┐ │
│ │ Paste the key (bedrock-api-key-…)    │ │
│ └──────────────────────────────────────┘ │
│ [ Paste ]                 [ Install ]    │
│ In the console: API keys → Short-term    │
│ API keys → Generate. Copy the key, then  │
│ come back and paste it here.             │
└──────────────────────────────────────────┘
```

- **Backend:** a segmented picker, **Subscription | Bedrock**, showing the current backend.
  - The line below it reads `New turns in every session use Bedrock, including terminal sessions on the Mac.` (or `…use the subscription, …`).
  - Tapping the other segment sends `PUT /claude/backend` right away. No confirmation, because switching back is one tap. While it runs, the picker is disabled and a small spinner shows at the end of the line.
  - **Success:** the picker and the screen update from the response. When sessions were continued, the line adds ` Continuing 3 sessions.` (or `1 session`) in the success color until the screen next refreshes.
  - **Failure:** the picker snaps back to the current backend, and the server's `error` text shows in the danger color below the line. A 409 for a missing or expired key also moves focus to the key field.
  - When `subscriptionSignedIn` is false, the **Subscription** segment still shows; tapping it gets the server's 409 text.
- **Current key:**
  - **Status:** a dot and the state. `ok` shows the time left, and the dot is green, or the warning color under an hour. `expired` shows **Expired** with a red dot. `missing` shows **Not set**. `unrecognized` shows **Installed, expiry unknown**.
  - **Expires** and **Issued** appear for `ok` and `expired`, as a relative day plus time in the phone's time zone ("Today 3:15 PM", "Yesterday 9:02 PM", or a date).
  - The time left counts down live while the screen is open.
- **Open AWS console** opens `consoleUrl` in the phone's default browser, not an in-app web view, because the AWS passkey sign-in needs the real browser.
- **Key field:** a secure, single-line field (characters hidden), with no autocorrect or capitalization.
  - **Paste** is the system paste button, so iOS doesn't ask for clipboard permission. It fills the field.
  - Coming back to the app with a `bedrock-api-key-…` string on the clipboard doesn't auto-fill. Richard taps Paste.
- **Install** is clay and enabled when the field isn't empty.
  - While it runs, the button shows a spinner and reads **Checking…**, and the field and buttons are disabled.
  - **Success:** the field clears, Current key and the picker update (the backend is now Bedrock), and a confirmation line in the success color reads `Installed. Expires today 3:15 PM.` When the backend was the subscription before, it adds ` Switched to Bedrock.` When sessions were continued, it adds ` Continuing 3 sessions.` (or `1 session`).
  - **Failure:** the server's `error` text in the danger color below the buttons. The field keeps its text so it can be fixed or retried.
- The screen refreshes the state when it appears and when the app returns to the foreground.

### Drawer warning row

- **When:** the last known backend is `bedrock` and the key state is `expired`, or `ok` with under an hour left. Not on the subscription, not for `missing` or `unrecognized`, and never for a non-owner.
- **Where:** directly below the brand row, above "New session".
- **Look:** a single row with a warning-colored `key.horizontal` glyph and the text **Bedrock key expired** (danger color), or **Bedrock key: 42 m left** (warning color), with a chevron.
- **Tap:** closes the drawer and opens Settings on the Claude backend screen.
- **Refresh:** the state is fetched when the app becomes active and when the drawer opens. The time left is computed locally from `expiresAt`, so the row appears on time without another fetch.

### Bedrock key expired card

- **When it shows:** walking back from the newest event, skipping user messages and turn-duration rows, the first other event is a Bedrock auth failure. That's a `.text` event from model `<synthetic>` whose text, trimmed, starts with `AWS authentication failed`. It's hidden while a turn is running, while a sent message is still pending, and in exports. The test is the same walk as the Context full card. The two can't both show, because the newest event is one or the other.
- **Where:** one row at the bottom of the transcript, below the error and its turn row, and above the queue group.
- **Look:** a raised card with a `key.horizontal` glyph and the title **Bedrock key expired**, then the line "Claude can't reach Bedrock until the key is updated. This session continues by itself once a new key is installed or you switch to the subscription." and a clay **Update key** button.
- **Update key** opens Settings on the Claude backend screen, for any user. A non-owner sees the screen's 403 as "Only the laptop owner can change the Claude backend."
- **Afterwards:** once a key is installed or the backend is switched to the subscription, the hidden continue message starts a turn. The card hides while that turn runs, and the turn's output becomes the newest event, so the card doesn't come back.
- The error text itself still renders as a normal assistant reply above the card.

### Push tap

A `bedrockKey` push opens Settings on the Claude backend screen, closing any open sheet first. In the foreground it shows as a banner, like other pushes.

## Error handling

| Case | Behavior |
|------|----------|
| Pasted text isn't a key | 400 with the format message; nothing installed. |
| Key already expired | 400 "That key has already expired. Generate a new one." |
| Bedrock rejects the key | 422 with AWS's message; nothing installed. |
| Bedrock unreachable or times out | 502; nothing installed. The old key stays. |
| settings.json unreadable or not JSON | 500; nothing written. |
| Two installs or switches at once | Installs and switches are serialized; the second one reads, checks and writes after the first. |
| Switch to Bedrock with no key or an expired key | 409; nothing written. The app snaps the picker back and shows the message. |
| Switch to the subscription when the Mac isn't signed in | 409; nothing written. |
| A subscription turn fails (usage limit, signed out) | Claude's own error shows as a normal reply. No card and no automatic switch back to Bedrock. |
| Server unreachable from the app | The screen shows the app's usual connection error under Install, or under the picker for a switch. The drawer row keeps the last known state. |
| A continued session fails again (the new key was revoked, or the model access is gone) | It ends on a new auth failure; the card shows again. It's continued again only after the next install or switch to the subscription. |

## Scope

- iOS app and mclaude-server only. k8s sessions, the web SPA and the watch app aren't covered.
- Only `env.AWS_BEARER_TOKEN_BEDROCK` and `env.CLAUDE_CODE_USE_BEDROCK` in the user `~/.claude/settings.json`. Project settings, `~/.aws` credentials and other AWS auth methods aren't touched.
- The server never signs in to the subscription. It only checks that the Mac is signed in.
- The server never generates keys itself. It only checks and installs a pasted one.
