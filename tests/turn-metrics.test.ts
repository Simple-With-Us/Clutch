import { describe, expect, it } from "vitest";
import { collectTurnMetrics } from "../src/web/turn-metrics.ts";

describe("request-local turn metrics", () => {
  it("records only the earliest visible text and holds elapsed time at completion", () => {
    let time = 100;
    const metrics = collectTurnMetrics(() => time);
    time = 112;
    metrics.visibleText(" \n");
    time = 136;
    metrics.visibleText("Hello");
    time = 160;
    metrics.visibleText(" again");
    metrics.complete();
    time = 200;

    expect(metrics.snapshot()).toMatchObject({
      elapsedMs: 60,
      firstVisibleTextMs: 36,
      toolCount: 0,
      approvalCount: 0,
      usageProvenance: "unavailable",
    });
    expect(metrics.snapshot().outputTokensPerSecond).toBeUndefined();
  });

  it("deduplicates parallel tools and approvals and measures their wall-time unions", () => {
    let time = 0;
    const metrics = collectTurnMetrics(() => time);
    metrics.tool("parent", "pending");
    time = 5;
    metrics.tool("parent", "in_progress");
    metrics.approval("first");
    time = 10;
    metrics.tool("child", "running");
    metrics.approval("second");
    time = 20;
    metrics.tool("child", "completed");
    metrics.approvalSettled("first");
    time = 30;
    metrics.tool("parent", "completed");
    metrics.approvalSettled("second");
    time = 35;
    metrics.tool("parent", "completed");

    expect(metrics.snapshot()).toMatchObject({
      toolCount: 2,
      toolActiveMs: 25,
      approvalCount: 2,
      approvalWaitMs: 25,
    });
  });

  it("leaves time and usage unknown when a lifecycle boundary is absent", () => {
    const metrics = collectTurnMetrics(() => 0);
    metrics.tool("finished-before-observation", "completed");
    metrics.tool("interrupted", "running");
    metrics.approval("unanswered");

    expect(metrics.snapshot().toolCount).toBe(2);
    expect(metrics.snapshot().toolActiveMs).toBeUndefined();
    expect(metrics.snapshot().approvalWaitMs).toBeUndefined();
    expect(metrics.snapshot().inputTokens).toBeUndefined();
  });
});
