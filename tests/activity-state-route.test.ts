/**
 * The host's own answer about what the engines are doing.
 *
 * The push relay reaches a phone that is asleep, and this route answers
 * the phone that is awake, over the same authenticated channel the chat
 * and the session calls use.  What the answer may carry is the whole
 * point of the feature, so the rules are narrow:  counts, thread titles, a
 * status and a timestamp, and nothing about the request itself.
 */
import type { IncomingMessage, ServerResponse } from "node:http";

import { describe, expect, it } from "vitest";

import { ACTIVITY_STATE_PATH, handleActivityStateRequest } from "../src/web/activity-state-route.ts";
import {
  ActivityPushRelay,
  ActivityTokenStore,
  type ActivityThreadApproval,
  type ActivityThreadRun,
} from "../src/web/activityPushRelay.ts";

const TOKEN = "activity-state-test-cred";
const CREDENTIAL = `Bearer ${TOKEN}`;
const WRONG = `Bearer ${TOKEN}-wrong`;

function fakeResponse(): { res: ServerResponse; state: { status: number; body: string } } {
  const state = { status: 0, body: "" };
  const res = {
    writeHead(status: number) {
      state.status = status;
      return res;
    },
    end(value?: string) {
      state.body = value ?? "";
      return res;
    },
  } as unknown as ServerResponse;
  return { res, state };
}

function fakeRequest(method: string, authorization?: string): IncomingMessage {
  return {
    method,
    headers: authorization === undefined ? {} : { authorization },
  } as unknown as IncomingMessage;
}

const approval = (overrides: Partial<ActivityThreadApproval> = {}): ActivityThreadApproval => ({
  hostId: "local",
  engine: "minimax",
  sessionId: "s1",
  requestId: "r1",
  title: "Refactor The Parser",
  ...overrides,
});

const run = (overrides: Partial<ActivityThreadRun> = {}): ActivityThreadRun => ({
  hostId: "local",
  engine: "minimax",
  sessionId: "s1",
  title: "Refactor The Parser",
  ...overrides,
});

