/**
 * Run a turn in the dsh host.
 *
 * The dsh-hosted engines (DeepSeek, MiniMax) live in the host: it owns their
 * threads, their plan, their tool calls and their approval requests.  The
 * sidecar drives that runtime over the host contract, so a native client sees
 * the same turn the web canvas sees, and the two are one interface rather
 * than two.
 *
 * The host can consume a prompt in a turn already open at the stream's
 * snapshot boundary, even when the stream opens before the prompt is sent.
 *
 * The host's descriptors put each endpoint's business object under one wire
 * key, and the gateway refuses an argument set that does not match the
 * descriptor exactly, so the turn's calls carry the host's `request`
 * envelope.
 */

import { randomUUID } from "node:crypto";
import { DshHostClient } from "./dshHostClient.ts";
import { dshHostEventToUpdate } from "./dshHostSessions.ts";
import { accountDshTurn, DSH_ACCOUNTING_EVENTS, type DshTurnAccounting } from "./dsh-host-turn-accounting.ts";
import type { SessionUpdate } from "./sessionUpdates.ts";

/** One image to send with a prompt. */
export interface DshHostImage {
  readonly mediaType: string;
  readonly data: string;
  readonly name?: string;
}

/** How a turn ended, in the vocabulary the clients already speak. */
export interface DshHostTurnResult {
  readonly stopReason: string;
  readonly accounting?: DshTurnAccounting;
}

/** The provider that runs one of Clutch's engines, and the models under it. */
export interface DshHostProvider {
  readonly provider: string;
  readonly models: readonly string[];
}

/** The host's own model catalog, as the host publishes it. */
interface DshHostModelCatalog {
  readonly groups?: readonly {
    readonly id?: string;
    readonly name?: string;
    readonly models?: readonly { readonly id?: string; readonly name?: string }[];
  }[];
}

/**
 * The provider that runs one of Clutch's engines in the host.
 *
 * The host names its own providers, and the names differ between an upstream
 * build and a machine that was configured by hand, so the sidecar asks the
 * host which providers it has and picks the one that carries the engine's
 * name.  Null means the host has no provider for that engine, and the turn
 * runs on whatever the host would use on its own.
 */
export async function hostProviderFor(
  client: DshHostClient,
  engine: string,
): Promise<DshHostProvider | null> {
  const wanted = engine.trim().toLowerCase();
  if (!wanted) return null;
  const catalog = (await client.call("session/modelCatalog", {})) as DshHostModelCatalog;
  const groups = Array.isArray(catalog?.groups) ? catalog.groups : [];
  const group =
    groups.find(
      (entry) => entry.id?.toLowerCase() === wanted || entry.name?.toLowerCase() === wanted,
    ) ??
    groups.find(
      (entry) =>
        entry.id?.toLowerCase().startsWith(`${wanted}-`) ||
        entry.name?.toLowerCase().includes(wanted),
    );
  if (!group?.id) return null;
  const models = Array.isArray(group.models) ? group.models : [];
  return {
    provider: group.id,
    models: models
      .map((model: { readonly id?: string }) => model.id)
      .filter((id: string | undefined): id is string => typeof id === "string" && id.length > 0),
  };
}

/**
 * Point one host thread at the model the client asked for.
 *
 * The host resolves the pair it is given, so a model it does not know is
 * refused.  The host's own model for the provider is used instead, so the
 * turn still runs on the engine the client picked even when the two sides
 * do not spell the model the same way.
 *
 * The host also remembers the selection as its own default, which is what
 * the web canvas does with the model it picks.
 */
export async function selectHostModel(
  client: DshHostClient,
  sessionId: string,
  provider: DshHostProvider,
  model: string | null,
  effort: string | null,
): Promise<string | null> {
  const wanted = model ?? provider.models[0] ?? null;
  if (!wanted) return null;
  const payload = {
    sessionId,
    provider: provider.provider,
    model: wanted,
    ...(effort ? { reasoningEffort: effort } : {}),
  };
  try {
    await client.call("session/selectModel", { request: payload });
    return wanted;
  } catch (err) {
    const fallback = provider.models[0];
    if (!fallback || fallback === wanted) throw err;
    await client.call("session/selectModel", { request: { ...payload, model: fallback } });
    return fallback;
  }
}

