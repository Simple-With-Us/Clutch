import { describe, it, expect } from "vitest";

import { createDshHostSession, hostProviderFor, runDshHostTurn, selectHostModel } from "../src/web/dshHostTurn.ts";
import type { DshHostClient } from "../src/web/dshHostClient.ts";
import type { SessionUpdate } from "../src/web/sessionUpdates.ts";

/**
 * dsh-host-turn — running a turn inside the dsh host.
 *
 * The dsh-hosted engines live in the host: it owns their threads, their
 * plan, their tool calls and their approval requests.  A turn that runs
 * there is the same turn the web canvas runs, so the sidecar drives it over
 * the host's contract and translates what it hears into the one vocabulary
 * the clients render.
 *
 * The tests drive it against a host that behaves like the real one: it
 * answers `session/create`, it acknowledges the prompt and then runs the
 * turn, and it ends the turn with the event the clients read as the end.
 */

class FakeHost {
  readonly calls: Array<{ endpoint: string; args: Record<string, unknown> }> = [];
  readonly streams: Array<{ endpoint: string; args: Record<string, unknown> }> = [];

  /** The model catalog the host publishes. */
  catalog: unknown = {
    default: { provider: "deepseek-official", model: "DeepSeek-V4.1-Pro" },
    routableProviders: ["deepseek-official"],
    groups: [
      {
        id: "deepseek-official",
        name: "DeepSeek",
        models: [{ id: "DeepSeek-V4.1-Pro", name: "DeepSeek-V4.1-Pro" }],
      },
      {
        id: "minimax",
        name: "MiniMax",
        models: [{ id: "MiniMax-M3.1-Flash", name: "MiniMax-M3.1-Flash" }],
      },
    ],
  };

  /** The models the host refuses to run. */
  refusedModels: string[] = [];

  private readonly queue: unknown[] = [];
  private readonly waiters: Array<() => void> = [];

  /** The frames the host sends once the prompt is acknowledged. */
  onPrompt: unknown[] | ((requestId: string) => unknown[]) = [];

  async *stream(
    endpoint: string,
    args: Record<string, unknown>,
    options: { readonly signal?: AbortSignal } = {},
  ): AsyncGenerator<unknown> {
    this.streams.push({ endpoint, args });
    // A cancelled stream ends like a finished one, so the reader stops and
    // the generator's cleanup runs.
    let cancelled = false;
    const onAbort = (): void => {
      cancelled = true;
      this.waiters.shift()?.();
    };
    options.signal?.addEventListener("abort", onAbort, { once: true });
    try {
      yield { type: "snapshot" };
      for (;;) {
        while (this.queue.length > 0) yield this.queue.shift();
        if (cancelled) return;
        await new Promise<void>((resolve) => this.waiters.push(resolve));
        if (cancelled) return;
      }
    } finally {
      options.signal?.removeEventListener("abort", onAbort);
    }
  }

  async call(endpoint: string, args: Record<string, unknown>): Promise<unknown> {
    this.calls.push({ endpoint, args });
    if (endpoint === "session/create") return { sessionId: "host-session-1" };
    if (endpoint === "session/modelCatalog") return this.catalog;
    if (endpoint === "session/selectModel") {
      const request = business(args);
      const model = String(request["model"] ?? "");
      if (this.refusedModels.includes(model)) {
        throw new Error(`model-unavailable: ${model}`);
      }
      return { selected: { provider: request["provider"], model } };
    }
    if (endpoint === "session/prompt") {
      const frames = typeof this.onPrompt === "function"
        ? this.onPrompt(String(business(args)["requestId"]))
        : this.onPrompt;
      for (const frame of frames) this.push(frame);
    }
    return undefined;
  }

  push(frame: unknown): void {
    this.queue.push(frame);
    this.waiters.shift()?.();
  }

  asClient(): DshHostClient {
    return this as unknown as DshHostClient;
  }
}

/** One host event, in the shape the host's stream carries. */
function event(type: string, data: unknown, time: unknown = 0): unknown {
  return { type: "event", event: { type, seq: 1, time, data } };
}

