/**
 * The host's handoff shelf:  a conversation handed to another device.
 *
 * H4 asks for the conversation on screen to go to the phone.  The phone is
 * a second client of this host, and the sidecar is the only always-on
 * channel the two of them share, so the host keeps the handoff and the
 * phone takes it on its next foreground poll.
 *
 * The payload names the host by its origin and not by its host id.  A host
 * id is minted by the device that paired the host, so the same host wears
 * a different id on the Mac and on the phone, and the origin is the one
 * name both devices agree on.  The phone resolves the origin to the host
 * it has paired itself, and opens the thread through the deep link the
 * app already reads.
 *
 * The host remembers when the phone last asked, so the sender can be told
 * the truth:  a handoff the host took but the phone has not picked up has
 * not reached the phone yet.
 *
 * Taking a handoff is two steps, not one.  The phone's GET only looks at
 * the shelf:  the handoff stays there until the phone says, by the id the
 * GET handed it, that it has routed the thread.  A lost answer, a decode
 * failure or a handoff for a host this phone has not paired therefore
 * loses nothing, and the shelf is not emptied by a look.
 *
 * A handoff is a gesture, not a message in a queue.  One left on the
 * shelf for longer than the bounded age below is dropped the next time
 * the phone looks, so a thread handed off yesterday never reopens,
 * unasked, the next time the phone comes to the foreground.
 */
import { randomUUID, timingSafeEqual } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import type { IncomingMessage, ServerResponse } from "node:http";
import { z } from "zod";

/** The route the handoffs travel on. */
export const PHONE_HANDOFF_PATH = "/clutch/v1/handoff";

/**
 * How long a phone counts as reachable after it last asked.
 *
 * The phone polls the host every fifteen seconds while it is in the
 * foreground, so a phone that has been quiet for longer than this is not
 * running, and the handoff is still waiting on the shelf.
 */
export const PHONE_SEEN_WINDOW_MS = 90_000;

/**
 * How long a handoff may wait on the shelf before it is stale.
 *
 * A handoff is made to be picked up:  the sender has the phone in reach,
 * and the phone polls while it is in the foreground.  An hour covers a
 * phone picked up late;  anything older is a thread the owner no longer
 * means to open, and the shelf drops it rather than springing it on the
 * phone's next foreground.
 */
export const PHONE_HANDOFF_MAX_AGE_MS = 60 * 60_000;

/** One conversation, named so another device can open it. */
export interface PhoneHandoffPayload {
  /** `scheme://host[:port]` of the host that owns the thread. */
  hostOrigin: string;
  /** The engine the thread runs on:  every engine numbers its own sessions. */
  engine: string;
  /** The thread's session id, on that host and that engine. */
  sessionId: string;
  /** The thread's title, when it has one. */
  title?: string;
  /** When the handoff was made, in ISO 8601. */
  createdAt: string;
}

/** What the host keeps on the shelf. */
interface PhoneHandoffFile {
  version: number;
  pending: PhoneHandoffPayload | null;
  pendingId: string | null;
  phoneSeenAt: number | null;
}

/**
 * The shape a handoff payload must carry, and nothing else.
 *
 * A handoff names a thread, so the three fields that name it are the ones
 * that have to be there:  the host it lives on, the engine that numbered
 * it and the session id itself.  The schema is strict, so a payload with
 * fields of its own, or fields of the wrong kind, is refused whole rather
 * than trimmed into something the sender never sent.
 */
const PhoneHandoffPayloadSchema = z.strictObject({
  hostOrigin: z.string().trim().min(1),
  engine: z.string().trim().min(1),
  sessionId: z.string().trim().min(1),
  title: z.string().optional(),
  createdAt: z.string().optional(),
});

/** The shape an acknowledgement must carry:  the id of the one handoff. */
const PhoneHandoffAckSchema = z.strictObject({
  pendingId: z.string().trim().min(1),
});

/** Whether the request carries the sidecar's Bearer token. */
function bearerOk(authorization: string | undefined, token: string): boolean {
  const match = /^Bearer (.+)$/.exec((authorization ?? "").trim());
  if (!match || !match[1]) return false;
  const supplied = Buffer.from(match[1]);
  const expected = Buffer.from(token);
  return expected.length > 0 && supplied.length === expected.length && timingSafeEqual(supplied, expected);
}

/** Answer with one JSON body. */
function respond(res: ServerResponse, status: number, body: unknown): void {
  res.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" }).end(JSON.stringify(body));
}

