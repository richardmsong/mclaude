# Observability MVP: evidence for two live bugs

## Overview

The MVP tests one bet: **if the evidence is captured when a bug happens, Claude can find the root cause without reproducing it.**

The first data collection targets two live bugs:

- **Composer keeps the sent text.** After tapping ↑, the composer sometimes still shows the sent message while the send arrow is grey. The app's model holds "" but the UIKit text view still shows the old text, so the next keystroke would bring it back into the draft.
- **Transcript shifted left.** The transcript sometimes sits against the left edge of the screen, having lost its 16pt left margin.

**Success** means each bug gets a root cause and a fix from the captured data, with no new lag from the instrumentation.

The full target design (server and Claude Code tracing, Ops session, live map, correlation model, sampling and so on) is in `docs/plan-observability-later.md`. None of it is built yet.

## Decisions

Decided with Richard on 2026-11-08.

- **MVP first, no overbuilding.** Only what these two bugs need gets built. Later phases follow from what turns out to be missing.
- **First collection = these two bugs.** Both happen entirely on the phone, so nothing on the server is instrumented yet.
- **The phone sends to the same Mac host name it already uses for mclaude-server** (Tailscale MagicDNS), on the collector's port. `*.mclaude.internal` doesn't resolve today: there's no CoreDNS container, and port 53 is held by the k3d cluster.
- **The old collector was removed.** The May 2026 experiment container `otel-collector` was stopped and removed, so the new collector uses the standard OTLP ports.
- **Rules only observe.** A broken rule records evidence. It never changes the screen, so the bug shows exactly as it happens.
- **Standard OTLP on the wire.**
- **Full content is captured**, including the composer's text.

## Pipeline

- **Docker Compose project `mclaude-obs`**, in the repo's `mclaude-obs/` folder. `./up.sh` starts or updates it. `./query.sh "<sql>"` runs a read-only query.
- **OTel Collector** (contrib 0.152.1):
  - Receives OTLP over gRPC (4317) and HTTP (4318) on all interfaces. OrbStack can't bind a single host IP because containers run in its VM, so this matches how mclaude-server listens on :8377. The phone reaches it over Tailscale.
  - Memory limiter and batching.
  - Exports to ClickHouse with a file-backed persistent queue and unlimited retry, so a ClickHouse restart loses nothing.
  - A backlog drains a few batches at a time: 2 export workers per signal, and each insert may take up to 2 minutes before it's retried. When Docker came back after 2.5 days down (2026-12-25), the default 10 workers per signal and a 10 s timeout turned the backlog into a retry storm: on the swapping Mac inserts took about 50 s, each timed-out insert was sent again while the first copy kept running, and ClickHouse ended up with 60 to 77 inserts at once. Live data stopped landing and every map query ran out of time.
- **ClickHouse** 25.8:
  - Localhost only (8123, 9000).
  - Database `otel`, with the standard OTel tables created by the exporter.
  - Raw data is kept 30 days.
  - ClickHouse's own logs are kept 3 days (`mclaude-obs/clickhouse/system-logs.xml`; text log at warning level), and its profiling logs (trace, processors profile, query thread, views, span) are off. Unbounded, they reached 9.6 GB in a month, about 360 MB a day, next to 367 MB of telemetry, and helped fill the Mac's disk (Ops F-79).
- **Transport:** phone traffic is plain HTTP inside the tailnet; Tailscale (WireGuard) already encrypts it. The app's App Transport Security settings get one exception: insecure HTTP is allowed to `ts.net` and its subdomains (Tailscale names) only. The existing "allow arbitrary loads" setting doesn't cover this, because iOS ignores it while "allow local networking" is also set.

## App telemetry

- **Exporter:** a small built-in OTLP/HTTP JSON exporter, with no OpenTelemetry SDK dependency. It sends logs and spans to `http://<server host>:4318`, where the server host is the one the app is configured with.
- **Resource attributes** on every record:
  - `service.name` = `mclaude-ios`
  - `service.version` and `mclaude.build`
  - `mclaude.install_id`: a stable UUID per install
  - `mclaude.launch_id`: one per app launch
  - device model, OS version, and whether it's the simulator
- **Outbox:**
  - Records are written to an on-disk outbox right away, so they survive the app being killed.
  - The outbox is sent every 5 s in the foreground, and flushed when the app goes to the background.
  - Past 20 MB, the oldest records are dropped, and one "dropped N records" record is sent in their place.
- **Failures:** export failures never affect the app. They're retried on the next flush.
- **Launch record:** each launch sends one `mclaude.app.launch` record with the server host, so every launch proves the pipeline end to end. It also carries the process ID (`pid`).

## Crashes

Added 2026-11-08: build 124 crashed in the foreground (an Objective-C exception from the audio engine when hold-to-talk started) and ClickHouse had no record of it, only vitals that stopped. Three records cover a crash, from fastest to fullest. All are severity ERROR, except `unclean_exit`, which is WARN.

