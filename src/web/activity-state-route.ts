/**
 * The host's own answer about what the engines are doing.
 *
 * The push relay is the path that reaches a suspended phone:  ActivityKit
 * updates arrive over APNs, and nothing else wakes a suspended app.  This
 * route is the other half — the path a running phone takes, asking the
 * host what the host knows, over the same authenticated sidecar channel
 * the chat and the session calls use.
 *
 * The body is the shape the Live Activity shows, and it is built by the
 * same builder the push uses, so the redaction holds in one place:  the
 * counts, up to three thread titles, their status and a timestamp, and
 * never a tool name, a reason, a command or a path.
 *
 * The timestamp is on Apple's reference-date scale (seconds since
 * 2001-01-01), the scale the pushed content-state carries as well, so one
 * number means the same moment in both places.  The phone reads it with a
 * decoding strategy that says so.
 */
import { timingSafeEqual } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";

import { buildActivityContentState, type ActivitySnapshot } from "./activityPushRelay.ts";

/** The route the phone reads the host's activity state on. */
export const ACTIVITY_STATE_PATH = "/clutch/v1/activity";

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

/**
 * The host's current activity state, for a phone that is running.
 *
 * The route answers with the shape the Live Activity's pushed
 * content-state carries, and it reads the host's own knowledge of the
 * work, so it answers whether or not the push relay is armed:  a host
 * without an APNs key still knows what its engines are doing.
 *
 * A refused request is refused without saying why, the same way the
 * registrations are refused.
 */
export async function handleActivityStateRequest(
  req: IncomingMessage,
  res: ServerResponse,
  pathname: string,
  token: string,
  snapshot: () => ActivitySnapshot | Promise<ActivitySnapshot>,
  now: () => number = Date.now,
): Promise<boolean> {
  if (pathname !== ACTIVITY_STATE_PATH) return false;
  if (!bearerOk(req.headers.authorization, token)) {
    respond(res, 401, { error: "unauthorized" });
    return true;
  }
  if (req.method !== "GET") {
    respond(res, 405, { error: "use GET" });
    return true;
  }
  let state: ActivitySnapshot;
  try {
    state = await snapshot();
  } catch {
    respond(res, 503, { error: "the activity state could not be read" });
    return true;
  }
  // The builder writes the timestamp on Apple's reference-date scale, the
  // scale the pushed content-state carries too, so the phone reads the
  // same moment from either answer.
  const contentState = buildActivityContentState(state.approvals, state.runs, Math.floor(now() / 1000));
  respond(res, 200, contentState);
  return true;
}
