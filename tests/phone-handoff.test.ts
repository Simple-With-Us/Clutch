import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { Readable } from "node:stream";
import { fileURLToPath } from "node:url";
import type { IncomingMessage, ServerResponse } from "node:http";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import {
  PHONE_HANDOFF_MAX_AGE_MS,
  PHONE_HANDOFF_PATH,
  PHONE_SEEN_WINDOW_MS,
  PhoneHandoffStore,
  handlePhoneHandoffRequest,
  isHandoffFresh,
  isPhoneReachable,
  parseAck,
  parsePayload,
} from "../src/web/phone-handoff-route.ts";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

const read = (relative: string): string => readFileSync(join(ROOT, relative), "utf8");

/** One conversation, in the shape the apps send it. */
const payload = {
  hostOrigin: "https://host.example:3180",
  engine: "mcode",
  sessionId: "s-1",
  title: "Refactor the parser",
  createdAt: "2026-12-11T14:06:32Z",
};

/** A request the route can read. */
function fakeRequest(method: string, body?: unknown): IncomingMessage {
  const chunk = Buffer.from(body === undefined ? "" : JSON.stringify(body));
  const stream = Readable.from([chunk]) as unknown as IncomingMessage;
  (stream as { method?: string }).method = method;
  (stream as { headers?: Record<string, string> }).headers = { authorization: "Bearer chat-token" };
  return stream;
}

/** A response the route can answer. */
function fakeResponse(): { res: ServerResponse; state: { status?: number; body?: string } } {
  const state: { status?: number; body?: string } = {};
  const res = {
    writeHead(status: number) {
      state.status = status;
      return res;
    },
    end(body?: string) {
      state.body = body;
      return res;
    },
  };
  return { res: res as unknown as ServerResponse, state };
}