/** Read a JSON body, up to a size a handoff never reaches. */
function readJsonBody(req: IncomingMessage, limitBytes = 65_536): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let size = 0;
    req.on("data", (chunk: Buffer) => {
      size += chunk.length;
      if (size > limitBytes) {
        reject(new Error("body too large"));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")));
      } catch {
        reject(new Error("invalid JSON"));
      }
    });
    req.on("error", reject);
  });
}

/**
 * The payload a request carries, when it carries one.
 *
 * The value is validated against the strict schema first, and only the
 * parsed value is used:  the title counts only when it says something,
 * and a handoff that does not date itself is dated by the host that
 * takes it.
 */
export function parsePayload(value: unknown, fallbackCreatedAt: string): PhoneHandoffPayload | null {
  const parsed = PhoneHandoffPayloadSchema.safeParse(value);
  if (!parsed.success) return null;
  const record = parsed.data;
  const title = typeof record.title === "string" && record.title.trim() ? record.title.trim() : undefined;
  const createdAt = typeof record.createdAt === "string" && record.createdAt.trim() ? record.createdAt.trim() : fallbackCreatedAt;
  const payload: PhoneHandoffPayload = {
    hostOrigin: record.hostOrigin.trim(),
    engine: record.engine.trim(),
    sessionId: record.sessionId.trim(),
    createdAt,
  };
  if (title !== undefined) payload.title = title;
  return payload;
}

/** The id an acknowledgement names, when it names one. */
export function parseAck(value: unknown): string | null {
  const parsed = PhoneHandoffAckSchema.safeParse(value);
  return parsed.success ? parsed.data.pendingId.trim() : null;
}

/**
 * Whether a handoff is still fresh enough to hand over.
 *
 * A handoff dated in the future is not fresh either:  its age is not a
 * number the shelf can trust.
 */
export function isHandoffFresh(payload: PhoneHandoffPayload, now: number): boolean {
  const age = now - Date.parse(payload.createdAt);
  return Number.isFinite(age) && age >= 0 && age < PHONE_HANDOFF_MAX_AGE_MS;
}

/**
 * Whether the phone has been heard from lately.
 *
 * The phone asks the host on its foreground poll, so a phone that has not
 * asked within the window is not running, and a handoff left for it has
 * not reached it.
 */
export function isPhoneReachable(phoneSeenAt: number | null, now: number): boolean {
  if (phoneSeenAt === null) return false;
  const age = now - phoneSeenAt;
  return age >= 0 && age < PHONE_SEEN_WINDOW_MS;
}

/**
 * The shelf the handoffs wait on.
 *
 * It is one conversation deep:  the newest handoff is the one the phone
 * opens, and an older one is not worth a shelf of its own.
 */
export class PhoneHandoffStore {
  constructor(
    private readonly file: string,
    private readonly now: () => number = Date.now,
  ) {}

  /** The handoff on the shelf and the last time the phone asked. */
  read(): { pending: PhoneHandoffPayload | null; phoneSeenAt: number | null } {
    const record = this.readRecord();
    return { pending: record.pending, phoneSeenAt: record.phoneSeenAt };
  }

  /** Puts one handoff on the shelf, replacing the one before it. */
  put(payload: PhoneHandoffPayload): { id: string; phoneSeenAt: number | null } {
    const id = randomUUID();
    const seen = this.read().phoneSeenAt;
    this.write({ version: 1, pending: payload, pendingId: id, phoneSeenAt: seen });
    return { id, phoneSeenAt: seen };
  }

  /**
   * Shows the phone the handoff on the shelf, without taking it off.
   *
   * The look itself says the phone has been here.  A handoff past its
   * bounded age is dropped here and never shown, so the shelf does not
   * keep what it would not hand over.
   */
  peek(): { payload: PhoneHandoffPayload; pendingId: string; phoneSeenAt: number } | null {
    const record = this.readRecord();
    const now = this.now();
    const fresh = record.pending !== null && record.pendingId !== null && isHandoffFresh(record.pending, now);
    const pending = fresh ? record.pending : null;
    const pendingId = fresh ? record.pendingId : null;
    this.write({ version: 1, pending, pendingId, phoneSeenAt: now });
    if (pending === null || pendingId === null) return null;
    return { payload: pending, pendingId, phoneSeenAt: now };
  }