/**
 * The business object the host received under the endpoint's wire key.
 *
 * The host's descriptors put each endpoint's arguments under one key, and the
 * gateway refuses an argument set that does not match, so every call the
 * sidecar makes carries its business object inside that envelope.
 */
function business(args: Record<string, unknown>): Record<string, unknown> {
  const envelope = args["request"];
  return (envelope as Record<string, unknown> | undefined) ?? args;
}

describe("opening a thread in the host", () => {
  it("asks the host for a session and keeps its id", async () => {
    const host = new FakeHost();
    const sessionId = await createDshHostSession(host.asClient(), { cwd: "/work" });
    expect(sessionId).toBe("host-session-1");
    expect(host.calls[0]).toEqual({
      endpoint: "session/create",
      args: { request: { cwd: "/work" } },
    });
  });

  it("names the agent preset when one is asked for", async () => {
    const host = new FakeHost();
    await createDshHostSession(host.asClient(), { cwd: "/work", agentPreset: "deepseek" });
    expect(host.calls[0]?.args).toEqual({
      request: { cwd: "/work", agentPreset: "deepseek" },
    });
  });

  it("refuses a session the host did not name", async () => {
    const host = new FakeHost();
    const unnamed = {
      call: async () => ({}),
    } as unknown as DshHostClient;
    await expect(createDshHostSession(unnamed, { cwd: "/work" })).rejects.toThrow(/without naming it/);
    expect(host.calls).toHaveLength(0);
  });
});