describe("the activity state route", () => {
  it("serves the route the phone asks for", () => {
    expect(ACTIVITY_STATE_PATH).toBe("/clutch/v1/activity");
  });

  it("refuses a request without the sidecar's credential", async () => {
    const missing = fakeResponse();

    expect(await handleActivityStateRequest(
      fakeRequest("GET"),
      missing.res,
      ACTIVITY_STATE_PATH,
      TOKEN,
      () => ({ approvals: [approval()], runs: [] }),
    )).toBe(true);

    expect(missing.state.status).toBe(401);

    const wrong = fakeResponse();

    expect(await handleActivityStateRequest(
      fakeRequest("GET", WRONG),
      wrong.res,
      ACTIVITY_STATE_PATH,
      TOKEN,
      () => ({ approvals: [approval()], runs: [] }),
    )).toBe(true);

    expect(wrong.state.status).toBe(401);
    expect(wrong.state.body).not.toContain("Refactor The Parser");
  });

  it("answers with the host's counts and up to three sessions", async () => {
    const { res, state } = fakeResponse();

    expect(await handleActivityStateRequest(
      fakeRequest("GET", CREDENTIAL),
      res,
      ACTIVITY_STATE_PATH,
      TOKEN,
      () => ({
        approvals: [
          approval({ sessionId: "w1" }),
          approval({ sessionId: "w2" }),
          approval({ sessionId: "w3" }),
          approval({ sessionId: "w4" }),
        ],
        runs: [run({ sessionId: "r1" })],
      }),
    )).toBe(true);

    expect(state.status).toBe(200);
    const body = JSON.parse(state.body);
    // The counts are the totals, so a summary never lies about how much
    // is waiting because only three sessions fit.
    expect(body.waitingCount).toBe(4);
    expect(body.runningCount).toBe(1);
    expect(body.sessions).toHaveLength(3);
    expect(body.sessions.map((row: { status: string }) => row.status)).toEqual(["waiting", "waiting", "waiting"]);
    expect(body.sessions[0].id).toBe("local|minimax|w1");
    expect(body.sessions[0].title).toBe("Refactor The Parser");
  });

  it("never carries a tool name, a reason, a command or a path", async () => {
    const poisoned = {
      hostId: "local",
      engine: "minimax",
      sessionId: "s1",
      requestId: "r1",
      title: "Refactor The Parser",
      toolName: "bash",
      reason: "rm -rf /important",
      callId: "call-42",
      cwd: "/Users/dev/app-dir",
      command: "echo build-log.txt",
    } as unknown as ActivityThreadApproval;

    const { res, state } = fakeResponse();

    await handleActivityStateRequest(
      fakeRequest("GET", CREDENTIAL),
      res,
      ACTIVITY_STATE_PATH,
      TOKEN,
      () => ({ approvals: [poisoned], runs: [] }),
    );

    for (const leak of ["bash", "rm -rf", "call-42", "app-dir", "build-log.txt"]) {
      expect(state.body, leak).not.toContain(leak);
    }
    expect(Object.keys(JSON.parse(state.body))).toEqual(["waitingCount", "runningCount", "sessions", "updatedAt"]);
  });

  it("stamps the state on Apple's reference-date scale", async () => {
    // The pushed content-state is decoded by the system with Apple's
    // default Date strategy, where a Date is seconds since 2001-01-01, so
    // the route writes the same scale:  one number means the same moment
    // in both places, and the phone names the scale it reads it on.
    const { res, state } = fakeResponse();

    await handleActivityStateRequest(
      fakeRequest("GET", CREDENTIAL),
      res,
      ACTIVITY_STATE_PATH,
      TOKEN,
      () => ({ approvals: [], runs: [] }),
      () => 1_700_000_000_000,
    );

    // 1_700_000_000 - 978_307_200:  the same moment on Apple's scale.
    expect(JSON.parse(state.body).updatedAt).toBe(721_692_800);
  });

  it("answers while the push relay is disabled", async () => {
    // The relay reaches a phone that is asleep and is off without an APNs
    // key;  the route reads the host's own knowledge instead, so it
    // answers either way.
    const relay = new ActivityPushRelay({
      store: new ActivityTokenStore("/nonexistent/clutch-activity-tokens.json"),
      enabled: false,
      snapshot: () => ({ approvals: [], runs: [] }),
    });
    expect(relay.enabled).toBe(false);

    const { res, state } = fakeResponse();

    await handleActivityStateRequest(
      fakeRequest("GET", CREDENTIAL),
      res,
      ACTIVITY_STATE_PATH,
      TOKEN,
      () => ({ approvals: [approval()], runs: [] }),
    );

    expect(state.status).toBe(200);
    expect(JSON.parse(state.body).waitingCount).toBe(1);
  });

  it("refuses a method it does not serve", async () => {
    const { res, state } = fakeResponse();

    await handleActivityStateRequest(
      fakeRequest("POST", CREDENTIAL),
      res,
      ACTIVITY_STATE_PATH,
      TOKEN,
      () => ({ approvals: [], runs: [] }),
    );

    expect(state.status).toBe(405);
  });

  it("answers a snapshot it cannot read with a static 503", async () => {
    const { res, state } = fakeResponse();

    await handleActivityStateRequest(
      fakeRequest("GET", CREDENTIAL),
      res,
      ACTIVITY_STATE_PATH,
      TOKEN,
      () => {
        throw new Error("the host is not answering");
      },
    );

    expect(state.status).toBe(503);
    expect(state.body).not.toContain("not answering");
  });

  it("leaves another route alone", async () => {
    const { res, state } = fakeResponse();

    expect(await handleActivityStateRequest(
      fakeRequest("GET", CREDENTIAL),
      res,
      "/clutch/v1/health",
      TOKEN,
      () => ({ approvals: [], runs: [] }),
    )).toBe(false);
    expect(state.status).toBe(0);
  });
});
