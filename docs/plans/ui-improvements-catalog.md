# Clutch UI Improvement Catalog

Date: Mon Nov 23 2026 (updated after pass 2 and the first slice of pass 3 landed)
Seat: OPENCODE
Status: Living document, companion to `docs/plans/ui-ux-overhaul.md` and `docs/plans/native-ui-capability-program.md`
Scope: every UI improvement brainstormed for the native apps, across all review and implementation sub-threads — the four-specialist review (iOS interaction and IA, macOS product design, design systems and accessibility, competitive benchmark), this seat's implementation PRs, and the parallel peer sub-threads (the AE OpenCode thread that landed the Attention Stack and Turn Cockpit in #296, and the MM thread whose program spec (#302), honest-ground pass (#303), readability pass (#304), composer pass (#305), and Mac-test follow-up (#306) are folded in below)

## How to read this

Each item carries an ID, the improvement, why it matters, the evidence, and a status.  Statuses: **Landed** (merged, with the PR), **Partial** (some of it landed, the rest queued), **Open** (agreed, not started), **Proposed** (needs a decision).  The programme now runs off `native-ui-capability-program.md` (Linear C-137) and its passes (C-138 is pass 1, honest ground); this catalogue is the complete brainstorm inventory behind both.

## A.  Structure and information architecture