describe("running a turn in the host", () => {
  it("opens the thread's stream and then sends the prompt", async () => {
    const host = new FakeHost();
    host.onPrompt = [event("turn/end", { reason: { kind: "completed" } })];

    await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Fix the failing test",
      onUpdate: () => undefined,
    });

    // The stream is opened first, so no event of the turn is missed.
    expect(host.streams[0]?.endpoint).toBe("session/follow");
    expect(host.streams[0]?.args).toEqual({
      // The turn reads the live events alone, so it asks for the smallest
      // window the host accepts: the snapshot it skips is not transferred.
      request: {
        address: { kind: "session", sessionId: "host-session-1" },
        maxMessages: 1,
      },
    });
    const prompt = host.calls.find((call) => call.endpoint === "session/prompt");
    const asked = business(prompt?.args ?? {});
    expect(asked["sessionId"]).toBe("host-session-1");
    expect(asked["mode"]).toBe("queue");
    expect(asked["content"]).toEqual([{ type: "text", text: "Fix the failing test" }]);
    expect(typeof asked["requestId"]).toBe("string");
  });

  it("carries the attached images with the prompt", async () => {
    const host = new FakeHost();
    host.onPrompt = [event("turn/end", { reason: { kind: "completed" } })];

    await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "What is this?",
      images: [{ mediaType: "image/png", data: "AAAA", name: "shot.png" }],
      onUpdate: () => undefined,
    });

    const prompt = host.calls.find((call) => call.endpoint === "session/prompt");
    expect(business(prompt?.args ?? {})["content"]).toEqual([
      { type: "text", text: "What is this?" },
      { type: "image", mediaType: "image/png", data: "AAAA", name: "shot.png" },
    ]);
  });

  it("translates what the host says into the clients' vocabulary", async () => {
    const host = new FakeHost();
    const updates: SessionUpdate[] = [];
    host.onPrompt = [
      event("user/message", { content: [{ type: "text", text: "Fix the failing test" }] }),
      event("todo/write", { todos: [{ content: "Read the test", status: "in_progress" }] }),
      event("assistant/message", {
        message: { content: [{ type: "text", text: "On it." }] },
      }),
      event("turn/end", { reason: { kind: "completed" } }),
    ];

    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Fix the failing test",
      onUpdate: (update) => updates.push(update),
    });

    expect(updates.map((update) => update.kind)).toEqual([
      "user_message_chunk",
      "plan",
      "agent_message_chunk",
    ]);
    expect(updates[1]?.plan).toEqual([
      { content: "Read the test", priority: "medium", status: "in_progress" },
    ]);
    expect(result.stopReason).toBe("end_turn");
  });

  it("attributes exact usage to the correlated host prompt and skips an overlapping earlier turn", async () => {
    const host = new FakeHost();
    const updates: SessionUpdate[] = [];
    host.onPrompt = (requestId) => [
      event("turn/start", { turn: 7 }),
      event("user/message", { source: { kind: "user", rpcId: "another-client" } }),
      event("assistant/message", { message: { content: [{ type: "text", text: "Earlier turn." }] } }),
      event("turn/end", { turn: 7, reason: { kind: "completed" } }),
      event("turn/start", { turn: 8 }),
      event("step/start", { turn: 8, step: 1 }),
      event("user/message", { source: { kind: "user", rpcId: requestId } }),
      event("assistant/message", {
        turn: 8,
        step: 1,
        message: {
          source: { provider: "deepseek-official", model: "DeepSeek-V4.1-Pro" },
          content: [{ type: "text", text: "This turn." }],
        },
        stream: [{ type: "text-chunks", time0: -500, index: 0, dt: [], texts: ["This turn."] }],
        usage: { inputTokens: 12, outputTokens: 8, totalTokens: 25 },
      }),
      event("step/end", { turn: 8, step: 1 }),
      event("turn/end", { turn: 8, reason: { kind: "completed" } }),
    ];

    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Measure this turn",
      onPromptObserved: () => undefined,
      onUpdate: (update) => updates.push(update),
    });
    expect(updates.map((update) => update.text)).toEqual(["This turn."]);
    expect(result).toEqual({
      stopReason: "end_turn",
      accounting: {
        inputTokens: 17,
        outputTokens: 8,
        outputTokensPerSecond: 16,
        provider: "deepseek-official",
        model: "DeepSeek-V4.1-Pro",
      },
    });
  });

  it("streams a correlated prompt in a turn already open at the snapshot", async () => {
    const host = new FakeHost();
    const observed: string[] = [];
    host.onPrompt = (requestId) => [
      event("step/start", { turn: 7, step: 1 }),
      event("user/message", {
        source: { kind: "user", rpcId: requestId },
        content: [{ type: "text", text: "Queued prompt" }],
      }),
      event("assistant/message", {
        turn: 7,
        step: 1,
        message: {
          source: { provider: "deepseek-official", model: "DeepSeek-V4.1-Pro" },
          content: [{ type: "text", text: "Queued reply." }],
        },
        stream: [{ type: "text-chunks", time0: -500, index: 0, dt: [], texts: ["Queued reply."] }],
        usage: { inputTokens: 12, outputTokens: 8, totalTokens: 20 },
      }),
      event("step/end", { turn: 7, step: 1 }),
      event("turn/end", { turn: 7, reason: { kind: "completed" } }),
    ];

    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Queued prompt",
      onPromptObserved: () => observed.push("matched"),
      onTurnEnded: () => observed.push("ended"),
      onUpdate: (update) => observed.push(update.text),
    });

    expect(observed).toEqual(["matched", "Queued prompt", "Queued reply.", "ended"]);
    expect(result).toEqual({ stopReason: "end_turn" });
  });

  it("keeps a visible host reply when its producer omitted prompt attribution", async () => {
    const host = new FakeHost();
    const updates: SessionUpdate[] = [];
    host.onPrompt = [
      event("turn/start", { turn: 1 }),
      event("user/message", { content: [{ type: "text", text: "Hello" }] }),
      event("assistant/message", { message: { content: [{ type: "text", text: "Still visible." }] } }),
      event("turn/end", { turn: 1, reason: { kind: "completed" } }),
    ];

    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Hello",
      onPromptObserved: () => { throw new Error("unattributed prompt must not start timing"); },
      onUpdate: (update) => updates.push(update),
    });

    expect(updates.map((update) => update.text)).toEqual(["Hello", "Still visible."]);
    expect(result).toEqual({ stopReason: "end_turn" });
  });

  it("withholds token counts when one host turn batches multiple clients' prompts", async () => {
    const host = new FakeHost();
    const observed: string[] = [];
    host.onPrompt = (requestId) => [
      event("turn/start", { turn: 1 }),
      event("step/start", { turn: 1, step: 1 }),
      event("user/message", {
        source: { kind: "user", rpcId: "another-client" },
        content: [{ type: "text", text: "Another prompt" }],
      }),
      event("user/message", { source: { kind: "user", rpcId: requestId } }),
      event("assistant/message", {
        turn: 1,
        step: 1,
        message: {
          source: { provider: "deepseek-official", model: "DeepSeek-V4.1-Pro" },
          content: [{ type: "text", text: "Shared reply." }],
        },
        usage: { inputTokens: 20, outputTokens: 8, totalTokens: 28 },
        stream: [],
      }),
      event("step/end", { turn: 1, step: 1 }),
      event("turn/end", { turn: 1, reason: { kind: "completed" } }),
    ];

    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "One of two prompts",
      onPromptObserved: () => observed.push("matched"),
      onUpdate: (update) => observed.push(update.text),
    });
    expect(observed).toEqual(["matched", "Shared reply."]);
    expect(result).toEqual({ stopReason: "end_turn" });
  });

  it("ignores a malformed turn end and keeps the correlated reply without accounting", async () => {
    const host = new FakeHost();
    const updates: SessionUpdate[] = [];
    host.onPrompt = (requestId) => [
      event("turn/start", { turn: 1 }),
      event("user/message", { source: { kind: "user", rpcId: requestId } }),
      event("turn/end", { turn: 1, reason: { kind: 17 } }),
      event("assistant/message", { message: { content: [{ type: "text", text: "Complete reply." }] } }),
      event("turn/end", { turn: 1, reason: { kind: "completed" } }),
    ];

    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Hello",
      onPromptObserved: () => undefined,
      onUpdate: (update) => updates.push(update),
    });

    expect(updates.map((update) => update.text)).toEqual(["Complete reply."]);
    expect(result).toEqual({ stopReason: "end_turn" });
  });

  it("keeps exact counts without a rate when the compact model stream is malformed", async () => {
    const host = new FakeHost();
    host.onPrompt = (requestId) => [
      event("turn/start", { turn: 1 }),
      event("user/message", { source: { kind: "user", rpcId: requestId } }),
      event("step/start", { turn: 1, step: 1 }),
      event("assistant/message", {
        turn: 1,
        step: 1,
        message: { source: { provider: "deepseek-official", model: "DeepSeek-V4.1-Pro" } },
        usage: { inputTokens: 10, outputTokens: 4, totalTokens: 14 },
        stream: [{ type: "text-chunks", time0: -500, index: 0, dt: [], texts: [42] }],
      }),
      event("step/end", { turn: 1, step: 1 }),
      event("turn/end", { turn: 1, reason: { kind: "completed" } }),
    ];

    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Hello",
      onPromptObserved: () => undefined,
      onUpdate: () => undefined,
    });

    expect(result).toEqual({
      stopReason: "end_turn",
      accounting: { inputTokens: 10, outputTokens: 4, provider: "deepseek-official", model: "DeepSeek-V4.1-Pro" },
    });
  });

  it("streams text and keeps exact counts when the host sends an invalid settlement timestamp", async () => {
    const host = new FakeHost();
    const updates: SessionUpdate[] = [];
    host.onPrompt = (requestId) => [
      event("turn/start", { turn: 1 }),
      event("user/message", { source: { kind: "user", rpcId: requestId } }),
      event("step/start", { turn: 1, step: 1 }),
      event("assistant/message", {
        turn: 1,
        step: 1,
        message: {
          source: { provider: "deepseek-official", model: "DeepSeek-V4.1-Pro" },
          content: [{ type: "text", text: "Still visible." }],
        },
        usage: { inputTokens: 10, outputTokens: 4, totalTokens: 14 },
        stream: [{ type: "text-chunks", time0: -500, index: 0, dt: [], texts: ["Still visible."] }],
      }, "wrong clock"),
      event("step/end", { turn: 1, step: 1 }),
      event("turn/end", { turn: 1, reason: { kind: "completed" } }),
    ];

    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Hello",
      onPromptObserved: () => undefined,
      onUpdate: (update) => updates.push(update),
    });

    expect(updates.map((update) => update.text)).toEqual(["Still visible."]);
    expect(result).toEqual({
      stopReason: "end_turn",
      accounting: { inputTokens: 10, outputTokens: 4, provider: "deepseek-official", model: "DeepSeek-V4.1-Pro" },
    });
  });

  it("reads a turn the host aborted as a cancellation", async () => {
    const host = new FakeHost();
    host.onPrompt = [event("turn/end", { reason: { kind: "aborted" } })];
    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Stop",
      onUpdate: () => undefined,
    });
    expect(result.stopReason).toBe("cancelled");
  });

  it("keeps a reason the clients do not know", async () => {
    const host = new FakeHost();
    host.onPrompt = [event("turn/end", { reason: { kind: "max-tokens" } })];
    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Long one",
      onUpdate: () => undefined,
    });
    expect(result.stopReason).toBe("max-tokens");
  });

  it("ends the turn when the owner stops it", async () => {
    const host = new FakeHost();
    host.onPrompt = [];
    const result = await runDshHostTurn(host.asClient(), {
      sessionId: "host-session-1",
      prompt: "Quiet",
      onUpdate: () => undefined,
      signal: AbortSignal.timeout(50),
    });
    expect(result.stopReason).toBe("cancelled");
  });
});

