import type { deriveTurnTokenUsage } from "@deepseek-ai/dsh-token-meter/client";
import { z } from "zod";

type HostEvent = Parameters<typeof deriveTurnTokenUsage>[0][number];

export interface DshTurnAccounting {
  inputTokens?: number;
  outputTokens?: number;
  outputTokensPerSecond?: number;
  model?: string;
  provider?: string;
}

const accountingEventTypes = [
  "turn/start", "turn/end", "step/start", "step/end", "assistant/message", "assistant/attempt",
  "llm/retry", "llm/retry-started",
] as const;

/** Retain only records needed to prove completeness and read request timings. */
export const DSH_ACCOUNTING_EVENTS: ReadonlySet<string> = new Set(accountingEventTypes);

const AccountingEnvelopesSchema = z.array(z.object({
  type: z.enum(accountingEventTypes),
  time: z.number().optional(),
  data: z.record(z.string(), z.unknown()),
}));
const TurnPositionSchema = z.object({ turn: z.number().int().nonnegative() });
const StepPositionSchema = TurnPositionSchema.extend({ step: z.number().int().nonnegative() });
const MessageRouteSchema = z.object({
  message: z.object({ source: z.object({ model: z.string().min(1), provider: z.string().min(1) }) }),
});
const AssistantStreamSchema = z.array(z.union([
  z.object({ type: z.literal("chunk"), time: z.number(), chunk: z.looseObject({ type: z.string() }) }),
  z.looseObject({ type: z.enum(["text-chunks", "reasoning-chunks", "tool-call-chunks"]) }),
]));
const AccountingEventsSchema = z.array(z.discriminatedUnion("type", [
  z.object({ type: z.enum(["turn/start", "turn/end"]), data: TurnPositionSchema }),
  z.object({ type: z.enum(["step/start", "step/end", "llm/retry", "llm/retry-started"]), data: StepPositionSchema }),
  z.object({ type: z.literal("assistant/attempt"), data: StepPositionSchema.extend({ stream: AssistantStreamSchema }) }),
  z.object({
    type: z.literal("assistant/message"),
    time: z.number().optional(),
    data: StepPositionSchema.extend({
      ...MessageRouteSchema.shape,
      stream: AssistantStreamSchema,
      usage: z.record(z.string(), z.unknown()).optional(),
      interrupted: z.boolean().optional(),
    }),
  }),
]));

export async function accountDshTurn(records: readonly unknown[]): Promise<DshTurnAccounting | undefined> {
  const envelopes = AccountingEnvelopesSchema.safeParse(records);
  if (!envelopes.success) return undefined;

  const messages = envelopes.data.filter((record) => record.type === "assistant/message");
  const observedRoutes = new Map<string, { model: string; provider: string }>();
  let missingRoute = false;
  for (const event of messages) {
    const parsed = MessageRouteSchema.safeParse(event.data);
    if (parsed.success) {
      const route = parsed.data.message.source;
      observedRoutes.set(JSON.stringify([route.model, route.provider]), route);
    } else {
      missingRoute = true;
    }
  }
  const includesRetry = envelopes.data.some((record) =>
    record.type === "assistant/attempt" || record.type === "llm/retry" || record.type === "llm/retry-started"
  );
  const observedRoute = !missingRoute && !includesRetry && observedRoutes.size === 1
    ? observedRoutes.values().next().value
    : undefined;

  const parsedEvents = AccountingEventsSchema.safeParse(envelopes.data);
  if (!parsedEvents.success) return observedRoute;

  try {
    const [{ deriveTurnTokenUsage }, { expandAssistantStream, isTokenDelta }] = await Promise.all([
      import("@deepseek-ai/dsh-token-meter/client"),
      import("@deepseek-ai/dsh-llm/assistant-stream"),
    ]);
    // The schema selects the fields the pinned helper reads, including the
    // attempt boundaries. The helper then validates lifecycle and token counts.
    const events = parsedEvents.data as unknown as readonly HostEvent[];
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
      let firstToken: number | undefined;
      try {
        firstToken = expandAssistantStream(stream).find(({ chunk }) => isTokenDelta(chunk))?.time;
      } catch {
        return accounting;
      }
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