describe("the host handoff shelf", () => {
  let folder: string;
  let file: string;

  beforeEach(() => {
    folder = mkdtempSync(join(tmpdir(), "clutch-handoff-"));
    file = join(folder, "phone-handoff.json");
  });

  afterEach(() => {
    rmSync(folder, { recursive: true, force: true });
  });

  it("keeps one conversation and hands it over once it is acknowledged", () => {
    const store = new PhoneHandoffStore(file, () => Date.parse(payload.createdAt) + 60_000);
    const { id } = store.put(payload);
    expect(store.read().pending?.sessionId).toBe("s-1");
    // A look shows the handoff and leaves it on the shelf.
    expect(store.peek()?.payload.sessionId).toBe("s-1");
    expect(store.read().pending?.sessionId).toBe("s-1");
    // The acknowledgement, naming the handoff, is what takes it off.
    expect(store.acknowledge("some-other-handoff")).toBe(false);
    expect(store.read().pending?.sessionId).toBe("s-1");
    expect(store.acknowledge(id)).toBe(true);
    expect(store.read().pending).toBeNull();
    expect(store.peek()).toBeNull();
  });

  it("drops a handoff that has waited past its bounded age", () => {
    let now = Date.parse(payload.createdAt);
    const store = new PhoneHandoffStore(file, () => now);
    store.put(payload);
    now += PHONE_HANDOFF_MAX_AGE_MS + 1;
    expect(store.peek()).toBeNull();
    expect(store.read().pending).toBeNull();
  });

  it("calls a handoff fresh only inside its bounded age", () => {
    const made = Date.parse(payload.createdAt);
    expect(isHandoffFresh(payload, made)).toBe(true);
    expect(isHandoffFresh(payload, made + PHONE_HANDOFF_MAX_AGE_MS - 1)).toBe(true);
    expect(isHandoffFresh(payload, made + PHONE_HANDOFF_MAX_AGE_MS)).toBe(false);
    expect(isHandoffFresh(payload, made - 1)).toBe(false);
  });

  it("keeps the newest conversation, not a queue of them", () => {
    const store = new PhoneHandoffStore(file, () => Date.parse(payload.createdAt) + 60_000);
    store.put(payload);
    store.put({ ...payload, sessionId: "s-2" });
    expect(store.read().pending?.sessionId).toBe("s-2");
  });

  it("remembers that the phone has been here", () => {
    let now = 1_700_000_000_000;
    const store = new PhoneHandoffStore(file, () => now);
    store.peek();
    expect(store.read().phoneSeenAt).toBe(now);
    now += 30_000;
    expect(store.read().phoneSeenAt).toBe(1_700_000_000_000);
  });

  it("calls a phone reachable only while it has been heard from", () => {
    const now = 1_700_000_000_000;
    expect(isPhoneReachable(null, now)).toBe(false);
    expect(isPhoneReachable(now - 1_000, now)).toBe(true);
    expect(isPhoneReachable(now - PHONE_SEEN_WINDOW_MS + 1, now)).toBe(true);
    expect(isPhoneReachable(now - PHONE_SEEN_WINDOW_MS, now)).toBe(false);
  });

  it("refuses a handoff that does not name a thread", () => {
    expect(parsePayload(payload, "2026-12-11T14:06:32Z")).not.toBeNull();
    expect(parsePayload({ ...payload, sessionId: "" }, "2026-12-11T14:06:32Z")).toBeNull();
    expect(parsePayload({ ...payload, engine: "" }, "2026-12-11T14:06:32Z")).toBeNull();
    expect(parsePayload({ ...payload, hostOrigin: "" }, "2026-12-11T14:06:32Z")).toBeNull();
    expect(parsePayload(null, "2026-12-11T14:06:32Z")).toBeNull();
  });

  it("refuses a handoff carrying fields or kinds of its own", () => {
    expect(parsePayload({ ...payload, extra: "field" }, "2026-12-11T14:06:32Z")).toBeNull();
    expect(parsePayload({ ...payload, sessionId: 42 }, "2026-12-11T14:06:32Z")).toBeNull();
    expect(parsePayload({ ...payload, title: 42 }, "2026-12-11T14:06:32Z")).toBeNull();
    expect(parseAck({ pendingId: "handoff-1" })).toBe("handoff-1");
    expect(parseAck({ pendingId: "" })).toBeNull();
    expect(parseAck({ pendingId: "handoff-1", extra: true })).toBeNull();
    expect(parseAck(null)).toBeNull();
  });

  it("refuses a handoff the schema rejects, over the route", async () => {
    const store = new PhoneHandoffStore(file);
    const { res, state } = fakeResponse();
    const handled = await handlePhoneHandoffRequest(
      fakeRequest("POST", { ...payload, sessionId: 42 }),
      res,
      PHONE_HANDOFF_PATH,
      "chat-token",
      store,
    );
    expect(handled).toBe(true);
    expect(state.status).toBe(400);
    expect(store.read().pending).toBeNull();
  });

  it("answers a handoff and says the phone has not been heard from", async () => {
    const store = new PhoneHandoffStore(file);
    const { res, state } = fakeResponse();
    const handled = await handlePhoneHandoffRequest(
      fakeRequest("POST", payload),
      res,
      PHONE_HANDOFF_PATH,
      "chat-token",
      store,
    );
    expect(handled).toBe(true);
    expect(state.status).toBe(200);
    const body = JSON.parse(state.body ?? "{}");
    expect(body.ok).toBe(true);
    expect(body.phoneReachable).toBe(false);
    expect(store.read().pending?.sessionId).toBe("s-1");
  });

  it("shows the conversation to the phone that asks, and keeps it until the phone confirms", async () => {
    const store = new PhoneHandoffStore(file, () => Date.parse(payload.createdAt) + 60_000);
    store.put(payload);
    const { res, state } = fakeResponse();
    const handled = await handlePhoneHandoffRequest(
      fakeRequest("GET"),
      res,
      PHONE_HANDOFF_PATH,
      "chat-token",
      store,
    );
    expect(handled).toBe(true);
    expect(state.status).toBe(200);
    const shown = JSON.parse(state.body ?? "{}");
    expect(shown.payload.sessionId).toBe("s-1");
    expect(shown.pendingId).toEqual(expect.any(String));
    // The look alone takes nothing off the shelf.
    expect(store.read().pending?.sessionId).toBe("s-1");

    const ack = fakeResponse();
    const ackHandled = await handlePhoneHandoffRequest(
      fakeRequest("DELETE", { pendingId: shown.pendingId }),
      ack.res,
      PHONE_HANDOFF_PATH,
      "chat-token",
      store,
    );
    expect(ackHandled).toBe(true);
    expect(ack.state.status).toBe(200);
    expect(JSON.parse(ack.state.body ?? "{}").cleared).toBe(true);
    expect(store.read().pending).toBeNull();
  });

  it("refuses a request without the credential", async () => {
    const store = new PhoneHandoffStore(file);
    const { res, state } = fakeResponse();
    const request = fakeRequest("GET");
    (request as { headers?: Record<string, string> }).headers = { authorization: "Bearer wrong" };
    const handled = await handlePhoneHandoffRequest(request, res, PHONE_HANDOFF_PATH, "chat-token", store);
    expect(handled).toBe(true);
    expect(state.status).toBe(401);
  });

  it("is not the answer to another route", async () => {
    const store = new PhoneHandoffStore(file);
    const { res } = fakeResponse();
    expect(await handlePhoneHandoffRequest(fakeRequest("GET"), res, "/clutch/v1/activity", "chat-token", store)).toBe(false);
  });
});

