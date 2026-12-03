import type { deriveTurnTokenUsage } from "@deepseek-ai/dsh-token-meter/client";

type HostEvent = Parameters<typeof deriveTurnTokenUsage>[0][number];

export interface DshTurnAccounting {
  inputTokens?: number;
  outputTokens?: number;
  outputTokensPerSecond?: number;
  model?: string;
  provider?: string;
}

/** Retain only records needed to prove completeness and read request timings. */
export const DSH_ACCOUNTING_EVENTS: ReadonlySet<string> = new Set([
  "turn/start", "turn/end", "step/start", "step/end", "assistant/message", "assistant/attempt",
  "llm/retry", "llm/retry-started",
]);

export async function accountDshTurn(records: readonly Record<string, unknown>[]): Promise<DshTurnAccounting | undefined> {
  const messages = records.filter((record) => record["type"] === "assistant/message");
  const observedRoutes = new Map<string, { model: string; provider: string }>();
  let missingRoute = false;
  for (const event of messages) {
    const assistant = event["data"] as { message?: { source?: { model?: unknown; provider?: unknown } } } | undefined;
    const { model, provider } = assistant?.message?.source ?? {};
    if (typeof model === "string" && model && typeof provider === "string" && provider) {
      observedRoutes.set(JSON.stringify([model, provider]), { model, provider });
    } else {
      missingRoute = true;
    }
  }
  const includesRetry = records.some((record) =>
    record["type"] === "assistant/attempt" || record["type"] === "llm/retry" || record["type"] === "llm/retry-started"
  );
  const observedRoute = !missingRoute && !includesRetry && observedRoutes.size === 1
    ? observedRoutes.values().next().value
    : undefined;

  try {
    const [{ deriveTurnTokenUsage }, { assistantStreamFirstTokenTime }] = await Promise.all([
      import("@deepseek-ai/dsh-token-meter/client"),
      import("@deepseek-ai/dsh-llm/assistant-stream"),
    ]);
    // The pinned host's optional protocol helper rejects incomplete lifecycles
    // and unsafe counts. Malformed frames and absent packages degrade to unknown.
    const events = records as unknown as readonly HostEvent[];
    const usage = deriveTurnTokenUsage(events);
    if (!usage) return observedRoute;
    const route = usage.routes?.length === 1 ? usage.routes[0] : observedRoute;
    const accounting: DshTurnAccounting = {
      inputTokens: usage.totalTokens - usage.outputTokens,
      outputTokens: usage.outputTokens,
      ...(route ? { model: route.model, provider: route.provider } : {}),
    };

    // Only publish a rate if every billed attempt has an exact output count
    // and original timing. Failed or interrupted attempts can still have a
    // usage record, but have no complete generation window here.
    if (includesRetry) {
      return accounting;
    }
    let generationMs = 0;
    let timedTokens = 0;
    for (const event of events) {
      if (event.type !== "assistant/message") continue;
      const { stream, usage: sample, interrupted } = event.data;
      if (interrupted || !sample) return accounting;
      const firstToken = assistantStreamFirstTokenTime(stream);
      const duration = firstToken === undefined ? NaN : event.time - firstToken;
      if (!Number.isFinite(duration) || duration <= 0) return accounting;
      generationMs += duration;
      timedTokens += sample.outputTokens;
    }
    if (generationMs > 0 && timedTokens === accounting.outputTokens) {
      accounting.outputTokensPerSecond = 1_000 * timedTokens / generationMs;
    }
    return accounting;
  } catch {
    return observedRoute;
  }
}