describe("choosing the model in the host", () => {
  it("finds the provider that runs the engine", async () => {
    const host = new FakeHost();
    const provider = await hostProviderFor(host.asClient(), "deepseek");
    expect(provider).toEqual({
      provider: "deepseek-official",
      models: ["DeepSeek-V4.1-Pro"],
    });
  });

  it("finds the provider by its name too", async () => {
    const host = new FakeHost();
    const provider = await hostProviderFor(host.asClient(), "minimax");
    expect(provider?.provider).toBe("minimax");
    expect(provider?.models).toEqual(["MiniMax-M3.1-Flash"]);
  });

  it("has no provider for an engine the host does not carry", async () => {
    const host = new FakeHost();
    expect(await hostProviderFor(host.asClient(), "muse")).toBe(null);
  });

  it("selects the model the client asked for", async () => {
    const host = new FakeHost();
    const provider = await hostProviderFor(host.asClient(), "deepseek");
    if (!provider) throw new Error("the host has no DeepSeek provider");
    const chosen = await selectHostModel(
      host.asClient(),
      "host-session-1",
      provider,
      "DeepSeek-V4.1-Pro",
      "high",
    );
    expect(chosen).toBe("DeepSeek-V4.1-Pro");
    const selection = host.calls.find((call) => call.endpoint === "session/selectModel");
    expect(selection?.args).toEqual({
      request: {
        sessionId: "host-session-1",
        provider: "deepseek-official",
        model: "DeepSeek-V4.1-Pro",
        reasoningEffort: "high",
      },
    });
  });

  it("uses the host's own model when the client named one it does not know", async () => {
    const host = new FakeHost();
    host.refusedModels = ["DeepSeek-V9"];
    const provider = await hostProviderFor(host.asClient(), "deepseek");
    if (!provider) throw new Error("the host has no DeepSeek provider");
    const chosen = await selectHostModel(
      host.asClient(),
      "host-session-1",
      provider,
      "DeepSeek-V9",
      null,
    );
    // The turn still runs on the engine the client picked.
    expect(chosen).toBe("DeepSeek-V4.1-Pro");
  });

  it("selects the provider's own model when the client named none", async () => {
    const host = new FakeHost();
    const provider = await hostProviderFor(host.asClient(), "minimax");
    if (!provider) throw new Error("the host has no MiniMax provider");
    const chosen = await selectHostModel(host.asClient(), "host-session-1", provider, null, null);
    expect(chosen).toBe("MiniMax-M3.1-Flash");
  });
});