- **`mclaude.app.exception`**, written as the app dies, for an uncaught Objective-C exception:
  - `exception.type` (the exception's name), `exception.message` (its reason) and `exception.stacktrace` (the symbol names the runtime gives, one frame per line), plus the open session ID.
  - It's written straight to the outbox file on the crashing thread before the app aborts, and it's sent by the next launch. Swift runtime traps and signals don't go through this path; the MetricKit record covers them.
- **`mclaude.app.unclean_exit`**, at the next launch, when the previous launch ended while in the foreground:
  - The app keeps a small marker file: the launch ID, process ID, build and app version, whether it's in the foreground, and when that last changed. It's rewritten on every change between foreground and background.
  - At launch, a marker that says foreground means the previous launch died on screen: a crash, a watchdog kill, or iOS ending it for memory. The record carries `previous.launch_id`, `previous.pid`, `previous.build`, `previous.version` and `previous.foreground_since`.
  - A launch that ended in the background (swiped away, or ended by iOS while suspended) records nothing, because that's normal.
- **`mclaude.app.crash`**, from MetricKit, Apple's diagnostics for the app, delivered by iOS at a later launch (usually the next one):
  - `exception.type` (Mach exception type), `exception.code`, `signal`, `termination_reason`, the Objective-C exception's name and message when there is one, and the crashed build and app version.
  - `crashed.pid`, and `crashed.launch_id` when that process ID matches one of the last 20 launches the app has recorded.
  - The body is the full diagnostic as JSON: the call stack tree with each frame's binary name, binary UUID and offset. Frames aren't symbolicated on the phone (see Reading the data).
  - **Hangs, CPU exceptions and disk write exceptions** from the same payload are `mclaude.app.diagnostic` records (WARN), with `kind` = `hang`, `cpu_exception` or `disk_write_exception`, the duration or totals Apple reports, and the same JSON body.
- **Telemetry errors never change app behavior**, here too: a crash record that can't be written is lost, and the app goes on dying exactly as it would have.
- **Unchanged:** the existing error-report client and the server's `POST /telemetry` stay as they are.

## Composer probe

- **Each send is a trace.** Its root span, `composer.send`, lasts the 1 s observation window after the send.
- **At send time, before clearing**, it records:
  - the UIKit text view's actual text
  - whether the view holds marked (still-composing) text
  - the selected range
  - the active keyboard language
  - the model's text
- **For 1 s after the send**, it records each write individually:
  - **Model-side writes:** from → to (text and length), whether the new text equals the sent message, and the source. Sources are the send's clear, the follow-up re-clear (executed or skipped), or other.
  - **Keyboard-side writes to the text view** (typing, autocorrect or prediction commits, dictation): the text, its length, whether it equals the sent message, and whether marked text is present.
  - **Programmatic writes to the text view** (SwiftUI pushing the model's text into UIKit): the view's text is sampled every frame and before every other entry, so a change with no keyboard behind it is recorded with the time it was first seen, at most one frame late.
  - **Marked text starting or ending.**
- **Checks** at 0.1, 0.5 and 1.0 s compare the model's text with the text view's text. A check that finds them apart within 250 ms of a keystroke the model hasn't caught up with yet (`check_deferred` in the timeline) runs again 250 ms later, up to 3 times. SwiftUI takes tens of milliseconds to carry a keystroke into the binding. Ops F-42 (build 159): Richard started his next message 0.51 s after sending, the 0.5 s check landed 35 ms after the keystroke and 52 ms before the model caught up, and it was reported as a desync. In the simulator, typing right after a send hit the same gap at the 1.0 s check (1 of 10 sends); with the recheck, 0 of 10.
- **On a mismatch:**
  - One log record with event `mclaude.rule.broken` and rule `composer_desync`, carrying the full timeline as JSON.
  - The screenshot is captured at the first failed check and uploaded through the server's existing screenshot upload. Its server path arrives as a `mclaude.rule.screenshot` record in the same trace (`uploaded` false if the upload failed).
  - At most one `composer_desync` per minute.
- **Sampling (Richard, 2026-11-08: "maybe not 0% but low"):** the outcome is known when the 1 s window ends, so the app decides then what to export (tail sampling at the source).
  - **Desync:** everything is exported: the `composer.send` span, the send-time snapshot (`mclaude.composer.send`), the timeline (`mclaude.composer.send.settled`), the rule break and the screenshot.
  - **In sync:** the same records for a random 5% of sends, and nothing for the rest. The sampled ones are the comparison set for bad sends.
  - Every exported record carries `mclaude.sampling.rate` (1.0 or 0.05), so counts can be scaled up.
- **Send counter:** every send, sampled or not, adds 1 to the counter `mclaude.composer.sends`, split by `outcome` (`in_sync` or `desync`). It's a standard OTLP cumulative sum, counted from app launch, and written once a minute and when the app goes to the background, whenever it changed. It carries no content. It tells "no breaks" apart from "the probe or the pipeline isn't working".
- **It never changes the text field.**

## Transcript alignment probe

- **What's measured:** the transcript column (the stack of rows; each row carries its own 16pt side padding) against the scroll view's visible frame, whenever either changes.
- **Aligned** means the column's left edge equals the viewport's left edge, and its width equals the viewport's width, both within ±0.5pt.
- **Kept in memory only**, and exported only when a break happens. Ring buffers of the last 30 entries each for:
  - rows wider than the viewport (row ID, kind, width)
  - drawer events: open, close, and the end of every page drag (translation, start point, whether the drawer was open)
  - keyboard show and hide
  - every programmatic scroll, with its source: `pin`, `repin` (with its delay), `stream_follow`, `question`, `question_pill` (`overscroll_recovery`, `history_bottom` and `history_anchor` until build 159; the flipped transcript doesn't need them)
  - every change of the horizontal scroll geometry (offset, content width, container width), with its time
  - viewport size changes
- **Baseline:** once per opened session, a `mclaude.transcript.baseline` record with the first full measurement (viewport, column and scroll geometry, and whether it's aligned), so normal values are on record for each device.
- **Scroll geometry** (iOS 18 and later): the scroll view's horizontal content offset, content width and container width also count. Aligned additionally requires no sideways offset and content no wider than the container.
- **A state must last 300 ms** before it counts as misaligned, because layout passes report one-frame sizes.
- **On becoming misaligned:**
  - One `mclaude.rule.broken` record with rule `transcript_misaligned`. It carries the viewport frame, the column frame, the scroll geometry, the left shift, the widest rows, the ring buffers, and the session ID and event count. The screenshot is captured and uploaded as for the composer probe, with its path in a `mclaude.rule.screenshot` record in the same trace.
  - Each misaligned stretch is its own trace (span `transcript.misaligned`), and the screenshot record sits in it.
  - At most one report per 2 minutes.
- **On becoming aligned again:** a `transcript.realigned` record with how long the misalignment lasted.
- **It never changes the layout.**

## Blank screen probe

Richard, 2026-11-08: "catch whenever the screen is blank. I'm seeing it quite often, especially if the server takes a long time loading."

- **What's measured:** which transcript rows are on screen. Each row view (each instance, with its own token) reports when its visibility in the scroll view changes, and when it appears or disappears. Only these changes run any code.
  - A row is **on screen** when its view has appeared and not disappeared, and its last measured visibility is on. The visibility is kept across a disappear: the lazy stack can fire disappear and then appear again on a view that never moved, and the visibility callback only fires on a change, so it won't report "visible" again (Ops F-9: the rows in the screenshot had last reported "disappeared").
  - Opening another session clears nothing; the old session's row views disappear on their own. Clearing on open wiped rows of the new session that had already reported (Ops F-11: a row reported visible in the same millisecond as the switch, then stayed put).
- **Blank** means a session is open and no row is on screen, for at least 1 s (row swaps during layout leave one-frame gaps), while the app is active. Before the session's events have loaded, that's blank too. A session whose events have loaded and are empty (a new chat) is not blank: there's nothing to show. It becomes blank-eligible again once it has events.
- **Context kept in memory** (same ring buffers as the alignment probe, shared), plus:
  - the session's event loads: start, end, duration, whether they succeeded, and how many events came back
  - WebSocket connection changes, with the reason
- **On a blank:** one `mclaude.rule.broken` record with rule `transcript_blank`, in its own trace (span `transcript.blank`), carrying:
  - the session ID, event count and time since the session was opened
  - the transcript scroll view's state, read only at that moment: vertical and horizontal offset, content size, visible height, insets, and whether it's being dragged or decelerating
  - all the ring buffers, including `offsets`: the scroll offset, content height and visible height over time (one entry per 150 ms, plus any jump over 400 pt; the last 30), so the report shows how the reader got there
  - `stacks`: where the lazy history stack sits (since the flipped list, 2026-11-13, there's no separately laid-out tail: `tail_stack` is `none`), measured from the top of the visible area (`min_y`, `height`). It shows whether the lazy stack still covered the screen when no row in it was built (Ops F-37, build 156: two blanks of 4.5 s and about 17 s, while Richard scrolled about 5,000 pt up in a 499-event session with the keyboard up. The only live rows were the 15 laid out normally at the bottom, and the CPU was idle). The unblank record has it at the blank and at the unblank.
  - a screenshot, as for the other probes
  - a `kind`, also as a record attribute: `rows_offscreen` when the session has events (rows exist and none is on screen), `not_loaded` when it has none yet (its first load is in flight or failed). A `not_loaded` blank must last 3 s, not 1 s: a session opened right after it was created has nothing cached, and its first load took 1.2 s (Ops F-49, build 167). A session that loaded and has no events isn't blank.
  - no checks while the transcript view is off screen: when a session shows its terminal view, the transcript's rows go away, and that was reported as a blank (Ops F-62, build 177)
  - at most one report per 2 minutes **for each kind**, so a slow first load can't use up the report for a rendering blank right after it (F-8: a send-time blank with 200 events went unreported 27 s after a `not_loaded` one)
- **When rows come back:** a `transcript.unblanked` record with how long the screen was blank, its `kind`, and whether it was reported. Every episode, reported or not, carries a body: the scroll view's state read when the blank was confirmed (same fields as the report) and again when rows came back, and all the ring buffers as of that moment.
- **Scroll reasons:** each `pin` entry in the scrolls ring says why it ran: `send` (the user sent a message), `queue` (a sent message landed in the server queue), `events` (the event count changed), `first_load` (0 → N), `open` (the session opened with its events already in memory), `hold` (following, and the bottom went off screen without a user scroll), or `hold_retry` (still off 1 s later). Until build 159 the scrolls ring also recorded each time the overscroll recovery saw the list go past the end of its content or come back (`past_end`), and each recovery it skipped (`overscroll_skipped`). The flipped transcript (build 160) had no overscroll recovery; build 171 added one for the far (oldest) end, noted as `far_end_recovery` (Ops F-50).
- **Saved-copy restores** (docs/design-claude-uplift.md → Saved transcripts) go in the loads ring as `disk_restore`, with the event count and how long the read took. **Older-history pages** go there too, as `history_start` (with the page size) and `history_end` (events added, duration).
- **Diagnostics** (added 2026-11-09, Ops findings F-2/F-5: 14 of 20 reports were false alarms, with the rows on screen, and 6 were real blanks; the earlier data couldn't tell them apart). They only observe; what counts as blank is unchanged.
  - The report carries `visible_instances` (instances whose last visibility is on, appeared or not) and `live_instances` (appeared and not disappeared), with up to 10 examples each. No live instances mean the list built nothing; live instances that are all off mean rows are built and off screen.
  - A `rows` ring of every change: id, instance, visible, live, source (`geometry`, `appear` or `gone`), and the number of distinct row ids on screen after it. It keeps the last 80 changes.
  - A `context` ring: each `context()` call, with whether it opened a session and how many row ids were on screen.
  - A `scene` ring: app active, inactive, background and foreground changes.
  - Whether the bottom sentinel is on screen (`bottom_sentinel_visible`).
  - `mclaude.rule.screenshot` carries `captured_at`, the phone's capture time. The screenshot is drawn at the report; the server's file name is the upload time.
- **It never changes the screen.**

## Scroll jump probe

Richard, 2026-11-12: "I want telemetry to throw whenever it happened" and "We should have telemetry and findings for scrolling bugs. I'm seeing a lot of them pop up." It started with the Weekly Errands transcript, which kept landing about 30 rows above the latest message.

- **What counts as a jump** (iOS 18+; scroll phase and scroll geometry aren't available on 17). Two kinds:
  - `left_bottom`: the transcript is following the bottom (docs/design-claude-uplift.md → Following), the user isn't scrolling, and the bottom sentinel has been off screen for 1 s. By then the pin's re-checks (within 500 ms) and the hold's scroll back (at 150 ms) have run, so a sentinel still off at 1 s means they didn't get it back. First caught as F-32 (build 151). Not counted after the app itself scrolled away on purpose (a pending question or a finding brought into view), until following resumes. Before the hold scrolls or a `left_bottom` counts, the transcript's UIScrollView is read: if it shows the end of the content (within 12 pt), the bottom is in view, and the sentinel state is corrected instead (a `sentinel_resync` scrolls-ring entry). Ops F-35 (build 156): the sentinel's geometry stayed "off screen" after a session switch while a short transcript (430 pt of content in a 742 pt view) sat fully in view. The sentinel only re-reports when it moves, and the hold's scroll can't move a transcript that is already at the bottom.
  - `moved`: the scroll offset moves more than 300 pt within 3 s, while the user isn't dragging or flinging and no app scroll ran in the last 0.8 s. It can move in one jump or as a slide over many frames. Richard's recording at 12:44 on 2026-11-12 (build 147) showed a smooth 2.5 s slide from the end of the latest reply up to his question, right after the app came back to the foreground, with no app scroll in the log. A one-step check misses that. A step counts only for the part bottom anchoring doesn't explain: its offset change minus the change in content height plus bottom inset minus visible height. That leaves out the keyboard opening, rows above settling to their real heights, and new content below while following. A step that leaves the offset where it was counts as nothing. The count starts over on any user or app scroll, and once 3 s have passed since its first step. The move must also last: 0.3 s after the count passes 300 pt, the offset still has to be more than 300 pt away from where it started, after the same correction, with no user or app scroll in between. F-33 (build 154) reported an 1810 pt one-step move during a hold-to-talk start. The scroll view's real offset at the report was still the starting one, and no row's visibility changed. SwiftUI had handed over a geometry from one layout pass that never reached the screen. Scroll animations the app didn't ask for (UIKit scrolling a view into sight) count. Since the flipped list (build 160), a step's change is explained by anchoring (the content height change) or by nothing, whichever leaves less. At the far end, older history loads and height guesses change beyond the reader, and the offset only follows a clamp: a simulator run counted +60 pt, with the content −271 pt, as 331 pt (Ops F-48). A content height change with no offset change is kept for 0.5 s, and explains the next step that moves: SwiftUI can follow a change a layout pass later. Ops F-54 (build 171): content +307 pt, then the offset +323 pt one pass later, was reported as a 323 pt move. Steps that start past the far (oldest) end or end at it don't count: there the offset follows the end itself, as the visible height changes or an overscroll settles, and the oldest rows stay pinned to the top. Ops F-50 (build 169): scrolled to the top of a short session, the keyboard closed with the offset 247 pt past the end, it settled, and that was reported as a 339 pt move. A move that ends at the bottom while following doesn't count either: the scroll view shows the end of the content at the 0.3 s check, so the reader is where following keeps them (a `moved_to_bottom` scrolls-ring entry instead). F-36 (build 156): a drag at the bottom left the offset 380 pt past the end, and the drawer opened. After the drag phase ended, the offset came back to the bottom over 0.1 s, and that return was reported as a 380 pt move.
  - Both kinds carry the scroll phase at the report (`idle`, `animating`, and so on): `animating` with no app scroll points at UIKit, `idle` at layout.
- **Every app scroll is noted** in the scrolls ring, with its source. That ring is also how the probe tells the app's own scrolls from jumps it didn't ask for.
- **On a jump:** one `mclaude.rule.broken` record with rule `transcript_jump` and a `kind` attribute (`left_bottom` or `moved`), carrying:
  - the session ID, event count, time since the session was opened, whether it was following, and whether the bottom sentinel is on screen
  - for `moved`: the total unexplained movement, how long it took and how many steps it took, and the offset, content height, visible height and bottom inset at its start and at the 0.3 s check; and the row ids on screen 0.1 s before it started (`visible_before`), at the check (`visible_now`), and which of the earlier ones are no longer built (`visible_before_gone`: a reload or a turn end replaced them). That tells a lost anchor row from imperfect anchoring. Ops F-52 (build 171): a reload after coming back to the foreground added the reply while the reader was 1,154 pt up, and the view moved; F-46 had the same shape at a turn end. In both, SwiftUI made up about 78% of the content change.
  - the scroll view's state at that moment (same fields as the blank report)
  - all the ring buffers
  - a screenshot, as for the other probes
  - at most one report per 2 minutes for each kind
- Like every rule break, it opens an Ops finding (Ops session → Triggers).
- **It never changes the screen.**

## Queue delivery

Richard, 2026-11-09: queued messages vanished when he switched sessions. The server had handed them to Claude, so they'd left the queue, but Claude hadn't read them yet, so they weren't in the transcript either (docs/design-claude-uplift.md → Queue group). These records show each queued message's whole trip, and what the phone was shown at each step.

- **Server** log records, each with `mclaude.session_id` and `mclaude.queue_id`:
  - `mclaude.queue.queued`: a message went into the queue (`mclaude.queue.length` after it).
  - `mclaude.queue.delivered`: it was written to Claude's stdin, with `mclaude.queue.reason` (`step boundary`, `turn ended`, `send now`, `restarted`), `mclaude.queue.batch_size`, and `mclaude.queue.waited_ms` since it was queued.
  - `mclaude.queue.read`: Claude's copy arrived as a user message, with `mclaude.queue.delivered_ms` since delivery.
  - `mclaude.queue.cleared` (WARN): it left the delivered list without a match, with `mclaude.queue.reason` (`turn_end`, `process_exit`, `restart`, `cap`) and `mclaude.queue.delivered_ms`.
- **`seq` on every WebSocket `sessions` frame:** a number that goes up by one per frame, numbered when the snapshot is taken, so a frame that arrives after a newer one shows up as a lower `seq`. It starts again at 1 when the server restarts. Older apps ignore it.
  - The server sends each frame from its own task, so frames can arrive out of order. The first test run caught it: the frame that added a queued message (`seq` 62) arrived just before an older one without it (`seq` 61), and the queue group vanished until the next frame.
  - **The app drops a stale frame:** one whose `seq` is lower than the highest it has applied on the current connection. That highest `seq` resets on every new connection, since a restarted server counts from 1 again. Frames without `seq` (older servers) are always applied.
- **Phone:** for the open session, a `mclaude.queue.frame` record each time the frame's queue or delivered ids change (switching to another session counts as a change). It carries the session ID, `seq`, `queue_ids` and `delivered_ids` (comma-separated), and `previous_seq`, the highest `seq` applied before it. A dropped stale frame also records, with `stale` = true, when its ids differ. Frames that change nothing record nothing.

## Voice input

Richard, 2026-11-12: a long spoken prompt arrived as only its last phrase ("with that irrelevant context.", the first message of s84). The live text had shown all of it. Nothing recorded whether it came from the phone's hold-to-talk or the watch, or which step cut it. These records follow every spoken or watch-typed message from where it's transcribed to the server, each tagged with where it came from, so the next one shows the step that lost the words. They only observe; nothing about sending changes.

- **Phone hold-to-talk: each press is a trace.** Its root span, `voice.press`, runs from the press that starts recording to the send or cancel. Presses that never start recording record nothing.
  - Every recognizer result is a timeline entry: ms since the press, `final`, the text, its word count, whether the recognizer marked it the end of an utterance, its segment count, and its first segment's timestamp (a restart after a pause shows as the text starting over).
  - A recognizer error is an entry with its domain and code.
  - **Release:** an entry with ms since the press and how waiting for the closing result ended: `final` (it arrived), `error`, `timeout` (1.5 s; the latest text is used) or `done` (the recognizer had already finished).
  - **At the end**, one `mclaude.voice.press` record in the trace, with `mclaude.origin` = `phone`. Body (JSON): the timeline, the text sent, the transcript it came from (the sent text can start with a staged skill command), and the longest result seen. Attributes: `mclaude.voice.outcome` (`sent`, `truncated`, `cancelled` or `empty`), `mclaude.voice.sent_words`, `mclaude.voice.longest_words`, `mclaude.voice.results` (result count) and `mclaude.voice.finalize`. Every press is exported, not sampled: presses are rare, and each is the evidence.
  - **Rule `voice_truncated`:** the transcript sent has fewer than 80% of the words of the longest result seen during the press, and that result had at least 5 words. The outcome is then `truncated`, and one `mclaude.rule.broken` record (WARN) with the same body goes in the same trace, at most one per minute.
  - Since build 181 (Ops F-69), when the closing result drops words the latest partial had (every word of the final appears in order in that partial, which has more words, or the final is empty), the partial is sent. F-69 (build 180): the partials said "What is the human body so weird?", and the final came back "The human body so weird"; the final was sent. It was the first `truncated` press in about 70.
  - Counter `mclaude.voice.presses`, split by `outcome`, written like `mclaude.composer.sends`.
- **Watch messages:** the watch can't reach the collector, so its evidence rides along with each `reply` it sends (docs/plan-watch-app.md → Relay): the pieces watchOS's text input returned, each with its type and text, how long the input was open, the watch app's build and the watchOS version.
  - The iPhone app logs one `mclaude.watch.reply` record per `reply`, with `mclaude.origin` = `watch` and the session ID. Body (JSON): the pieces, the text it received, the text it sent to the server (trimmed), the open time, the watch build and watchOS version, and the error if the send failed. Attributes: `mclaude.watch.pieces` (count; -1 when the watch sent no `input`, i.e. an older watch app), `mclaude.watch.received_words`, `mclaude.watch.sent_words` and `mclaude.watch.outcome` (`ok`, `failed` or `empty`).
  - Counter `mclaude.watch.replies`, split by `outcome`.
  - Found 2026-11-12: watchOS dictation keeps only what followed your last pause (63 s → 12 words; a 74 s read with no pauses arrived whole). Hence watch Talk (docs/plan-watch-app.md → Talk).
- **Watch Talk: each talk is a trace**, so Richard's first test with the iPhone locked in his pocket shows whether it held up, and where it didn't.
  - **On the watch**, a timeline per talk: ms since the talk started for the start, every chunk sent (seq, try, bytes), every chunk reply (seq, round-trip ms, `through`, transcript words, `phone_ms`: the iPhone's handling time from its reply, and `hop_ms`: the round trip minus `phone_ms`, which is the WatchConnectivity hop both ways with no clock comparison) or error, each change of the watch app's state (active, inactive, background), a microphone interruption, Send tapped, every `talkSend` reply, and the end. At most the last 400 entries. It goes to the iPhone with `talkSend` and `talkCancel` as `info`, with the watch build and watchOS version.
  - **On the iPhone**, per talk: for each chunk relayed, the iPhone app's state (`foreground` or `background`), the server's round-trip ms (`ms`, upload start to reply) and HTTP status, or the error. Also, per chunk, to tell the hops apart:
    - `wait_ms`: from the iPhone receiving the watch's message to this chunk's upload starting (it waits behind the message's earlier chunks).
    - `wcs_ms`: the watch's send time (`sentAt`) to the iPhone's receive time, by the two devices' clocks, so it's off by their skew; absent when the message has no `sentAt`.
    - `server_ms` and `body_ms`: the server's handling time and the time it took reading the body, from the reply's `Server-Timing` header. `ms` − `server_ms` is the network.
    - From the request's URLSession metrics: `reused` (the connection was reused), `proto` (`h2`, `http/1.1`), `dns_ms`, `connect_ms` (TCP and TLS), `tls_ms` and `ttfb_ms` (request start to the first response byte); each absent when the metrics don't have it.
  - **Network context**, per talk, taken at its first chunk (public APIs only): body `net` = `{"interface": "wifi" | "cellular" | "wired" | "other" | "none", "vpn": <bool>, "ifaces": [<the path's interface names>], "expensive", "constrained"}`. `vpn` is true when the path uses an `other`-type interface or the system proxy settings list a tunnel interface (`utun`, `ipsec`, `ppp`, `tun`, `tap`).
  - **At the end** (send or cancel, or 90 s after its last chunk with neither: `abandoned`), the iPhone app logs one `mclaude.voice.talk` record in a `voice.talk` trace, with `mclaude.origin` = `watch`, the session ID and `mclaude.voice.talk_id`. Body (JSON): the watch's timeline, the relay entries, the final text and the server's reply. Attributes: `mclaude.voice.outcome` (`sent`, `queued`, `empty`, `cancelled`, `failed` or `abandoned`), `mclaude.voice.chunks` (recorded by the watch), `mclaude.voice.relayed`, `mclaude.voice.relay_failed`, `mclaude.voice.background_chunks` (relayed while the iPhone app was in the background), `mclaude.voice.retries`, `mclaude.voice.audio_ms`, `mclaude.voice.final_words`, `mclaude.voice.longest_words` (the longest live transcript), `mclaude.voice.rtt_p50_ms` and `mclaude.voice.rtt_max_ms` (chunk round trips seen by the watch), `mclaude.net.interface` and `mclaude.net.vpn` (from `net`), `mclaude.net.rtt_ms` (round-trip estimate to the server: the smallest `ttfb_ms` − `server_ms` over the talk's chunks; -1 when there's none) and `mclaude.voice.send_ms` (from Send: the watch's time confirming the last chunks, plus the iPhone's round trip for the send that finished it; -1 when none did). Every talk is exported.
  - **On the server**, one `mclaude.voice.talk.server` record per talk when it's sent, cancelled or discarded, and one for each send that failed (a retried send can follow), with `mclaude.session_id` and `mclaude.voice.talk_id`. Attributes: `mclaude.voice.outcome` (`sent`, `queued`, `empty`, `cancelled`, `expired` or `failed`), `mclaude.voice.chunks_received`, `mclaude.voice.duplicates`, `mclaude.voice.missing_at_send` (when the send arrived, before waiting), `mclaude.voice.through`, `mclaude.voice.audio_ms`, `mclaude.voice.finalize_ms` (finishing the transcription), `mclaude.voice.final_words`, `mclaude.voice.duration_ms` (first chunk to the end) and `mclaude.voice.error`. Body (JSON): the text, the reply and the error. A failed one is ERROR. Each audio chunk's request span (`POST /sessions/{id}/talk/{talkId}/audio`; its start is when the request arrived) also carries `mclaude.voice.talk_id`, `mclaude.voice.seq`, `mclaude.voice.bytes`, `mclaude.voice.received_ms` (Unix ms when the handler started), `mclaude.voice.body_ms` (reading the body: still the network) and `mclaude.voice.handle_ms` (handling the chunk), and the reply's `Server-Timing` header carries the same two times to the iPhone.
  - **Rule `voice_talk_lost`:** a talk that ended `failed` or `abandoned`, or whose final transcript has fewer than 80% of the words of its longest live transcript (that one at least 5 words). One `mclaude.rule.broken` record (WARN) with the same body, in the same trace, at most one per minute.
  - Counter `mclaude.voice.talks`, split by `outcome`.
- **Which step cut it:**
  - Phone: the longest result is complete but the sent text isn't → the app's handling of the recognizer. The longest result is already short → the recognizer.
  - Watch: the pieces are already short → watchOS's text input. The pieces are complete but the received or sent text is short → the watch app or the iPhone relay.
  - The sent text is complete but Claude's transcript shows less → the server.
  - Watch Talk slow: compare the hops per chunk. Watch↔iPhone is `hop_ms` (and `wcs_ms` one way); waiting on the iPhone is `wait_ms`; iPhone↔server network is `ms` − `server_ms`, with `connect_ms`/`tls_ms` and `reused` = false showing a new connection's handshakes; the Mac is `server_ms`. `mclaude-obs/README.md` has the per-day p50/p90 query.
  - Watch Talk: chunks missing or relay failures → the WatchConnectivity link or the iPhone app being suspended (`background_chunks` shows which state it was in); chunks all there but the transcript short → the Mac's transcription.

## System map (phase 2)

Richard, 2026-11-08: "implement the system map/visual obs layer", covering phone, Mac, server and Claude. It's the human's live view of the whole system. Claude keeps reading the data with SQL.

### What feeds it

- **Phone** (already sending), plus:
  - **Vitals:** every 10 s while in the foreground, gauges `mclaude.app.cpu` (percent of one core), `mclaude.app.memory` (footprint, bytes), and `mclaude.app.connected` (1 or 0, the WebSocket).
  - **Main-thread stalls:** a watchdog thread pings the main thread every 50 ms. A stall of 250 ms or more becomes a `mclaude.app.stall` log record (duration, screen, session), sampled at 100%. Its body carries when the stall started and the transcript probe's ring buffers, read on the main thread right after it (so they show the work that ran before and during it, such as history pages, loads and scrolls; Ops F-10). While the main thread hasn't answered for 250 ms, the watchdog also samples its call stack every 100 ms, up to 12 samples, until it answers. Each sample suspends the main thread for a few microseconds and reads pc, lr and the frame-pointer chain (up to 48 frames) into preallocated buffers; nothing allocates or locks while it's suspended. The record gets `main_stack_samples` (each frame `Image+0xoffset`) and `main_stack_images` (image → UUID). To symbolicate MClaude frames: `atos -o <archive>/dSYMs/MClaude.app.dSYM/Contents/Resources/DWARF/MClaude -arch arm64 -l 0x100000000 <0x100000000 + offset>`. Ops F-51 (build 171): a 1.2 s stall right before the keyboard appeared, with nothing in the rings to say whose work it was. 18 of 280 stalls in two weeks ended as the keyboard came up.
  - **Server probe:** in the foreground, every 30 s and once each time the app becomes active, the phone sends `GET /health` to the configured server. It has its own small connection, so it adds no HTTP client span and doesn't touch the WebSocket. Each probe has an 8 s timeout, and there is only one at a time (a tick is skipped while one is still out). Each probe writes one `mclaude.net.probe` log record:
    - `outcome`: `ok` (200), `http_error` (any other status), `timeout`, `dns`, `connect` (couldn't connect, or the connection was lost), `tls`, `offline` (the phone has no network), or `other`
    - `duration_ms`; `http.response.status_code` (-1 if there's no response); for errors, `error.domain` and `error.code`
    - `reused` (whether it ran on an existing connection), plus `connect_ms` and `tls_ms` when it opened a new one (-1 otherwise)
    - `mclaude.net.interface` (`wifi`, `cellular`, `wired`, `other` or `none`) and `mclaude.net.vpn`, as in the voice talk record
    - severity INFO for `ok`, WARN otherwise

    The records go through the outbox like everything else, so probes that fail while the phone can't reach the Mac are kept and sent once it can. That shows, from the phone's side, when the path to the server broke and how (Richard, 2026-11-22: in China, MClaude traffic rides a WireGuard tunnel inside a Hong Kong proxy, and a silent 10-minute freeze could only be pieced together from the Mac). The map's phone edge uses it (see State rules).
  - **HTTP client spans** for every request to mclaude-server: `HTTP <method>`, with method, path template, status and duration. Each request carries a W3C `traceparent` header, so the server's span joins the same trace.
- **mclaude-server** (`service.name` = `mclaude-server`), with the same kind of built-in OTLP/JSON exporter as the app, sending to the local collector:
  - **Request spans** (server kind) for every HTTP request: method, route, status, duration, session ID. They continue the phone's trace from `traceparent`.
  - **Turn spans** `claude.turn`: from the stdin write that starts a turn to Claude's `result` line, with session ID and outcome. A turn started by a phone request is a child of that request's span. Each turn span records Claude's own session ID (`claude.session_id`).
  - **Joining Claude Code's spans:** Claude Code 2.1.317 does **not** take a parent trace from stream-json input outside its cloud remote-session mode (verified 2026-11-08: its interaction span reports `parent.source="none"`). So its spans sit in their own traces, joined to the turn by Claude's `session.id` and the turn's time window. The user message still carries `parent.traceparent`, which costs nothing and would start working if a later version reads it.
  - **Decision and lifecycle records** (log records):
    - `mclaude.decision.input_routed` (`message`, `answer`, `queued`, `feedback`)
    - `mclaude.process.started` (session, pid)
    - `mclaude.process.exited` (session, pid, expected or not)
    - `mclaude.process.restart_scheduled` (session, backoff)
  - **Heartbeat gauges** every 15 s:
    - `mclaude.server.up` (1)
    - `mclaude.server.ws_clients`
    - `mclaude.server.sessions`, by `process` state: starting, running, restarting, stopped
    - `mclaude.server.turns_running`
- **Claude Code** (`service.name` as Claude Code sets it): its built-in OpenTelemetry is turned on for every Claude process the server starts, exporting all three signals to the local collector:
  - traces (enhanced telemetry, beta)
  - log events and metrics
  - full content: prompts, responses and tool content
  - resource attribute `mclaude.session_id`
  - trace propagation into tool subprocesses
- **Mac** (`service.name` = `mac-host`): a native OpenTelemetry Collector (contrib, the official release binary, checksum-verified), run as launchd service `com.mclaude.otel-host`. Every 10 s it reports host CPU utilization, memory usage and utilization, load, free space on the data volume (`/System/Volumes/Data`), plus per-process CPU and memory for mclaude-server and the Claude processes, to the Docker collector on localhost. A second launchd job, `com.mclaude.swap-gauge`, reads `sysctl vm.swapusage` every 30 s and sends `mclaude.host.swap.used` and `mclaude.host.swap.total` (bytes) as `mac-host` gauges: macOS keeps swap files on the same APFS space, so swap growth is what took free space down to 3 GB (Ops F-24), and the collector's paging scraper reports zeros on macOS.
- **Tunnel** (`service.name` = `wg-home-catcher`): the Mac-side checker for the China-trip tunnel (MClaude traffic: phone → WireGuard inside the Hong Kong proxy → the `hk-proxy` VM → Tailscale → Mac), launchd job `com.mclaude.wg-catcher`. Its code lives with the proxy setup, outside this repo (`~/work/me/automation/hk-proxy`). On the VM, sing-box's built-in status API (the Clash API) listens on 127.0.0.1:9090 only, with a secret that never leaves the VM. The checker reads it over SSH, and nothing on the VM logs the phone's traffic for it. Every 15 s it sends gauges:
  - `mclaude.tunnel.active`: 1 if hk-proxy's Tailscale receive counter on the Mac moved in the last 10 minutes (the phone's tunnel is in use), else 0
  - `mclaude.tunnel.quiet_s`: seconds since that counter last moved (the phone's WireGuard keepalive moves it every 25 s while the tunnel is alive)
  - `mclaude.tunnel.vm_reachable`: 1 if `tailscale ping` to hk-proxy answered, else 0
  - `mclaude.tunnel.vm_direct`: 1 if that ping went direct, 0 if it was relayed (DERP)
  - `mclaude.tunnel.vm_rtt_ms`: the ping's round trip (not sent when it didn't answer)
  - `mclaude.tunnel.vm_proxy_up`: 1 if the proxy on the VM is up (sing-box active and listening on 443 TCP and UDP and 52814), else 0. It's checked over SSH (read-only) every 60 s, and the last result is sent with every batch.
  - `mclaude.tunnel.carrier`: which proxy protocol carries the tunnel: 1 Hysteria2, 2 Reality, 3 AnyTLS, 0 unknown. It's the inbound type of the VM's connection to the Mac's WireGuard port (100.90.85.91:51820) in the status API, read with the proxy-up check.

  It also sends `mclaude.tunnel.quiet` and `mclaude.tunnel.recovered` log records when the counter stops for 75 s and starts again (Richard, 2026-11-22: "update the system map to the current architecture").

  A freeze can't be seen from the Mac while it lasts: the phone's probes and vitals ride the tunnel too. So after every quiet spell of 60 s or more, the checker waits 90 s for the phone's outbox to upload, then looks for the phone's failed probes in the spell. Probes over 10 s are ignored: they were suspended mid-request by a lock, not failed. If any failed, it sends a `mclaude.tunnel.freeze` log record with `failed_probes`, `stuck_s` (from the first failure to the next `ok`), `first_failure_t` (unix seconds), `quiet_s` and the snapshot file it wrote.

### Obs API

A small read-only service in the `mclaude-obs` stack (port 4320, all interfaces, reached as `http://<server host>:4320`). It runs fixed queries against ClickHouse and returns JSON. The phone never sends SQL.

- `GET /api/map?at=<unix seconds>&window=<seconds, default 60>&tz_offset=<minutes>` returns the state at that moment, looking back `window` seconds. The app sends its UTC offset as `tz_offset` so that times written into `details` (such as the last freeze) are in the phone's local time. Without it they're in UTC, marked "UTC".
  ```json
  {"at": 1794150000, "live": true,
   "nodes": [{"id": "phone", "label": "Phone", "state": "ok", "value": "mem 182 MB",
              "reason": null, "details": {"cpu_pct": 4.1, "memory_mb": 182, "stalls": 0}}],
   "edges": [{"from": "phone", "to": "server", "state": "ok", "label": "ws · 38 ms"}],
   "events": [{"t": 1794149990, "kind": "rule", "rule": "composer_desync", "trace_id": "…", "node": "phone"}]}
  ```
  - Nodes: `phone`, `server`, `claude`, `bedrock`, `mac`, `obs`, plus `proxy` (label "HK proxy") while the tunnel is in use: the latest `mclaude.tunnel.active` in the window is 1.
  - Edges: `phone`–`server`, `server`–`claude`, `claude`–`bedrock`. While the tunnel is in use, `phone`–`proxy` and `proxy`–`server` take the place of `phone`–`server`. The response still carries a `phone`–`server` edge then, with the same state and label as `phone`–`proxy`, for app builds that don't know the proxy box; the app doesn't draw it while there's a `proxy` node.
  - `state` is `ok`, `degraded`, `failing` or `nodata`. `reason` says why when it's not `ok`.
  - Edges, like nodes, carry `details` (label–value data for the line's sheet). The phone's edge has, for example, `{"websocket": "up", "protocol": "hy2", "probe_median_ms": 280, "probes": 2, "phone_hk_ms": 80, "slow_routes": [{"route": "/sessions", "count": 3, "median_ms": 3200, "usual_ms": 900}]}`.
  - `events` include `freeze` events (node `proxy`, label like "tunnel froze 2 min"), placed at the freeze's first failed probe.
- `GET /api/timeline?from=<unix>&to=<unix>&bins=<n, default 96>` returns, for each bin, the worst state of any node, plus pins (rule breaks, and `freeze` pins for confirmed tunnel freezes, with a label):
  ```json
  {"bins": [{"t": 1794146400, "state": "ok"}],
   "pins": [{"t": 1794149990, "kind": "rule", "rule": "transcript_misaligned", "trace_id": "…"}]}
  ```
- `GET /api/finding?trace_id=<id>` returns a rule break: rule, time, node, the record's JSON body, and the screenshot path (loaded through mclaude-server's existing screenshot endpoint).
- `GET /api/health` returns `{"ok": true, "ingest_lag_s": 2.1}`.

### State rules

Box colors come **only from reliability signals**: errors, latency, stalls, down or no data. **Usage numbers** (tokens, cost, sends, turns) are shown as values and never color a box. The exception is usage that indicates breakage, such as token use over 5× the session's usual rate, which counts as a reliability signal and names itself in `reason` (Richard, 2026-11-08: "reliability metrics and usage metrics begin to blur the lines").

| Node | No data | Failing | Degraded | Value shown |
|---|---|---|---|---|
| phone | no vitals in the window (backgrounded or offline) | a stall ≥1 s, or a rule break | a stall ≥250 ms | network (from the latest probe: "Wi-Fi", "Cellular", …) and build; memory and CPU are in its details |
| phone–server, or phone–proxy while the tunnel is in use | phone has no data | phone's WebSocket disconnected; a server probe that didn't return `ok`; or the tunnel quiet for ≥75 s while the phone has vitals (the app is open, so its keepalives should be flowing) | a request slow **for its route**: ≥3× the route's usual time (its median over the 24 h before the window) and ≥2 s; an HTTP error; or a probe ≥2 s | the tunnel's protocol while it's in use ("hy2", "reality") or "ws", and the median probe time (median request time when there are no probes). Details: WebSocket state, probes, protocol, the estimated phone↔HK round trip (median probe on a reused connection minus the Mac↔VM round trip), and the slow routes with their median and usual times. |
| proxy | no tunnel gauges in the window | the proxy is down on the VM, or the VM didn't answer over Tailscale | Mac↔VM relayed through DERP | path and round trip, e.g. "direct · 204 ms". Details: protocol, phone↔HK estimate, Tailscale path and round trip, proxy up, seconds quiet, freezes in the last 24 h, the last freeze (when, how long stuck) and its snapshot file. |
| proxy–server | no tunnel gauges in the window | the VM didn't answer over Tailscale | relayed through DERP | "tailscale · " and the round trip. Details: path and round trip. |
| server | no `up` heartbeat in the window | a 5xx response | a request ≥5 s, not counting input requests | sessions and WebSocket clients |
| claude | server has no data | a process restarting | an API error event | processes running, and turns running |
| bedrock | no model request in the window (shown as "idle", not grey) | model request errors | median model request ≥2 min (long generations are normal; only a median that suggests stuck requests counts) | median model request time, tokens per minute |
| mac | no host metrics in the window | data-volume free space < 5 GB | free space < 15 GB, CPU ≥85% or memory ≥90% | CPU % and GB free |
| obs | — (the API answered) | ingest lag ≥120 s | ingest lag ≥30 s | ingest lag |

Missing data is never drawn as healthy: `nodata` is grey with the words "no data". A timeline bin is also `failing` when one of the phone's probes failed in it (probes over 10 s, suspended by a lock, don't count) or a confirmed tunnel freeze started in it.

### Map screen (iOS)

- **Entry:** a **System** row (`point.3.connected.trianglepath.dotted`) in the drawer, directly above Usage. Tapping it closes the drawer and opens the map full screen, with a Done button. The row has a small red dot when any node is `failing` in the latest Live poll.
- **Layout: a vertical journey** (Richard, 2026-11-23: "why are the boxes organized that way? Also more pictures"). Top to bottom in the order a message travels, drawn like a subway line: a vertical track down the left with a stop (●) for each hop, each piece's card to the right of its stop, and each connection's label on the track between two stops. Server, Claude and Obs run on the Mac, so they sit inside a **Mac · Toronto** panel, whose header is the Mac's own box (CPU, free space). Obs has a card in the panel but no stop, because messages don't pass through it.
  ```
  ┌──────────────────────────────────────┐
  │ Done          System          ● Live │
  │ ● ┌ 📱 Phone ──────────────── ● ok ┐ │
  │ │ └ Cellular · build 177 ─────────┘ │
  │ │   hy2 · 280 ms                    │
  │ ● ┌ 🌐 HK proxy ───────────── ● ok ┐ │
  │ │ └ Hong Kong · direct · 201 ms ──┘ │
  │ │   tailscale · 201 ms              │
  │ ┌ 🖥 Mac · Toronto  ● ok · cpu 50% · 21 GB ┐
  │ │ ● ┌ ▣ Server ─────────── ● ok ┐ │ │
  │ │ │ └ 23 sessions · 91 ws ──────┘ │ │
  │ │ │   idle                        │ │
  │ │ ● ┌ ✳ Claude ─────────── ● ok ┐ │ │
  │ │ │ └ 23 up · 2 turns ──────────┘ │ │
  │ │ │   ┌ ▥ Obs ──── ● ok · lag 2 s┐│ │
  │ └─┼───────────────────────────────┘ │
  │   │ 9.4 s                           │
  │   ● ┌ ☁ Bedrock · AWS ──── ● ok ┐   │
  │     └ 9.4 s ─────────────────────┘   │
  │ ── At 14:02 ──────────────────────── │
  │ ▲ transcript_misaligned · Phone      │
  │ ▁▂▁▁▅█▂▁▁▁▲▁▁▁▁▂▁▁▁▁▁▁▁▁▁▁▁│         │
  │ 12:00          13:00         14:00   │
  └──────────────────────────────────────┘
  ```
  - **Without the tunnel** (no `proxy` node), the HK proxy stop is left out and the track goes straight from Phone to the Mac panel, labelled by `phone`–`server`. With it, `phone`–`server` (kept for older builds) isn't drawn.
  - **Icons** are SF Symbols, tinted with the state color: Phone `iphone`, HK proxy `globe.asia.australia`, Mac `desktopcomputer`, Server `server.rack`, Claude `sparkle`, Obs `chart.xyaxis.line`, Bedrock `cloud`.
  - **Places** are fixed text in the app: "Hong Kong" after HK proxy's value, "Toronto" in the Mac panel title, "AWS" after Bedrock. The phone's network comes from its value.
  - The board and the events strip scroll together. The scrubber stays pinned at the bottom.
- **Cards** show the icon, the label, a state dot and word ("ok", "degraded", "failing", "no data"), and the value on a second line. Colors: green ok, amber degraded, red failing, grey no data. The word is always shown, so meaning never depends on color alone.
- **The track** between two stops is colored by that edge's state, dashed when it's `nodata`, and labelled with the edge label. When the edge isn't `ok`, its reason is shown under the label in small text (up to two lines). Each stop's dot has its node's color.
- **Tapping a card** opens the node's detail sheet. **Tapping a track segment** (its label area) opens the edge's sheet: from → to, state, label, reason, and its `details` as label–value rows (a list such as `slow_routes` shows one row per item).
- **Events strip:** the `events` of the selected moment, newest first. Tapping a rule event opens its finding sheet.
- **Scrubber:** the timeline bins for the last 24 hours, each colored by its worst state, with ▲ pins for rule breaks.
  - Dragging selects a moment, and the map and events update to it. **● Live** returns to now.
  - The map follows the finger while it drags. You don't have to lift to see a moment, so sliding over a ▲ pin shows that rule break's event and node states right away. One request runs at a time, and each answer is shown as soon as it arrives. The "At hh:mm" header names the moment on screen, which can trail the finger for a moment. The moment under the finger when it stops is always the last one fetched.
  - Answers for scrubbed moments are cached until Live is turned back on, so dragging back over a moment shows it instantly.
  - While Live, the map polls every 3 s, and the timeline every 60 s.
- **Finding sheet:** rule, time and node, the screenshot (if any), and the record's JSON summarized as label–value rows, with the raw JSON in a collapsed section.
  - **Show in Ops** (Richard, 2026-11-10: "I still want the card for details of finding … just create a button to take me to the ops session"): a button under the header, shown once the record's trace ID is found in the trace IDs of a delivered finding (`GET /api/findings`, fetched when the map opens and with each timeline poll, and fetched again when the sheet opens if the trace isn't in it yet) and there's an Ops session in the session list. Held findings, rule breaks with no finding, and no Ops session show no button.
  - Tapping it closes the sheet and the map and opens the Ops session: the one named "Ops", preferring one working in `~/work/mclaude-v1`, then the oldest, the same pick the dispatcher makes. The conversation scrolls so the card that delivered the finding is at the top, rings it in clay for about a second, and stops following the bottom. If the card isn't loaded yet, older history loads page by page until it's found or the start is reached. If it's not in the transcript at all (still waiting in the queue, or from before the transcript was cleared), the conversation stays at the bottom, where the queue group is.
  - The sheet opened from a Finding card's **Open** (already in Ops) has no Show in Ops button.
- **States:**
  - a spinner on first load
  - "Can't reach observability (\<host\>:4320)" with Retry when the API fails
  - a failed Live poll keeps the last map and shows "Last updated hh:mm:ss"

## Ops session (phase 3)

Richard, 2026-11-08: "continue with the ops agent". Agreed design: one dedicated Ops session investigates findings from the evidence, proves the root cause (code pointer, reasoning and a reproduction), proposes a validated fix, tells Richard by push, and never ships on its own.

### The session

- **One managed MClaude session named "Ops"**, working in `~/work/mclaude-v1`. It's the same project as the other mclaude-v1 sessions, so it shares their memory and CLAUDE.md.
- The dispatcher looks it up by name in the live server's session list. If there's none (never created, or ended), it creates one in that folder and renames it "Ops" when the next finding arrives.
- **How Ops works** is a project skill, `ops`. Every Finding card ends by pointing at it.

### Triggers

Decided by Richard, 2026-11-08: all four. Only live data counts, using the same filter as the map (no simulator, only the live server).

| Kind | Records |
|---|---|
| `rule` | `mclaude.rule.broken` (composer_desync, transcript_misaligned, transcript_blank, transcript_jump, any future rule) |
| `stall` | `mclaude.app.stall` with `duration_ms` ≥ 1000, except iOS keyboard start-up (below) |
| `crash` | `mclaude.app.exception`, `mclaude.app.crash`, `mclaude.app.unclean_exit`; `mclaude.process.exited` with `mclaude.expected` = false; `mclaude.process.restart_scheduled`; server request spans with a 5xx status |
| `model` | Claude Code `api_error` events, and errored `claude_code.llm_request` spans, except an expired Bedrock key (below) |

A stall that is iOS starting the keyboard doesn't trigger (Ops F-57, F-70). To count as one, every main-thread stack sample must wait in a Foundation lock (`libsystem_kernel` → `libsystem_pthread` → `Foundation` at the top) under a UIKit gesture handler (a `Gestures` frame). The only MClaude frame on it must be `main()`, the one called by `dyld`. The record's `recent_keyboard` must also have a `will_show` at or after `stall_started_at`. Tapping the composer makes UIKit wait synchronously for the keyboard and its input session, sometimes for over a second. These samples show no app work to fix. A stall with any other MClaude frame on any sample, or with no samples (builds before 172), still triggers. The map still counts these stalls.

A model error whose `error` says `Bearer Token has expired` doesn't trigger (Ops F-72 to F-75). The Bedrock key ran out, as short-term keys do. The server already pushes "expires in 30 min" and "expired" and shows the Bedrock key card (docs/plan-bedrock-key.md), and one expiry opened four findings. Other auth errors, such as a rejected key or `401 Invalid bearer token`, still trigger.

Plus one metric-based trigger, kind `host`: the Mac's data volume has under 5 GB free (`system.filesystem.usage`, state `free`), at most one finding per hour. On 2026-11-08 the disk filled up and took OrbStack and the whole stack down with no warning.

The Ops session's own process restarts and model errors never trigger, so a problem in Ops can't loop into more Ops work.

### Dispatcher

Part of the obs-api service.

- **Scanning:** every 30 s it reads trigger records newer than its watermark. The watermark is persisted, so a restart neither repeats nor skips records.
- **Signature:** each record gets one, made of the kind, the rule or record name, and the session ID if there is one.
- **Dedupe:** a record whose signature matches a finding opened within the last hour, or a finding still waiting on Richard (`needs_you`), is added to that finding (count + 1, last seen, plus its trace ID) instead of opening a new one. Without the second case, a repeating trigger opened a new finding every hour while its question was unanswered (Ops F-88 to F-90).
- **New findings:** a new signature opens finding `F-<n>` with status `new`.
- **Rate limit:** at most 10 findings are delivered to Ops per hour. Past that, findings are recorded but not delivered, and one card per hour says "N more findings waiting".
- **Findings store:** a SQLite file in the obs-api volume. Each finding has an id, signature, kind, title, first and last seen, count, trace IDs, status (`new`, `investigating`, `root_cause`, `fix_proposed`, `needs_you`, `resolved` or `not_a_bug`), the proof fields, and updated at.

### Delivery: the Finding card

- The dispatcher posts to the live server's session input endpoint with `"automated": true`. The text is:
  ```
  <mclaude-finding id="F-12" kind="rule" rule="composer_desync" at="2026-11-08T15:02:11Z" trace="5b8e…" count="1">One-line summary.</mclaude-finding>
  Investigate this finding with the ops skill.
  ```
- **Server:** an automated input is always delivered as a message: queued while the session is busy, and never used as the answer to a pending question, plan or tool prompt. It raises no "needs you" push.
- **App:** a user event whose text holds a `<mclaude-finding>` block renders as a **Finding card**, never as a user bubble:
  - ▲ "Finding F-12 · composer_desync"
  - the time, the summary, and "×N" when count > 1
  - an **Open** button that opens the System map's finding sheet for that trace
  - the card is where the finding sheet's **Show in Ops** lands (see Map screen → Finding sheet)
  - the trailing instruction line is not shown

### Ops API

Endpoints on obs-api, for the Ops session.

- `GET /api/findings?status=<s>` lists findings, newest first.
- `GET /api/findings/<id>` returns one finding with its trace IDs and time range.
- `POST /api/findings/<id>` updates a finding. Body: `{"status", "summary", "root_cause", "code_pointer", "reasoning", "reproduction", "proposed_fix", "question"}`, any subset. It needs the header `X-Ops-Token`, holding the contents of `~/.mclaude/obs/ops-token` (random, mode 600, mounted into the container). Without the token it returns 403.
- **Push:** when a finding's status changes to `root_cause`, `fix_proposed` or `needs_you`, obs-api calls the live server's new owner-only `POST /push/notify` with `{"title", "body", "sessionId"}`. The server sends it with its existing APNs sender, and tapping it opens the Ops session; its buttons are in docs/spec-notifications.md. Title: "Ops · F-12 composer_desync". Body: the summary or the question.

### How Ops investigates

This lives in the `ops` skill.

1. Mark the finding `investigating`.
2. Pull the evidence with `mclaude-obs/query.sh`: the trace's records, the surrounding minutes across the phone, server, Claude and Mac, and the screenshot (a file under `/tmp/mclaude-screenshots/`, opened as an image).
3. Read the code involved. Form a hypothesis and check that every layer agrees with it.
   - **No proof from time alone.**
   - **Absence counts only when the pipeline was healthy.**
4. **Proof** = a code pointer, the reasoning, and a reproduction (a simulator run against a :8399 test server, or a test). If the evidence can't separate the hypotheses, set `needs_you` with the instrumentation that would, and propose that as the fix.
5. Record the proof fields and set `root_cause`.
6. Propose a fix, validated in the simulator, and set `fix_proposed`. **Where the fix is built and tested is still open** (it depends on the git decision); until that's decided, Ops stops at `root_cause` with a written fix plan.
7. Never ship, never restart the live server, never test against :8377, and never edit the shared tree without Richard's OK. Shipping after Richard says "ship it" follows the normal `/feature-change` lane, including coordinating with other sessions.

## Reading the data

Claude queries ClickHouse with SQL through `mclaude-obs/query.sh`, which is read-only. Examples:

- **Latest rule breaks:**
  ```sql
  SELECT Timestamp, LogAttributes['rule'], Body
  FROM otel_logs
  WHERE EventName = 'mclaude.rule.broken'
  ORDER BY Timestamp DESC LIMIT 20
  ```
- **Recent crashes and unclean exits:**
  ```sql
  SELECT Timestamp, EventName, ResourceAttributes['mclaude.build'], LogAttributes
  FROM otel_logs
  WHERE EventName IN ('mclaude.app.exception', 'mclaude.app.unclean_exit', 'mclaude.app.crash')
  ORDER BY Timestamp DESC LIMIT 20
  ```
- **Symbolicating a MetricKit stack:** each frame has a binary UUID and an offset. The dSYM for build N is in `/tmp/MClaude-N.xcarchive/dSYMs/` (from `/deploy-ios`). Check its UUID with `dwarfdump --uuid`, then run `atos -arch arm64 -o <dSYM>/Contents/Resources/DWARF/MClaude -l 0x100000000 <0x100000000 + offset>`.
- **Phone→server probes per minute** (failures show when and how the path broke):
  ```sql
  SELECT toStartOfMinute(Timestamp) AS m, LogAttributes['outcome'] AS outcome, count(),
         round(avg(toInt32OrZero(LogAttributes['duration_ms']))) AS avg_ms
  FROM otel_logs
  WHERE EventName = 'mclaude.net.probe' AND Timestamp > now() - INTERVAL 1 DAY
  GROUP BY m, outcome ORDER BY m
  ```
- **Everything in one send's trace:**
  ```sql
  SELECT Timestamp, EventName, Body, LogAttributes
  FROM otel_logs
  WHERE TraceId = '<trace id>'
  ORDER BY Timestamp
  ```
- **Sends per outcome and build** (from the counter; each launch counts from zero, so take each launch's latest value):
  ```sql
  SELECT build, outcome, sum(v) FROM (
    SELECT ResourceAttributes['mclaude.build'] AS build, ResourceAttributes['mclaude.launch_id'] AS launch,
           Attributes['outcome'] AS outcome, argMax(Value, TimeUnix) AS v
    FROM otel_metrics_sum WHERE MetricName = 'mclaude.composer.sends'
    GROUP BY build, launch, outcome)
  GROUP BY build, outcome ORDER BY build, outcome
  ```

## Error handling

- **Mac unreachable** (off the tailnet, Mac asleep): the outbox holds the data and sends it later.
- **Collector down:** the outbox holds the data.
- **ClickHouse down:** the collector's persistent queue holds the data until ClickHouse returns. The backlog then drains in order, oldest first, so the map can show "no data" until it reaches the present.
- **Screenshot upload fails:** the screenshot record says `uploaded` false, with no path.
- **Telemetry errors never change app behavior.**

## Scope

**In:** everything above: the pipeline, the app exporter and outbox, crash records, the composer probe, the transcript alignment probe, the blank screen probe, the voice input records, the system map with its feeds (phone vitals and stalls, server and Claude Code instrumentation, Mac host metrics) and the Obs API, and the Ops session (dispatcher, Finding cards, Ops API, push).

**Out** (see `docs/plan-observability-later.md`):
- the obs service's story builder and cross-layer detectors
- reports via shake or the bug button
- agreement checks, the entity graph and CPU attribution
- sampling beyond the composer, heartbeats with a dead man's switch
- replay mode
