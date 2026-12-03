import { performance } from "node:perf_hooks";
import type { DshTurnAccounting } from "./dsh-host-turn-accounting.ts";

class ActivityWindows {
  private seen = new Set<string>();
  private open = new Set<string>();
  private started = new Set<string>();
  private startedAt: number | undefined;
  private total = 0;
  private completed = false;
  private missingStart = false;

  get count(): number { return this.seen.size; }

  get duration(): number | undefined {
    return this.completed && !this.missingStart && this.open.size === 0 ? Math.round(this.total) : undefined;
  }

  start(id: string, now: () => number): void {
    if (this.started.has(id)) return;
    this.started.add(id);
    this.seen.add(id);
    this.open.add(id);
    this.startedAt ??= now();
  }

  end(id: string, now: () => number): void {
    if (!this.open.delete(id) || this.open.size > 0 || this.startedAt === undefined) return;
    this.total += now() - this.startedAt;
    this.completed = true;
    this.startedAt = undefined;
  }

  endObserved(id: string, now: () => number): void {
    if (!this.started.has(id)) this.missingStart = true;
    this.end(id, now);
    this.observe(id);
  }

  observe(id: string): void {
    this.seen.add(id);
  }
}

/** Request-local observations from the sidecar's live prompt stream. */
export function collectTurnMetrics(now = () => performance.now()) {
  const requestOpenedAt = now();
  const tools = new ActivityWindows();
  let startedAt: number | undefined;
  const approvals = new ActivityWindows();
  let firstVisibleTextMs: number | undefined;
  let finishedAt: number | undefined;

  return {
    beginPrompt(): void {
      if (finishedAt === undefined) startedAt ??= now();
    },
    visibleText(text: string): void {
      if (startedAt !== undefined && finishedAt === undefined && firstVisibleTextMs === undefined && text.trim().length > 0) {
        firstVisibleTextMs = Math.round(now() - startedAt);
      }
    },
    tool(id: string, status: string | undefined): void {
      if (!id) return;
      switch (status) {
        case "pending":
          // Pending tools count as requests but have not started execution.
          tools.observe(id);
          break;
        case "running":
        case "in_progress":
          tools.start(id, now);
          break;
        case "completed":
        case "failed":
        case "cancelled":
        case "canceled":
        case "rejected":
          tools.endObserved(id, now);
          break;
        default:
          tools.observe(id);
      }
    },
    approval(id: string): void { approvals.start(id, now); },
    approvalSettled(id: string): void {
      if (finishedAt === undefined) approvals.end(id, now);
    },
    complete(): void { finishedAt ??= now(); },
    snapshot(metadata?: { model?: string; provider?: string }, accounting?: DshTurnAccounting) {
      return {
        elapsedMs: startedAt === undefined ? undefined : Math.round((finishedAt ?? now()) - startedAt),
        setupMs: startedAt === undefined ? undefined : Math.round(startedAt - requestOpenedAt),
        firstVisibleTextMs,
        toolCount: tools.count,
        toolActiveMs: tools.duration,
        approvalCount: approvals.count,
        approvalWaitMs: approvals.duration,
        model: accounting ? accounting.model : metadata?.model,
        provider: accounting ? accounting.provider : metadata?.provider,
        // Session snapshots and most-recent call samples cannot account for a turn.
        usageProvenance: accounting?.inputTokens !== undefined ? "provider_reported_turn" : "unavailable",
        inputTokens: accounting?.inputTokens,
        outputTokens: accounting?.outputTokens,
        outputTokensPerSecond: accounting?.outputTokensPerSecond,
      };
    },
  };
}