/** Read one record out of an unknown value, or null. */
function readRecord(value: unknown): Record<string, unknown> | null {
  return typeof value === "object" && value !== null && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

/**
 * The host's reason for ending a turn, in the clients' vocabulary.
 *
 * The host names the reasons its agent loop knows; the clients know ACP's
 * three, and show anything else as the turn's ending.  A turn that completed
 * is the only one that reads as a normal end.
 */
function turnEndReason(value: unknown): string {
  const reason = readRecord(value);
  const kind = typeof reason?.["kind"] === "string" ? (reason["kind"] as string) : "";
  if (kind === "completed") return "end_turn";
  if (kind === "aborted") return "cancelled";
  return kind || "end_turn";
}

/**
 * Open a thread in the host.
 *
 * The host names every session it owns, so a thread the sidecar starts is a
 * host thread: it shows up in the host's own list, it survives a restart of
 * the sidecar, and the next turn can resume it.
 */
export async function createDshHostSession(
  client: DshHostClient,
  options: { readonly cwd: string; readonly agentPreset?: string },
): Promise<string> {
  const value = await client.call("session/create", {
    request: {
      cwd: options.cwd,
      ...(options.agentPreset ? { agentPreset: options.agentPreset } : {}),
    },
  });
  const sessionId = readRecord(value)?.["sessionId"];
  if (typeof sessionId !== "string" || sessionId.length === 0) {
    throw new Error("the host created a session without naming it");
  }
  return sessionId;
}

/**
 * Run one turn in the host and report what it produced.
 *
 * The turn's events arrive on the session's own stream: the transcript, the
 * plan, and the tool calls are all translated into the one vocabulary the
 * clients render, so a DeepSeek thread and a MiniMax Code thread look the
 * same to the phone.
 */
export async function runDshHostTurn(
  client: DshHostClient,
  options: {
    readonly sessionId: string;
    readonly prompt: string;
    readonly images?: readonly DshHostImage[];
    readonly onUpdate: (update: SessionUpdate) => void;
    readonly onPromptObserved?: () => void;
    readonly onTurnEnded?: () => void;
    readonly signal?: AbortSignal;
  },
): Promise<DshHostTurnResult> {
  const { sessionId, prompt, onUpdate } = options;
  const requestId = `clutch-${randomUUID()}`;
  const trackPrompt = options.onPromptObserved !== undefined;
  let observedTurn: number | undefined;
  let matchingPrompt = false;
  let overlappingPrompt = false;
  let accountingRecords: Record<string, unknown>[] | undefined;
  const streamAbort = new AbortController();
  const signal = options.signal
    ? AbortSignal.any([options.signal, streamAbort.signal])
    : streamAbort.signal;
  const stream = client.stream(
    "session/follow",
    {
      request: {
        address: { kind: "session", sessionId },
        // The host opens the stream with a snapshot of the committed log,
        // and this turn reads the live events alone, so the snapshot is
        // skipped when it arrives.  It is still built, and without a bound
        // the host pages the whole thread over the wire to build it.  One
        // message is the smallest window the host accepts, so the transfer
        // is bounded without changing what the turn reads.
        maxMessages: 1,
      },
    },
    // A cancelled turn must not leave the host holding the session open for
    // a stream nobody reads.
    { signal },
  );
  const iterator = stream[Symbol.asyncIterator]();

  let resolveSnapshot!: (ready: boolean) => void;
  const snapshotReady = new Promise<boolean>((resolve) => { resolveSnapshot = resolve; });
  let settleTurn!: (reason: string) => void;
  let failure: Error | null = null;
  const finished = new Promise<string>((resolve) => {
    settleTurn = resolve;
  });

  const pump = (async (): Promise<void> => {
    try {
      for (;;) {
        const step = await iterator.next();
        if (step.done) break;
        const frame = readRecord(step.value);
        if (!frame) continue;
        // The opening snapshot is the thread's history, not this turn.
        if (frame["type"] === "snapshot") {
          resolveSnapshot(true);
          continue;
        }
        const inner = frame["type"] === "event" ? readRecord(frame["event"]) : frame;
        const type = inner?.["type"];
        const data = readRecord(inner?.["data"]);
        const turn = data?.["turn"];
        if (trackPrompt && type === "turn/start" && typeof turn === "number") {
          observedTurn = turn;
          matchingPrompt = false;
          overlappingPrompt = false;
          accountingRecords = [];
        }
        if (trackPrompt && type === "user/message") {
          const source = readRecord(data?.["source"]);
          if (source?.["kind"] === "user" && source["rpcId"] === requestId) {
            // The request ID identifies our prompt even if its turn started
            // before the live feed could begin accounting.
            if (!matchingPrompt) options.onPromptObserved?.();
            matchingPrompt = true;
          } else if (source?.["kind"] === "user") {
            // Provider totals belong to the whole turn, which can consume
            // messages from multiple users.
            overlappingPrompt = true;
            accountingRecords = undefined;
          } else if (!source) {
            // An unattributed message could also belong to another user.
            accountingRecords = undefined;
          }
        }
        if (inner && typeof type === "string" && DSH_ACCOUNTING_EVENTS.has(type) && accountingRecords) {
          if (accountingRecords.length < 256) accountingRecords.push(inner);
          else accountingRecords = undefined;
        }
        if (type === "turn/end") {
          if (trackPrompt && typeof turn === "number") {
            if (observedTurn !== undefined && turn !== observedTurn) continue;
            // A matched prompt can claim the end of the feed's only open
            // turn even if its start predates the feed.
            if (!matchingPrompt && (observedTurn === undefined || overlappingPrompt)) {
              observedTurn = undefined;
              overlappingPrompt = false;
              accountingRecords = undefined;
              continue;
            }
          }
          options.onTurnEnded?.();
          settleTurn(turnEndReason(data?.["reason"]));
          return;
        }
        // Older event producers may omit prompt source metadata. Keep their
        // visible conversation while leaving turn accounting unavailable.
        if (trackPrompt && !matchingPrompt && (observedTurn === undefined || overlappingPrompt)) continue;
        const update = dshHostEventToUpdate(sessionId, inner);
        if (update) onUpdate(update);
      }
      // The stream ended without the turn ending: the host dropped it.
      settleTurn("cancelled");
    } catch (err) {
      failure = err instanceof Error ? err : new Error(String(err));
      settleTurn("cancelled");
    }
  })();

  const content: Array<Record<string, unknown>> = [{ type: "text", text: prompt }];
  for (const image of options.images ?? []) {
    content.push({
      type: "image",
      mediaType: image.mediaType,
      data: image.data,
      ...(image.name ? { name: image.name } : {}),
    });
  }

  const abort = (): void => {
    resolveSnapshot(false);
    settleTurn("cancelled");
  };
  options.signal?.addEventListener("abort", abort, { once: true });
  try {
    if (options.signal?.aborted) return { stopReason: "cancelled" };
    if (trackPrompt) {
      // Wait for the baseline before submitting. An immediate turn can
      // otherwise land inside the snapshot and never appear in the live feed.
      const ready = await Promise.race([
        snapshotReady,
        finished.then(() => false),
        deadline(10_000).then(() => false),
      ]);
      if (!ready || options.signal?.aborted) {
        if (failure) throw failure;
        if (options.signal?.aborted) return { stopReason: "cancelled" };
        throw new Error("the host did not open the turn stream before the prompt");
      }
    }
    await client.call("session/prompt", {
      request: {
        requestId,
        sessionId,
        mode: "queue",
        content,
      },
    });
    const stopReason = await finished;
    if (failure) throw failure;
    const accounting = accountingRecords && matchingPrompt && !overlappingPrompt
      ? await accountDshTurn(accountingRecords)
      : undefined;
    return { stopReason, ...(accounting ? { accounting } : {}) };
  } finally {
    options.signal?.removeEventListener("abort", abort);
    streamAbort.abort();
    // Stops the host from holding the session open for a stream nobody
    // reads.  The wait is bounded: a stream that does not end on its own
    // must not hold the turn open after the owner stopped it.
    await Promise.race([iterator.return?.(), deadline(CLEANUP_TIMEOUT_MS)]);
    await Promise.race([pump.catch(() => undefined), deadline(CLEANUP_TIMEOUT_MS)]);
  }
}

/** How long the turn waits for its own cleanup before letting go. */
const CLEANUP_TIMEOUT_MS = 250;

/** A promise that settles after the given time, or immediately when raced. */
function deadline(ms: number): Promise<void> {
  return new Promise<void>((resolve) => {
    const timer = setTimeout(resolve, ms);
    timer.unref?.();
  });
}