  /**
   * Takes the named handoff off the shelf, once the phone has it.
   *
   * Only the id the shelf handed out takes anything off:  an
   * acknowledgement for a handoff that has already been replaced names
   * nothing on the shelf, and the newer handoff stays.
   */
  acknowledge(pendingId: string): boolean {
    const record = this.readRecord();
    if (record.pending === null || record.pendingId !== pendingId) return false;
    this.write({ version: 1, pending: null, pendingId: null, phoneSeenAt: record.phoneSeenAt });
    return true;
  }

  /** The whole shelf, as the file keeps it. */
  private readRecord(): PhoneHandoffFile {
    let raw: string;
    try {
      raw = readFileSync(this.file, "utf8");
    } catch {
      return { version: 1, pending: null, pendingId: null, phoneSeenAt: null };
    }
    let parsed: unknown;
    try {
      parsed = JSON.parse(raw);
    } catch {
      return { version: 1, pending: null, pendingId: null, phoneSeenAt: null };
    }
    const record = parsed as Partial<PhoneHandoffFile> | null;
    const pending = parsePayload(record?.pending, new Date(this.now()).toISOString());
    const pendingId = pending !== null && typeof record?.pendingId === "string" ? record.pendingId : null;
    const phoneSeenAt = typeof record?.phoneSeenAt === "number" ? record.phoneSeenAt : null;
    return { version: 1, pending, pendingId, phoneSeenAt };
  }

  /** Write the shelf out, atomically and owner-only. */
  private write(record: PhoneHandoffFile): void {
    const body = `${JSON.stringify(record, null, 2)}\n`;
    mkdirSync(dirname(this.file), { recursive: true, mode: 0o700 });
    const tmp = `${this.file}.${process.pid}.${randomUUID()}`;
    writeFileSync(tmp, body, { mode: 0o600 });
    try {
      renameSync(tmp, this.file);
    } catch {
      try {
        unlinkSync(tmp);
      } catch {
        /* the temporary file is already gone */
      }
      throw new Error("the handoff file could not be written");
    }
  }
}

/**
 * The handoff route.
 *
 * A POST leaves a conversation for the phone, and the answer says whether
 * the phone has been heard from, so the sender can report a handoff that
 * has not reached the phone instead of passing for one that has.  A GET
 * is the phone looking at the shelf:  it names the handoff by its id and
 * leaves it there.  A DELETE carrying that id is the phone saying it has
 * routed the thread, and only then does the handoff come off the shelf.
 */
export async function handlePhoneHandoffRequest(
  req: IncomingMessage,
  res: ServerResponse,
  pathname: string,
  token: string,
  store: PhoneHandoffStore,
  now: () => number = Date.now,
): Promise<boolean> {
  if (pathname !== PHONE_HANDOFF_PATH) return false;
  if (!bearerOk(req.headers.authorization, token)) {
    respond(res, 401, { error: "unauthorized" });
    return true;
  }
  if (req.method === "POST") {
    let body: unknown;
    try {
      body = await readJsonBody(req);
    } catch {
      respond(res, 400, { error: "invalid JSON body" });
      return true;
    }
    const payload = parsePayload(body, new Date(now()).toISOString());
    if (!payload) {
      respond(res, 400, { error: "a handoff needs a host origin, an engine and a session" });
      return true;
    }
    const stored = store.put(payload);
    respond(res, 200, {
      ok: true,
      id: stored.id,
      phoneSeenAt: stored.phoneSeenAt,
      phoneReachable: isPhoneReachable(stored.phoneSeenAt, now()),
    });
    return true;
  }
  if (req.method === "GET") {
    const peeked = store.peek();
    respond(res, 200, {
      payload: peeked?.payload ?? null,
      pendingId: peeked?.pendingId ?? null,
      phoneSeenAt: peeked?.phoneSeenAt ?? store.read().phoneSeenAt,
    });
    return true;
  }
  if (req.method === "DELETE") {
    let body: unknown;
    try {
      body = await readJsonBody(req);
    } catch {
      respond(res, 400, { error: "invalid JSON body" });
      return true;
    }
    const pendingId = parseAck(body);
    if (!pendingId) {
      respond(res, 400, { error: "an acknowledgement needs the handoff id" });
      return true;
    }
    respond(res, 200, { ok: true, cleared: store.acknowledge(pendingId) });
    return true;
  }
  respond(res, 405, { error: "use GET, POST or DELETE" });
  return true;
}