describe("the handoff contract between the host and the apps", () => {
  const route = read("src/web/phone-handoff-route.ts");
  const bridge = read("src/web/chat-bridge.ts");
  const model = read("ios/App/Services/PhoneHandoff.swift");
  const client = read("ios/App/Services/PhoneHandoffClient.swift");
  const thread = read("ios/App/Views/SessionThreadView.swift");
  const mac = read("ios/Mac/ChatViewMac.swift");
  const controller = read("ios/App/Services/ClutchActivityController.swift");

  it("carries the conversation on one route", () => {
    expect(route).toContain('"/clutch/v1/handoff"');
    expect(client).toContain('"/clutch/v1/handoff"');
    expect(bridge).toContain("handlePhoneHandoffRequest");
  });

  it("names the thread the same way on both sides", () => {
    for (const field of ["hostOrigin", "engine", "sessionId"]) {
      expect(route).toContain(field);
      expect(model).toContain(field);
    }
  });

  it("carries the host by its origin and not by a host id", () => {
    // The host id is minted per device, so the origin is the one name
    // both devices agree on, and no host id crosses the wire.
    expect(model).not.toMatch(/var hostId/);
    expect(model).toContain("hostOrigin");
  });

  it("opens the thread through the deep link the app already reads", () => {
    expect(model).toContain("ThreadLink.url");
    expect(controller).toContain("ThreadLinkRouter.shared.request");
  });

  it("offers the handoff on the phone and on the Mac", () => {
    expect(thread).toContain("PhoneHandoffClient.send");
    expect(mac).toContain("PhoneHandoffClient.send");
    expect(thread).toContain("Send To Phone");
    expect(mac).toContain("Send To Phone");
  });

  it("fails visibly, through the shared banner, on both sides", () => {
    expect(thread).toContain("ClutchErrorBanner(state: handoff)");
    expect(mac).toContain("ClutchErrorBanner(state: banner)");
    expect(thread).toContain("PhoneHandoffClient.failureMessage(error)");
    expect(mac).toContain("PhoneHandoffClient.failureMessage(error)");
  });

  it("takes the handoff off the host on the phone", () => {
    expect(controller).toContain("PhoneHandoffClient.pending");
  });
});
