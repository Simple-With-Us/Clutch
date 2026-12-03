import { describe, expect, it } from "vitest";
import { collectTurnMetrics } from "../src/web/turn-metrics.ts";

describe("request-local turn metrics", () => {
  it("separates preparation from execution and freezes timing at completion", () => {
    let time = 80;
    const metrics = collectTurnMetrics(() => time);
    time = 90;
    metrics.visibleText("A replay event during setup");
    time = 100;
    metrics.beginPrompt();
    time = 112;
    metrics.visibleText(" \n");
    time = 136;
    metrics.beginPrompt();
    metrics.visibleText("Hello");
    time = 160;
    metrics.visibleText(" again");
    metrics.complete();
    time = 200;

    expect(metrics.snapshot()).toMatchObject({
      elapsedMs: 60,
      setupMs: 20,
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
    metrics.beginPrompt();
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
    metrics.beginPrompt();
    metrics.tool("finished-before-observation", "completed");
    metrics.tool("interrupted", "running");
    metrics.approval("unanswered");

    expect(metrics.snapshot().toolCount).toBe(2);
    expect(metrics.snapshot().toolActiveMs).toBeUndefined();
    expect(metrics.snapshot().approvalWaitMs).toBeUndefined();
    expect(metrics.snapshot().inputTokens).toBeUndefined();
  });

  it("does not report execution time when the prompt never starts", () => {
    const metrics = collectTurnMetrics(() => 0);
    metrics.complete();
    metrics.beginPrompt();
    metrics.visibleText("An unrelated update");
    expect(metrics.snapshot().elapsedMs).toBeUndefined();
    expect(metrics.snapshot().setupMs).toBeUndefined();
    expect(metrics.snapshot().firstVisibleTextMs).toBeUndefined();
  });
});
