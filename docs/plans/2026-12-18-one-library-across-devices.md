# One Library Across Devices

December 18, 2026 · C-137 product proposal · Reviewed against `6621a99` and C-191 PR #456 at `3193b37`.

Start with the work someone recognizes, then show where it runs.  A developer should be able to find a login fix on the phone, see that Muse is waiting for a decision on the server, inspect the request, and return to the same thread and branch on the Mac.  When a different tool would help, create a linked draft that the user can review before sending.

## What to Reuse

| Surface | Current behavior | Next change |
| --- | --- | --- |
| Saved projects | `ThreadProjectStore` groups references from multiple hosts and tools on this device.  A missing pairing never falls through to the active host. | Keep private projects intact and offer an explicit upgrade to a shared project directory. |
| Host projects | `session-meta.ts` owns one host's metadata.  C-191 scopes assignments by engine and adds a mixed-tool workspace on that host. | Show host projects in the same navigation, label ownership and let a user link them without migrating engine histories. |
| Discovery | The ordinary session list requests a single engine from a host.  The bridge already distinguishes preview, session load and a running turn. | Query each authorized source independently.  Preserve per-source cursors, freshness and action capabilities. |
| Handoff | A Mac can send a conversation reference to the phone.  Pairing IDs are device-local. | Match a stable source identity and an authorized local pairing.  Preserve the source branch and last-read position. |
| Usage | Project Usage reads cumulative host counters and up to 500 recent measured turns observed locally across projects. | Offer an exact thread filter and latency distributions now.  Add a host measurement journal for comparable cross-device history next. |

## Build Order

1. **All Threads.**  Put Needs You, Running, Unread, Drafts, Pinned and Recent above projects.  Load cached metadata first and query a bounded number of sources concurrently.  One failed host keeps its last-known rows marked stale.  Search title, source, project, model, repository, branch and ticket.  Scope full-text search to opted-in sources.  Show page limits and a separate retry for each source.
2. **Shared projects.**  Start with one chosen, paired host as the directory for opted-in projects.  Synchronize minimal project membership, names, pins, archive markers and reading cursors.  Keep credentials and transcripts on their original hosts.  Authenticate the source again before viewing content or performing an action.  Use record revisions, deletion markers and a conflict UI for two edits to one label.
3. **Live control.**  Let many clients watch a turn.  Require a current host-issued controller revision for steering or stopping.  Use request idempotency and a durable receipt before offering a retry after disconnect.  Resolve approvals once against the current request and turn revision, then broadcast the outcome.  An offline device may draft but must never replay an approval.
4. **Measurement journal.**  Give the host a bounded, versioned journal of completed turns, including failures and cancellations.  A client reconciles by host-issued event identity.  Separate unmatched older device observations.  Exclude text, file paths, arguments, results, credentials and raw provider responses.  Offer retention, clear and redacted export controls.
5. **Linked work.**  A handoff previews the goal, selected excerpts, decisions, branch and revision, changed files, verification and next step.  Show exclusions before choosing another account or provider.  Create an unsent draft with a link back.  Carry no permissions or hidden state.  Keep the source unchanged.

### Keys and Capabilities

A portable thread key needs an authenticated installation ID, a session-store namespace when an engine has multiple accounts or profiles, the engine ID and the native session ID.  The ID assigned when a device pairs, the socket address, a folder path, a title and a bearer-derived fingerprint are unsuitable portable keys.  Verify a stable installation identity through the paired channel.  Handle a restored or cloned identity as a conflict.  Unknown legacy tool assignments require disambiguation.  Merge aliases only when an adapter can prove they name the same backing record.

Use the Muse session reader to enrich listed and live rows without starting a new session.  Keep MiniMax Code (`mcode`) separate from the MiniMax profile in the DeepSeek harness.  Preserve the host's Z Code capabilities.  Negotiate [ACP enumeration](https://agentclientprotocol.com/protocol/v1/session-list) and [loading](https://agentclientprotocol.com/protocol/session-setup) separately.  Test [Codex App Server](https://developers.openai.com/codex/app-server) and [Claude Agent SDK](https://code.claude.com/docs/en/agent-sdk/sessions) as additional adapters on authorized hosts.  A model API alone does not establish access to a coding tool's saved conversations.

Each row offers the actions the source supports, such as Watch Live, Resume Original, Open Read-Only or Start Linked Thread.  An unpaired device offers Pair This Host.  An unreachable host shows the last check and retry.  Removing a project reference never deletes an original session.

## Where the Data Belongs

- **During a turn** show the effective model, elapsed time, status and context headroom.  Let users pin one other metric.  Keep model fallback visible and mark estimates explicitly.
- **Thread inspector** shows the last turn, timeline, measured tokens, rate definition, context growth, tool activity, approval wait, failures and retries.  Keep time to first visible text distinct from time to first provider token.  Spans can overlap.  Never add overlapping wall times.
- **Project comparisons** filter by date, project, host, tool, thread, model and effort.  Show median and p95 latency, weighted throughput, tokens, cache reuse, failures, cancellations, approval delays and samples measured over samples eligible.  Compare like workloads.  Link each outlier to the supporting turn.
- **Billing and quotas** keep provider-reported charges, estimates and subscription limits separate.  Estimates require a dated rate, currency and treatment of cached or reasoning tokens.  Suppress unsupported costs.  Do not equate subscription usage with a free request.

A session total belongs to the lifetime of a thread.  Selecting threads active this week does not turn those totals into this week's consumption.  For period reports use measured events completed within the range.  Use total matched output divided by total matched generation seconds for generation rate.  Show a median after two timings and nearest-rank p95 after twenty, separately for first text and completion.  Global reports count a turn once even when several projects reference it.

## Native Interaction Priorities

On Mac, make Projects a persistent sidebar destination, consolidate route controls, and put Overview, Plan, Changes and Usage in a collapsible inspector.  Let Command-K jump to a thread, approval, file, project or saved search.  Keep keyboard approval focus conservative.  On iPhone, start with the item that needs a decision, then recent work.  Show source, activity, freshness and a short result on each row.  Open at the first unread message.  Preserve drafts and scroll position.  Keep approval evidence behind unlock.

Extend transcript paging, anchored search, saved filters, bookmarks, share-to-draft, project briefs, worktree conflict warnings, model fallback explanations and accessibility coverage before adding more permanent controls.  Reuse C-190's existing empty-state work.  Verify push delivery independently of signing declarations.

## Acceptance Scenarios

- Two tools on two machines return the same session ID.  All four rows survive, and archive, read and resume affect only the intended row.
- Two devices pair independently to one service.  A shared project survives a host rename, an offline edit and a reconnect.  A missing pairing cannot open the active machine instead.
- A thread created in an external CLI appears when the adapter supports discovery.  A listing-only source remains read-only.  A failed page cannot erase cached membership.
- A send loses its reply.  The phone and Mac reconcile one run, one approval outcome and one measured turn.  A stale request cannot control the next run.
- A switch from Muse to MiniMax creates a reviewable linked draft.  Empty or removed context stays excluded and no provider receives a request before Send.
- One host omits usage, another reports zero and a third reports a cumulative total only.  Each stays distinguishable across filtering, offline cache and exports.
- A very large thread list keeps the selected row and scroll anchor while the slowest host refreshes.  Record median and p95 for first usable row, resumed render time and search latency before and after.