- **A1 — Attention Stack home surface** (Landed on iOS, #296).  The tab bar is gone on iPhone: `SessionsView` is the one home surface with Agent Chat, Needs You, Running, Pinned, and one section per working folder, backed by a new `TurnActivity` model (`ios/App/Views/SessionsView.swift:292`, `ios/App/Models/TurnActivity.swift`).  Open: the same treatment as the Mac home surface, and deleting the residual tab logic on macOS.
- **A2 — Kill the Workspace/Chat split on iOS** (Landed, #296, for iPhone).  One list-to-thread flow.  Landed on the Mac in #309:  the rail is a resizable column and the panel on the right is the real macOS inspector, and the programme document records that deviation on purpose (D10).
- **A3 — Repo-first grouping option** (Proposed).  Folder as the organising axis across all sections; per-folder sections exist (#296), a full folder-first alternative does not.  Needs a decision against A1.
- **A4 — Host tab becomes a status screen** (Partial, #296 touched `DshHostView`).  Full version: health, last contact, sidecar version, engine inventory, restart guidance; the raw JSON-RPC console behind a Diagnostics disclosure (`DshHostView.swift:39-56`, `isBusy` always false `:121-126`).  Status: Open.
- **A5 — Fleet Recall becomes a verb** (Open).  `@recall` in the composer and a global search field; the tab disappears into settings or search.
- **A6 — iPad multi-scene** (Open).  Two threads side by side (one running, one to review); no scene manifest today (`project.yml:84-99`).
- **A7 — State restoration** (Open).  `@SceneStorage` for tab, thread, and draft; a relaunch loses all three (`RootView.swift:9`, `SessionsView.swift:90`, `SessionThreadView.swift:51`).

## B.  Trust surfaces: approvals and permissions

- **B1 — Approval wakes the owner** (Landed, #296 — `TurnNotifier.swift:18` now fires on a permission arrival; #316 gives the notification its actions and its deep link).  The notification is time-sensitive and carries one action, Deny, and no Allow:  the lock screen cannot show the command, the path or the diff an informed allow needs, so the owner unlocks, reads the evidence and allows there.  Its payload holds four identifiers and no request detail, so the lock screen shows the thread’s name only.  The tap opens the exact card through a `clutch://thread/<session id>?host=<host id>` link.  The host push relay landed in [#328](https://github.com/Simple-With-Us/Clutch/pull/328): the sidecar keeps the per-activity APNs tokens owner-only and pushes the Live Activity state on approval arrival, on resolution and on turn start or end.  It is inert-but-safe until the APNs credentials are set (`APNS_KEY_ID`, `APNS_TEAM_ID` and `APNS_KEY_P8_BASE64`), so registrations are accepted and nothing is pushed until those are in place.
- **B2 — Face ID before any allow from the phone** (Landed, #312 — the phone asks for the owner’s face or finger before an allow goes out, and a deny is never gated).  Deny always permitted from the phone; no "Always allow" from the phone, and the option the phone leaves to the Mac is named read-only with the reason rather than dropped without a word.  The gate is default-deny: every option but a known refusal waits for the owner, so a kind the build has never seen cannot go through unchecked, and the answer names the request it belongs to, so an allow for a request that turned over while the owner was confirming it is dropped rather than sent to whatever replaced it.  The programme doc names the tension honestly: one tap can Deny or deep-link, but an informed Allow needs the unlock and the evidence (B3) in front of the owner.
- **B3 — Approvals show evidence** (Landed for the evidence, #310 — the sidecar keeps the tool's own input in a known shape and the request carries the command, the path and a compact diff of the lines that change, and the phone and the Mac show them).  Open: "Always allow" behind a confirm naming its scope, and the default-weighted Deny.
- **B4 — Pending requests visible outside the thread** (Landed, #296 — Needs You section plus the queue count on the card).  Open remainder: tab-badge style surfacing on macOS.
- **B5 — Tiered approval modes** (Proposed).  Ask every time / Assisted / Approve all.  Needs sidecar support; needs a decision.

## C.  Supervision controls: stop, queue, steer

- **C1 — Stop and queue during a turn** (Landed twice, independently: #296 on the thread surface — the composer never closes and steers or queues — and #300 on the Chat tab composer: red stop cancels on the sidecar and drops the stream, typed text parks, parked text auto-sends on natural completion, a stopped turn keeps its park and takes its permission cards with it).
- **C2 — Steer** (Landed, #296 — the thread composer offers steer during a turn).  Open remainder: surface steer on the Chat tab composer the same way (#300 has stop and queue).
- **C3 — Silent no-ops become visible** (Landed, [#383](https://github.com/Simple-With-Us/Clutch/pull/383)).  Send on a failed thread, send with no chat identity, and answering a permission before the turn started used to swallow the tap (`SessionThreadView.swift:710-717`, `ChatView.swift:580`, `:559`).  Each of the three now says what happened instead of vanishing: a thread that failed to open and a thread that is still opening each get their own refusal, and a permission answer for a request that is no longer waiting, or for a turn that has not started, says so.  A thread that opens again clears the refusal that was about it.  #305 added turn-failure reporting; [#383](https://github.com/Simple-With-Us/Clutch/pull/383) made the three guards that hide it speak.
- **C4 — Gate degrades in place** (Open).  A 10-second health timeout must not replace the open thread and destroy its draft (`RootView.swift:136-151`, `HostGate.swift:56-77`).

## D.  Transcript and reading

- **D1 — Verbosity modes** (Landed, #309).  Summary / Normal / Verbose; Normal collapses a run of tool calls into one row that carries the calls it stands for and opens in place to show them.  The transcript model decides it, and the tests say what the reader is told.
- **D2 — Markdown and code blocks** (Landed, #309).  The inline syntax is read, and a fenced block is drawn as code in a monospaced block with a copy button.  The prose of a thread no longer arrives as raw text.
- **D3 — Typed tool cards** (Landed, #309).  File read, edit-with-diff, shell with exit code, test with pass/fail; the raw call and the raw answer behind Show raw.  Nothing is invented:  a call whose answer names no exit code has no exit code on its card.
- **D4 — Conditional auto-scroll** (Landed, #296 — follows only near the bottom, with a Latest pill).
- **D5 — Load earlier messages** (Open).  `hasMore` from the sidecar plus a Load-200-more row; today the transcript starts mid-conversation silently (`SessionsClient.swift:345-352`).
- **D6 — Find that navigates** (Open).  Match index, jump, per-character highlight, Esc, `⌘G`; search tool input and plan text (`SessionThreadView.swift:538-573`, `ChatViewMac.swift:837-850`).
- **D7 — Stop fabricating timestamps** (Landed, #309).  A replayed row carries the time the engine recorded, and a row with no recorded time carries none, because a three week old thread must not claim to have happened today.  #304 had made the visible timestamps readable.
- **D8 — Stable row identity** (Landed, #309).  A turn's identity comes from its first row and not from its number, so a turn keeps its identity when earlier history loads and the numbering moves under it.
- **D9 — Turn Cockpit** (Landed on iOS, #296 — plan panel on top of the thread, approval card in the flow, supervision in the composer; `SessionThreadView.swift:221`, `:296`).  Open: the Mac equivalent.
- **D10 — Session Deck on macOS** (Landed in substance, #309, with one deviation on purpose).  The threads rail, the transcript and the inspector are on screen, with a real toolbar, real `.commands`, and a titlebar that names the thread.  The rail is a resizable column with a drag handle and a saved width rather than a `NavigationSplitView`, because the rail has its own acceptance criteria, and the programme document records that.
- **D11 — Delete the Mac activity pane** (Landed, #309).  The answer streams inside the transcript, in the turn being built, so the text never moves panes and the window stops jumping twice per turn.
- **D12 — Readable width on iPad** (Open).  Cap transcript lines (~720 pt) instead of full-bleed.
- **D13 — New From Summary** (Proposed).  Fresh thread carrying a summary of the current one (Zed's pattern).

## E.  Composer and input

- **E1 — One shared composer** (Partial, #305 consolidated the three attach buttons into one paperclip with an Attach sheet — Choose Photo, Choose File, Paste — reclaiming composer space in `ChatView`, `SessionThreadView`, and `NewThreadSheet`).  Open: one component for order, hit targets, and stop/queue behaviour across surfaces.
- **E2 — Return-to-send honesty** (Landed, [#385](https://github.com/Simple-With-Us/Clutch/pull/385)).  The only surface promising anything about Return was the Mac footer in `MacChatInputBar.swift:89-91,187`, which read `Shift+Return adds a line`; on macOS the newline key in a SwiftUI vertical field is Option+Return, so the footer named a key that did not do it.  The footer now reads `Return sends · Option+Return adds a line · ⌘Return also sends`, held in one constant that a test locks to.  The phone composers never promised Return-to-send: `SessionThreadView.swift` and `ChatView.swift` carry no `submitLabel` and no `.onSubmit`, so a Return inserts a newline and the arrow button sends.
- **E3 — Working folder on new threads** (Landed, #296 — `RecentFolders.swift` remembers folders per host and New Thread names one before the first turn, so phone threads stop landing in `$HOME`).
- **E4 — Optimistic New Thread** (Open).  Create on `.started`, dismiss the sheet, continue in the real thread view (`SessionsView.swift:766-786`).
- **E5 — Attachments with previews** (Open).  Thumbnails, Quick Look, size (`MacChatInputBar.swift:33-58`).
- **E6 — Dictation affordances** (Open).  Listening banner on the thread surface, visible denied state (`SessionThreadView.swift:656-666`).
- **E7 — 44 pt targets everywhere** (Partial, #305 reclaimed composer space and #296 rebuilt the surfaces).  Open: the rail header buttons and any remaining ~20 pt icons (`ThreadSidebar.swift:274-341`).
- **E8 — Message-level actions** (Partial, [#385](https://github.com/Simple-With-Us/Clutch/pull/385)).  Tap-to-copy and retry landed on the phone transcript: every message row carries a copy action with a short confirmation, and a failed turn carries a retry that goes back out through the same send path as any other turn, so it is reported the same way.  Edit-last is not implemented and cannot be: the host contract has no amend path.  `bridges/minimax/minimax-acp.py` and `bridges/dsh/dsh-acp.py` offer `initialize`, `authenticate`, `session/list`, `session/new`, `session/load`, `session/prompt`, `session/cancel` and `ping`, with no edit, amend or resend; `src/dsh/acp/driver.ts` adds only `session/resume` and `session/set_config_option`; the sidecar in `src/web/chat-bridge.ts` has no amend or resend route; and `ChatSessionClient.swift` offers `stream`, `cancel`, `steer` and permissions only.  So a message that has been sent cannot be edited, and this entry stays Partial.

## F.  Sessions and thread management

- **F1 — Thread management on the phone** (Landed, #391).  The row swipes Pin and Rename on the leading edge and keeps Archive on the trailing one, and the long-press menu mirrors the Mac's menu in wording and actions:  Preview Thread, Pin Thread, Copy Session ID, Copy Working Directory, Rename Thread…, Assign To Project and Archive.  Three of the Mac's items are left out on purpose:  Show Thread Details has no phone surface to show it in, and Open In New Window and Reveal Working Folder In Finder are macOS only.
- **F2 — Persisted engine choice** (Landed, #391).  The picked engine is remembered per host and per surface (`EngineChoicePreferences`), so every surface reopens on the engine the owner last used on that server.
- **F3 — List pagination** (Landed, #329).  The silent cap is now a stepped limit of 100, 300 and 1000 (`SessionListLimit` in `SessionsClient.swift:192`).
- **F4 — Recency and running indicators** (Landed, #391).  A thread the engine wrote to after the owner last had it open carries an unread dot on its row.
- **F5 — Rail refresh on activation** (Landed, [#389](https://github.com/Simple-With-Us/Clutch/pull/389)).  The Mac rail never updated itself (`ChatViewMac.swift:606`, `:2062`), so a thread started or finished in another window left the list stale until the owner pressed Refresh by hand.  It is now read again when the app becomes active and when a command window becomes key, and two reads inside a two-second window count as one, because the host has not had time to change in between.
- **F6 — One host store** (Open).  Two stores over one defaults key desync windows (`RootView.swift:5`, `MacThreadWindow.swift:7`).
- **F7 — Forget Host confirmation** (Landed, #296).  The destructive action asks first: a confirmation dialog names the host and offers Forget or Cancel (`HostsSheet.swift:73-91`).
- **F8 — Live host health** (Landed, [#389](https://github.com/Simple-With-Us/Clutch/pull/389)).  Health is four states — unknown, reachable, not serving and unreachable — and each one carries its own mark and its own word in the host picker and the header help (`ChatViewMac.swift:1408-1419`).  A host that answered is asked again every 30 seconds, and a host that did not answer, or that is not serving, is asked again every 5 seconds, because a sidecar that is restarting answers in seconds rather than minutes.  A surface with no token for a host never asked it anything, so it reads as unknown rather than as a host that has gone away.

## G.  Mac platform-native

- **G1 — Menu bar, Settings scene, `⌘,`** (Landed, #309).  The menu bar carries New Thread and Refresh Thread, the comma key opens Settings, and the commands follow the window in front when two thread windows are open.
- **G2 — Shortcuts out of view-bound buttons** (Landed, #309).  The shortcuts are commands on the window rather than buttons that come and go.
- **G3 — `MacTranscriptModel` extraction** (Landed, #309).  The model derives the rows in `ios/App/Models`, where the phone's unit test target can reach it, and twenty-four tests say what the reader is told.  The derivation is linear:  the parent map and the turn headers are each built once.
- **G4 — Unify the six error surfaces** (Open).
- **G5 — Quick Look, drag-out, Services** (Open).
- **G6 — Window defaults and restoration** (Open).  No default size; rail visibility and tab selection unpersisted.
- **G7 — Delete the dead dock-app AppKit** (Landed, #379).  The 1,252-line shell is gone, and the citations in `AGENTS.md`, `docs/engine-plugins.md` and the Mac updater doc name the native target instead.  [#382](https://github.com/Simple-With-Us/Clutch/pull/382) carried the last stale comment in the Mac updater onto `main`: it said the native target compiled its own `Mac/WebViewMac.swift`, and it links WebKit for the website-data store, not for a web view.
- **G8 — Liquid Glass pass, mostly deletion** (Open).  Custom backgrounds off the bars; glass only where it earns its place; current SDK mandatory for App Store by April 2027.

## H.  Ambient surfaces

- **H1 — Live Activity: Agent Radar** (Partial, [#328](https://github.com/Simple-With-Us/Clutch/pull/328) and [#388](https://github.com/Simple-With-Us/Clutch/pull/388)).  "2 waiting · 1 running", three sessions max, titles and status only, host-driven updates; the programme doc carries the honest tension (one tap can Deny or deep-link, never informed-Allow).  [#328](https://github.com/Simple-With-Us/Clutch/pull/328) landed the APNs relay that keeps the Live Activity current while the app is backgrounded, and it stays inert until the APNs credentials are set, so the widget App ID, App Group, Push capability and Infisical names are still open.  [#388](https://github.com/Simple-With-Us/Clutch/pull/388) added the foreground path: the host publishes what its engines are doing over the tailnet and a running phone reads it, so the phone is told the truth while it is in the foreground.
- **H2 — Widgets and Lock Screen accessories** (Open).  Needs-you count and top waiting thread.
- **H3 — Control Center action** (Open).  Approve-pending / start-session.
- **H4 — Handoff and send-to-phone** (Open).  `NSUserActivity` on the open thread; Mac menu push.
- **H5 — Share extension** (Open).  URL or file becomes a new turn.
- **H6 — StandBy attention board** (Open).  The home surface as a desk board.

## I.  Accessibility

- **I1 — Dynamic Type** (Partial).  Migrated files are semantic (#294); the ratchet from #303 stops new literals.  Open: the remaining allowlisted call sites.
- **I2 — Status contrast** (Landed, #294 and [#386](https://github.com/Simple-With-Us/Clutch/pull/386)).  The tuned tokens landed on the tool card, the plan panel and the permission card (#294), and [#386](https://github.com/Simple-With-Us/Clutch/pull/386) put them on the host picker and the hosts sheet as well.  The picker’s four-state mapping moved out of the view into one `HostStatus.statusColor` extension that both surfaces read, so a host that reads as a success in the picker reads as a success in the sheet; the hosts sheet’s bare `.green`, `.orange`, `.red` and `.secondary` are gone.  No host status is drawn in a raw colour on either surface.
- **I3 — Reduce Motion everywhere** (Partial).  Gated on migrated surfaces (#294); remaining sites Open.
- **I4 — VoiceOver fixes** (Partial).  Tool-card labels name tool and status (#298); #303 made accessibility honest per its title.  Open: bubble role labels, host-picker status speech.
- **I5 — Colour-only status removed** (Landed, #346).  The host picker draws a status symbol in a status colour and says the word through its accessibility value, and the Mac app draws the same component, so the cited `ChatViewMac.swift` lines hold no colour-only status.  A sweep of the live app found no other status, state or outcome carried by colour alone, and #380 holds every host and tool status to its own mark and its own word.
- **I6 — Haptics** (Open).  Send, stop, permission arrival, turn complete, thread select.
- **I7 — Focus rings for plain buttons** (Landed, [#387](https://github.com/Simple-With-Us/Clutch/pull/387)).  This entry counted 34 `.buttonStyle(.plain)` sites; the sweep found 44 across 16 files, and all 44 carry the ring.  The ring is a token and a modifier in the design layer, so its stroke width, corner radius and colour come from the same place as the rest of the interface; it is drawn in the accent colour at the control’s own radius, appears only while the control holds focus, and Reduce Motion takes the fade away rather than shortening it.  The test walks the iOS source tree and fails when a plain button is missing it, and no site was classified decorative, because every one of the 44 has a non-empty action and a visible label.

## J.  Design system

- **J1 — `ClutchTheme` token layer** (Landed, #294).
- **J2 — Migrate the remaining high-reuse files** (Partial).  Tool card, permission card, plan panel done (#294); #296's reworked surfaces carry tokens where they touched.  Open: sidebar row, session and transcript views, `ChatViewMac` last.
- **J3 — CI literal ratchet** (Landed, #303 — `tests/design-literal-guard.test.ts` fails on new `.system(size:)` / `cornerRadius:` literals outside `ClutchTheme.swift` and on stale allowlist entries).
- **J4 — Delete the dead components** (Open).  `ToolCallCard` and `ReasoningBlockView` compile into iOS, referenced nowhere.
- **J5 — One card, one chip, one radius** (Open).  `clutchCard()` replaces six hand-rolled variants.
- **J6 — CometChat theme override** (Open).  Stock CometChat palette on the Chat surface (`AgentMessagesVC.swift:62`).
- **J7 — Loading skeletons** (Open).  29 spinners, 0 skeletons.
- **J8 — One empty-state and header treatment** (Open).

## K.  Brand, launch, app icon

- **K1 — Icon from the wordmark** (Open).  Dark and tinted variants, full macOS size set.
- **K2 — Wire the accent colour** (Open).  The catalog colour is referenced by no build setting.
- **K3 — Real launch screen** (Open).  Blank white flash for dark-mode users today (`project.yml:83`).
- **K4 — Screenshot pipeline** (Open).  Specified folders empty; captures without assertions.

## L.  Verification guardrails

- **L1 — Mac UI test target** (Landed, #303 and #306).  The Mac UI test target runs on the hosted runner against the synthetic stub sidecar, and it is behavioural rather than a picture comparison.
- **L2 — Golden-image tests for the token layer** (Open).
- **L3 — `MacTranscriptModel`** — landed with G3 in #309.

## M.  Reliability surfaces the peer threads added

- **M1 — Turn failures reported in the surface** (Landed, #305 — the composer reports a failed turn instead of dropping it silently).
- **M2 — Rate limits named** (Landed, #305 — limit responses name themselves instead of reading as generic errors).
- **M3 — Turn activity as a model** (Landed, #296 — `TurnActivity.swift` drives Needs You and Running without per-view re-derivation).
- **M4 — Folder-scoped Files browsing from the home surface** (Landed, #296 — `FilesView` and `FilesClient` gained folder browse, with tests).

## Non-goals (decided)

A diff viewer, an integrated terminal, an in-app browser, custom illustration, gradients, and skeletons-before-tokens.  The engines already serve depth better; the phone routes to it.

## Where to go next

The live sequencing belongs to `native-ui-capability-program.md` (C-137) and its pass documents; this catalogue is the inventory behind it.  The biggest open clusters, by impact: the rest of the approval evidence (B3), the ambient surfaces (H1-H4), and the accessibility remainders (I1-I5).  Pass 2 of the programme landed on main as #309, and Pass 3, the phone as the attention surface, has started with the approval evidence reaching the client (#310), the phone’s Face ID gate in front of an allow (#312) and the approval notification with its deny action and its deep link (#316).  What is left of the ambient surface is the host push relay, and then the Live Activity, the Lock Screen accessory and the Control Center action.
