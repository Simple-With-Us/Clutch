#!/usr/bin/env node
/**
 * Minimal App Store Connect API client. No dependencies beyond Node's
 * built-in crypto (ES256 JWT signing) and fetch (Node 18+).
 *
 * Auth: resolves credentials from the first source that is present
 * (never prints values):
 *   1. APPLE_API_KEY_ID / APPLE_API_ISSUER_ID / APPLE_API_KEY_P8_BASE64
 *      (hosted ios-ship / Infisical; p8 is base64, decoded to a 0600 temp
 *      file and removed on exit)
 *   2. ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_P8 in the environment
 *
 * A caller-supplied file is NOT a credential source (AFC-459, Kody rule 42):
 * the private key comes from complete Infisical-synced environment tuples.
 * The shell layer that owns the credential writes a staging key
 * file for the Apple tools and hands the key over in the environment, so
 * ASC_KEY_PATH never reaches this client as a path to read.
 *
 * Usage:
 *   node asc-api.mjs GET /v1/apps
 *   node asc-api.mjs GET "/v1/apps?filter[bundleId]=trade.socratic.app"
 *   node asc-api.mjs PATCH /v1/betaAppReviewDetails/<id> '{"data":{...}}'
 *   node asc-api.mjs latest-build-seq <bundleId> <prefix> [platform] [appleId]
 *   node asc-api.mjs latest-marketing-patch <bundleId> <prefix> [platform] [appleId]
 *   node asc-api.mjs build-floor <bundleId> <version> [platform] [appleId]
 *   node asc-api.mjs plan-release-build <bundleId> [pairedBundleId] [floor...] --merge-stamp <S> [--apple-id <id>]
 *   node asc-api.mjs platform-max-build <bundleId> [platform] [appleId]
 *
 * The version-numbering rules live in ./version-plan.mjs (pure, no I/O); this
 * client only fetches the App Store Connect state they need.
 *
 * Prints the raw JSON response to stdout. Caller is responsible for not
 * echoing anything secret-shaped from the response (ASC responses don't
 * carry credentials, only app metadata, so this is safe to print as-is).
 */
import { readFileSync, writeFileSync, mkdtempSync, rmSync, chmodSync, realpathSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { createHash, createSign } from "node:crypto";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { normalizePrivateKey } from "./asc-key.mjs";
import { nextSharedBuild } from "./shared-build.mjs";
import {
  buildFloor,
  isDriftTrain,
  nextMarketingPatch
} from "./version-plan.mjs";
import {
  profileAppGroups,
  carriesGroup,
  WILDCARD_GROUP
} from "./mobileprovision.mjs";

function base64url(input) {
  return Buffer.from(input).toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

// ---------------------------------------------------------------------------
// CREDENTIAL RESOLUTION
// ---------------------------------------------------------------------------
// WHY THIS READS THE ENVIRONMENT, NOT A FILE (fixed 2026-10-02, AFC-359):
// .github/workflows/ios-ship.yml runs on a GitHub-hosted macos-latest runner,
// which has no home-directory secrets folder at all.  The credential reaches that
// runner as THREE ENVIRONMENT VARIABLES -- APPLE_API_KEY_ID,
// APPLE_API_ISSUER_ID and APPLE_API_KEY_P8_BASE64 -- exported into $GITHUB_ENV
// by .github/actions/infisical-secrets.  Reading only the file meant the key
// material could be present and correct while the client still refused to
// authenticate, and because asc_latest_seq() in ship-testflight.sh discarded
// this script's stderr, the resulting rc=2 was undiagnosable from the run log.
//
// APPLE_API_KEY_P8_BASE64 is base64, so it is decoded into a 0600 file inside a
// 0700 temp directory and unlinked on exit.  Values are never printed; only the
// source and the key-id LENGTH are logged.
//
// A PATH ON DISK IS NOT A CREDENTIAL SOURCE (AFC-459, Kody rule 42):  the
// private key comes from a complete Infisical-synced environment tuple.
// A named ASC_KEY_PATH is ignored wherever it appears, so a
// stale or foreign path in an operator's shell can never decide which key
// signs a request.  The shell layer that owns the credential writes a staging
// copy for altool and Xcode and hands the key over in the environment, so
// ASC_KEY_PATH never reaches this client as a path to read.
const TEMP_KEY_DIRS = [];

function cleanupTempKeys() {
  while (TEMP_KEY_DIRS.length) {
    const dir = TEMP_KEY_DIRS.pop();
    try { rmSync(dir, { recursive: true, force: true }); } catch { /* best effort */ }
  }
}
process.on("exit", cleanupTempKeys);

// Accepts either a raw PEM (some callers store the .p8 body verbatim) or the
// base64 encoding GitHub Actions + Infisical use. Returns null when the input
// cannot be turned into a PEM, so the caller can fail with a real reason.
function decodeP8(b64) {
  const cleaned = String(b64 || "").trim();
  if (!cleaned) return null;
  if (cleaned.includes("-----BEGIN ")) return cleaned.endsWith("\n") ? cleaned : `${cleaned}\n`;
  let pem;
  try {
    pem = Buffer.from(cleaned, "base64").toString("utf8");
  } catch {
    return null;
  }
  return pem.includes("-----BEGIN ") ? pem : null;
}

function materializeP8(pem) {
  const dir = mkdtempSync(join(tmpdir(), "asc-key-"));
  try { chmodSync(dir, 0o700); } catch { /* best effort */ }
  const p = join(dir, "AuthKey.p8");
  writeFileSync(p, pem, { mode: 0o600 });
  TEMP_KEY_DIRS.push(dir);
  return p;
}

// Returns { keyId, issuerId, privateKeyPem, source } or { error } or { error: null }.
//
// The order is the rule:  the environment beats the network, and a file is not
// a source at all.  A path on disk is not an approved secret source, so
// ASC_KEY_PATH is never read here;  the shell layer that owns the credential
// writes a staging copy for the Apple tools and hands the key over in the
// environment as ASC_KEY_P8.
//
// Every environment-sourced PEM is parsed before it is accepted:  a truncated
// key, an armored block and a mangled export all carry the envelope and still
// fail to parse, and an unparsable key that reaches the signer comes back as a
// raw stack trace instead of a credential error.  normalizePrivateKey lives in
// asc-key.mjs, which the shell layer uses as well, so both sides of the
// handoff accept exactly the same keys.
function resolveCredential() {
  const envKeyId = String(process.env.ASC_KEY_ID || "").trim();
  const envIssuer = String(process.env.ASC_ISSUER_ID || "").trim();
  const envKeyPem = String(process.env.ASC_KEY_P8 || "").trim();

  // 1) The APPLE_API_* trio the ship workflow exports from Infisical.  The
  //    key itself is in the environment, so it wins over every other source.
  const keyId = String(process.env.APPLE_API_KEY_ID || "").trim();
  const issuerId = String(process.env.APPLE_API_ISSUER_ID || "").trim();
  if (keyId && issuerId && process.env.APPLE_API_KEY_P8_BASE64) {
    if (!/^[A-Za-z0-9]+$/.test(keyId)) return { error: "APPLE_API_KEY_ID must contain only letters and digits" };
    const pem = normalizePrivateKey(decodeP8(process.env.APPLE_API_KEY_P8_BASE64));
    if (!pem) return { error: "APPLE_API_KEY_P8_BASE64 is set but did not decode to a PEM private key" };
    materializeP8(pem);
    return { keyId, issuerId, privateKeyPem: pem, source: "APPLE_API_* environment (base64 p8)" };
  }

  // 2) The complete plain tuple the owning shell passes to this client.
  if (envKeyId && envIssuer && envKeyPem) {
    if (!/^[A-Za-z0-9]+$/.test(envKeyId)) return { error: "ASC_KEY_ID must contain only letters and digits" };
    const pem = normalizePrivateKey(envKeyPem);
    if (!pem) return { error: "ASC_KEY_P8 is set but is not a PEM private key" };
    return { keyId: envKeyId, issuerId: envIssuer, privateKeyPem: pem, source: "ASC_KEY_P8 environment" };
  }

  // Partial tuples never borrow a key or issuer from another source.
  return { error: null };
}

function signJwt({ keyId, issuerId, privateKeyPem }) {
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: "ES256", kid: keyId, typ: "JWT" };
  const payload = { iss: issuerId, iat: now, exp: now + 1190, aud: "appstoreconnect-v1" };
  const signingInput = `${base64url(JSON.stringify(header))}.${base64url(JSON.stringify(payload))}`;
  const signer = createSign("SHA256");
  signer.update(signingInput);
  signer.end();
  // ASC requires the JOSE (r||s) signature encoding, not DER.
  const signature = signer.sign({ key: privateKeyPem, dsaEncoding: "ieee-p1363" });
  const encodedSig = signature.toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  return `${signingInput}.${encodedSig}`;
}

// ---------------------------------------------------------------------------
// TestFlight "What to Test" (betaBuildLocalizations.whatsNew)
// ---------------------------------------------------------------------------
// Every build of every fleet app shipped with this EMPTY (24 builds checked
// 2026-08-13; `GET /v1/builds/<id>/betaBuildLocalizations` returns `data: []`,
// i.e. the en-US row is ABSENT, not blank -- so this must CREATE, not only
// PATCH). /Users/jay/apps/FLEET-PROTOCOL.md "App Versioning & TestFlight Build
// Policy" defines a mandatory template that nothing implemented.
//
// PUBLISHING SAFETY. This is the only step in the ship pipeline that writes
// owner-facing copy every TestFlight tester reads, generated from commit
// subjects nobody reviewed. So it is OPT-IN:
//   IOS_TF_RELEASE_NOTES=1      upload the rendered notes to App Store Connect
//   IOS_TF_RELEASE_NOTES=0      disabled entirely (render nothing)
//   unset / anything else       DRY RENDER: print the exact body, write nothing
// The default is the dry render, so the owner can read the real output of real
// ships before a single character reaches a tester. Flipping it to 1 is the
// owner's call, not an agent's.
//
// A hard deny-list assertion runs on the FULLY RENDERED body: if any internal
// agent name survives, the upload is skipped entirely rather than publishing a
// violation (FLEET-PROTOCOL forbids agent names in release notes). Offending
// bullets are dropped whole -- never word-deleted in place, which yields
// mangled copy like "Fix:  lane".
const AGENT_NAMES = "grok|claude|monet|codex|antigravity|cursor|kimi|fable|gemini|deepseek|opus|sonnet|haiku";
// Bracketed agent markers, stripped ANYWHERE in the subject -- not only at
// position 0. The fleet's actual convention puts the tag at the END, e.g.
// "fix(ios): set App Category to Finance (#1030) [AG] (#1264)". Measured
// 2026-08-13: Congress.Trade has 48 subjects carrying a NON-leading [AG] and
// ZERO leading ones (Socratic.Trade: 2 and 2). An earlier version of this file
// stripped only /^\[[A-Za-z]+\]/ and left "AG" out of the deny-list below on
// the stated assumption that the strip covered it. It did not: every one of
// those 48 subjects would have published "[AG]" straight to TestFlight, which
// FLEET-PROTOCOL's STRICT no-agent-names rule names explicitly.
const AGENT_MARKER = new RegExp(`\\[\\s*(?:ag|${AGENT_NAMES})\\s*\\]`, "gi");
// Bare "AG" stays OUT of the word-boundary deny-list -- as a naked token it
// fires on ordinary English and on tickers. The bracketed form is unambiguous,
// so the final rendered-body assertion tests for that form specifically.
const AGENT_NAME_DENY = new RegExp(`(?:\\b(?:${AGENT_NAMES})\\b|\\[\\s*ag\\s*\\])`, "i");

function centralTimestamp(now = new Date()) {
  // Owner-facing TestFlight copy uses the owner's America/Chicago clock, 12-hour
  // h:mm AM/PM with one ordinary space, and no timezone abbreviation.  Intl may
  // use ASCII space, NBSP or narrow NBSP before the meridiem; normalize all three.
  const d = new Intl.DateTimeFormat("en-US", {
    timeZone: "America/Chicago",
    weekday: "short", month: "short", day: "numeric", year: "numeric"
  }).format(now);
  const t = new Intl.DateTimeFormat("en-US", {
    timeZone: "America/Chicago",
    hour: "numeric", minute: "2-digit", hour12: true
  }).format(now).replace(/[ \u00a0\u202f]*([AP])M$/i, (_m, x) => ` ${x.toUpperCase()}M`);
  return `${d} at ${t}`;
}

function gitSubjects(repoRoot, prevSha) {
  // Returns { subjects, note }. Never throws: notes must not fail a ship.
  const run = (args) => execFileSync("git", ["-C", repoRoot, ...args], {
    encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 30000
  }).trim();
  try {
    if (prevSha) {
      let reachable = true;
      try { run(["merge-base", "--is-ancestor", prevSha, "HEAD"]); }
      catch { reachable = false; }
      if (!reachable) {
        // Shallow clone, force-push, or a squash-merge orphan. One deepen attempt.
        try { run(["fetch", "--deepen=200"]); } catch { /* offline is fine */ }
        try { run(["merge-base", "--is-ancestor", prevSha, "HEAD"]); reachable = true; }
        catch { reachable = false; }
      }
      if (reachable) {
        const out = run(["log", "--no-merges", "--format=%s", `${prevSha}..HEAD`]);
        return { subjects: out ? out.split("\n") : [], note: "" };
      }
      return {
        subjects: [run(["log", "-1", "--format=%s"])],
        note: `previous ship sha ${prevSha.slice(0, 10)} unreachable from HEAD; using HEAD subject only`
      };
    }
    return { subjects: [run(["log", "-1", "--format=%s"])], note: "no previous ship recorded; using HEAD subject only" };
  } catch (err) {
    return { subjects: [], note: `git unavailable (${err && err.message ? err.message.split("\n")[0] : err})` };
  }
}

function buildReleaseNotes({ marketing, displayName, title, subjects, iosPathPrefix, repoRoot, prevSha }) {
  // PR numbers are harvested only from bullets that SURVIVE filtering, so the
  // header line and the body describe the same set of changes.
  const prByBullet = new Map();
  const bullets = [];
  const seen = new Set();

  for (const raw of subjects) {
    let s = String(raw || "").trim();
    if (!s) continue;
    // 1. structured agent markers first, so a bracketed tag never survives as
    //    prose. AGENT_MARKER is global and unanchored because the fleet writes
    //    the tag at the END far more often than at the start.
    s = s.replace(AGENT_MARKER, " ")
         .replace(/^\[[A-Za-z]+\]\s*/, "")
         .replace(/\bAgent:\s*\S+\b/gi, "")
         .replace(/\bCo-Authored-By:.*$/gi, "");
    // 2. conventional-commit prefix
    s = s.replace(/^(feat|fix|chore|docs|refactor|perf|test|build|ci|style|revert)(\([^)]*\))?!?:\s*/i, "");
    // 3. harvest + strip the trailing PR ref; the numbers go in the header line
    const pr = s.match(/\s*\(#(\d+)\)\s*$/);
    let prNum = "";
    if (pr) {
      prNum = pr[1];
      s = s.replace(/\s*\(#\d+\)\s*$/, "");
    }
    s = s.replace(/\s+/g, " ").trim();
    if (!s) continue;
    // 4. noise
    if (/^(merge|bump|wip|revert)\b/i.test(s)) continue;
    if (s.length < 12) continue;
    // 5. agent names -> drop the whole bullet
    if (AGENT_NAME_DENY.test(s)) continue;
    s = s.charAt(0).toUpperCase() + s.slice(1);
    const key = s.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    if (prNum) prByBullet.set(s, prNum);
    bullets.push(s);
  }

  let kept = bullets;
  if (bullets.length > 10) {
    // Over the cap: prefer commits that touched this app's iOS tree, then backfill.
    let iosFirst = [];
    if (iosPathPrefix && repoRoot && prevSha) {
      try {
        const touched = execFileSync("git", [
          "-C", repoRoot, "log", "--no-merges", "--format=%s", `${prevSha}..HEAD`, "--", iosPathPrefix
        ], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 30000 })
          .trim().toLowerCase();
        iosFirst = bullets.filter((b) => touched.includes(b.slice(0, 20).toLowerCase()));
      } catch { /* tie-break only */ }
    }
    kept = [...iosFirst, ...bullets.filter((b) => !iosFirst.includes(b))].slice(0, 10);
  }
  if (kept.length === 0) kept = ["Maintenance and reliability updates"];

  const LIMIT = 4000;
  const heading = `[${marketing || "unversioned"}] ${title || `${displayName || "App"} Update`}`;

  const render = (keptBullets) => {
    const prNumbers = [];
    for (const b of keptBullets) {
      const n = prByBullet.get(b);
      if (n && !prNumbers.includes(n)) prNumbers.push(n);
    }
    let released = `Released: ${centralTimestamp()}`;
    if (prNumbers.length === 1) released += ` · PR #${prNumbers[0]}`;
    else if (prNumbers.length > 1 && prNumbers.length <= 5) {
      released += ` · PRs ${prNumbers.map((n) => `#${n}`).join(", ")}`;
    } else if (prNumbers.length > 5) {
      released += ` · PRs ${prNumbers.slice(0, 5).map((n) => `#${n}`).join(", ")} +${prNumbers.length - 5} more`;
    }
    return `${heading}\n${released}\n\nWhat's New:\n`;
  };

  const header = render(kept);
  const lines = [];
  let used = header.length;
  for (const b of kept) {
    const line = `- ${b}`;
    if (used + line.length + 1 > LIMIT) break;   // truncate at a bullet boundary
    lines.push(line);
    used += line.length + 1;
  }
  if (lines.length === 0) lines.push("- Maintenance and reliability updates");
  return `${header}${lines.join("\n")}`;
}

// ---------------------------------------------------------------------------
// TestFlight tester groups (shared by ensure-standing-testers and ensure-tf-ready)
// ---------------------------------------------------------------------------
// WHY THIS EXISTS (found 2026-10-09, GH #1018): moving a fleet iOS app to a new
// bundle ID means a NEW App Store Connect app record, and a new record starts
// with no TestFlight groups at all.  The ship uploaded 14 VALID builds to
// app.botfleet.ios and every run was green, while the owner saw nothing: the
// legacy record had an internal group ("BotFleet Testers", all builds) and the
// new one had none, so no internal tester existed, and the external group's
// testers were never invited because no build had cleared Beta App Review.
// Internal testers are App Store Connect users; they need no review and get
// every build the moment it finishes processing, so the internal group is the
// path that must always exist.
//
// These helpers take the caller's `api(method, path, jsonBody)` so a test can
// drive them with a fake and so main() keeps one authenticated client.

// A resource row is { id: <string>, attributes: <object>, ... }.  This client is
// dependency-free on purpose (the hosted ios-ship workflow runs it with plain
// `node` before any `pnpm install`, so `import "zod"` fails with
// ERR_MODULE_NOT_FOUND and breaks every ship; a test pins that), so the shape is
// checked by hand.  `String(x) === x` is true only for a string primitive, and the
// toString tag is "[object Object]" only for a plain object, so a malformed row is
// dropped here instead of crashing a caller that reads row.id or row.attributes.
const isAscRow = (row) =>
  Boolean(row) && String(row.id) === row.id && Object.prototype.toString.call(row.attributes) === "[object Object]";

const ascRows = (res) => (res && res.ok && Array.isArray(res.parsed?.data) ? res.parsed.data.filter(isAscRow) : []);

const ASC_ORIGIN = "https://api.appstoreconnect.apple.com/";
const ASC_MAX_PAGES = 50;
// next-shared-build pager: the same fail-closed rule as ascAllRows (a failed
// page or more than this many pages is "unreadable", never a truncation).
const NEXT_SHARED_BUILD_MAX_PAGES = 100;

// Every row of a collection, following links.next.  Never returns a partial list
// as if it were whole: a failed page, a next link that leaves App Store Connect
// (the bearer token must not follow it), or more than ASC_MAX_PAGES pages all
// answer { ok: false }, and callers treat that as "unreadable".
export async function ascAllRows({ api, url }) {
  const rows = [];
  let next = url;
  for (let page = 0; page < ASC_MAX_PAGES && next; page++) {
    const res = await api("GET", next);
    if (!res.ok) return { ok: false, error: ascErrorText(res), rows: [] };
    rows.push(...ascRows(res));
    next = res.parsed?.links?.next || "";
    if (next && !next.startsWith(ASC_ORIGIN) && !next.startsWith("/")) {
      return { ok: false, error: "next link leaves App Store Connect", rows: [] };
    }
  }
  if (next) return { ok: false, error: `more than ${ASC_MAX_PAGES} pages`, rows: [] };
  return { ok: true, rows };
}

// The shared-build inventory for plan-release-build (and next-shared-build):
// the per-platform build versions of one app, or of both apps when the paired
// app resolves to a different app (iosBuilds = IOS(app) + IOS(paired),
// macBuilds = MAC_OS(app) + MAC_OS(paired)).  The independent inventories
// are fetched concurrently; fetchBuilds(appId, platform) answers one list.
export async function collectSharedBuilds({ fetchBuilds, appId, pairedAppId }) {
  const jobs = [fetchBuilds(appId, "IOS"), fetchBuilds(appId, "MAC_OS")];
  if (pairedAppId && pairedAppId !== appId) {
    jobs.push(fetchBuilds(pairedAppId, "IOS"), fetchBuilds(pairedAppId, "MAC_OS"));
  }
  const [appIos, appMac, pairIos = [], pairMac = []] = await Promise.all(jobs);
  return { iosBuilds: appIos.concat(pairIos), macBuilds: appMac.concat(pairMac) };
}

export function ascErrorText(res) {
  const e = (res?.parsed?.errors || [])[0] || {};
  return `HTTP ${res?.status} ${e.code || ""} ${e.detail || e.title || ""}`.trim();
}

export function maskEmail(email) {
  const [user, domain] = String(email).split("@");
  return `${String(user).slice(0, 1)}***@${domain}`;
}

// Put one email into one beta group.  Returns { ok, existing, res }.
//
// Tester records are PER APP on Apple's side: filter[email] on its own returns
// every record that email has across the team's apps, and adding another app's
// record to this app's group answers 409 STATE_ERROR "Tester(s) cannot be
// assigned" (seen live on 2026-10-09 for the owner's own address).  So:
//   - createFirst (standing-tester paths, internal and external): POST /v1/betaTesters with the group
//     relationship.  For an existing address on THIS app Apple answers with that
//     app's own record, and for an App Store Connect user it makes an internal
//     tester.  Falls back to the lookup below if the create is refused.
//   - lookup: prefer a record already tied to this app (filter[apps]), then any
//     record with the address, then create.  filter[email] is an exact match, so
//     a tester stored with different letter case is missed and the create
//     answers 409; the case-insensitive search over the app's testers recovers it.
export async function addTesterToGroup({ api, appId, groupId, email, createFirst = false }) {
  const wanted = String(email).toLowerCase();
  const create = () => api("POST", "/v1/betaTesters", JSON.stringify({
    data: {
      type: "betaTesters",
      attributes: { email },
      relationships: { betaGroups: { data: [{ type: "betaGroups", id: groupId }] } }
    }
  }));
  if (createFirst) {
    const made = await create();
    if (made.ok) return { ok: true, existing: false, res: made };
  }
  const sameEmail = (t) => String(t.attributes?.email || "").toLowerCase() === wanted;
  let existing = ascRows(await api("GET", `/v1/betaTesters?filter[email]=${encodeURIComponent(email)}&filter[apps]=${appId}&limit=5`)).find(sameEmail);
  if (!existing) {
    existing = ascRows(await api("GET", `/v1/betaTesters?filter[email]=${encodeURIComponent(email)}&limit=5`)).find(sameEmail);
  }
  const addExisting = (tester) => api("POST", `/v1/betaGroups/${groupId}/relationships/betaTesters`,
    JSON.stringify({ data: [{ type: "betaTesters", id: tester.id }] }));
  const recoverFromCrossApp = async () => {
    const appTesters = await ascAllRows({ api, url: `/v1/betaTesters?filter[apps]=${appId}&limit=200&fields[betaTesters]=email` });
    const appScoped = appTesters.rows.find(sameEmail);
    if (!appScoped) return null;
    existing = appScoped;
    return addExisting(appScoped);
  };
  let res;
  if (existing) {
    res = await addExisting(existing);
    if (res.status === 409) {
      // The record we found is for another app; Apple refused to assign it.
      // Try the app-scoped lookup before giving up.
      const recovered = await recoverFromCrossApp();
      if (recovered) {
        res = recovered;
      } else {
        // C-102: no record for THIS app exists yet, so create one.  A
        // standing address that is a tester on another fleet app (but not
        // an App Store Connect user) hit exactly this: the cross-app
        // record could not be assigned, no app-scoped record existed,
        // and the old code gave up with the 409 forever.
        // Nothing was found for this app, so the tester is new: do not report
        // the record from the other-app lookup as pre-existing.
        existing = null;
        res = await create();
        if (res.status === 409) {
          const recoveredAfterCreate = await recoverFromCrossApp();
          if (recoveredAfterCreate) res = recoveredAfterCreate;
        }
      }
    }
  } else {
    res = await create();
    if (res.status === 409) {
      const recovered = await recoverFromCrossApp();
      if (recovered) res = recovered;
    }
  }
  return { ok: Boolean(res.ok || res.status === 204), existing: Boolean(existing), res };
}

// Internal groups are deleted only for the apps the owner moved to public
// external testing (2026-10-18/19 directive).  Exception apps keep theirs:
// Congress.Trade is watch-only, Socratic Trade stays internal-only, and
// CodeCaps Mac's internal groups are untouched.  Any other appId is left
// completely alone - deleting a group ends its build access irreversibly.
const DELETE_INTERNAL_GROUPS_APP_IDS = new Set([
  "6817951255", // Clutch.Codes
  "6820175685", // BotFleet
  "6816633156", // Hog Hunter
  "6814623846", // CodeCaps
  "6804249232", // DealDex
  "6804247582", // ContactLogo
  "6804248235", // ContactLogo Mac
  "6818901017", // FleetLink
  "6820885210", // UM Local
  "6820881005", // UM Client
]);

// Treat unrelated or ambiguous included beta details as unverified evidence.
export function readExactBuildBetaDetail(response, buildId) {
  const primary = response?.parsed?.data;
  if (!response?.ok || primary?.type !== "builds" || primary.id !== buildId || !isAscRow(primary)) return null;
  const link = primary.relationships?.buildBetaDetail?.data;
  if (link?.type !== "buildBetaDetails" || typeof link.id !== "string" || !link.id || !Array.isArray(response.parsed.included)) return null;
  const matches = response.parsed.included.filter(row => row?.type === link.type && row.id === link.id);
  return matches.length === 1 && isAscRow(matches[0]) ? matches[0].attributes : null;
}

// External approval and reachability are independent. Read assignment from the
// group side (Apple does not allow GET on the build's betaGroups relationship).
// A reachable group only counts if it contains this exact valid, unexpired build.
export async function externalBuildReadiness({ api, appId, buildId, externalBuildState }) {
  if (!buildId) return { rc: 6, reason: "exact build ID is unknown" };
  if (externalBuildState !== "IN_BETA_TESTING") {
    if (["WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW"].includes(externalBuildState)) {
      return { rc: 7, reason: "external Beta App Review pending" };
    }
    const known = ["READY_FOR_BETA_SUBMISSION", "BETA_REJECTED", "EXPIRED", "PROCESSING_EXCEPTION",
      "MISSING_EXPORT_COMPLIANCE", "READY_FOR_BETA_TESTING", "PROCESSING"];
    return known.includes(externalBuildState)
      ? { rc: 8, reason: "external state requires attention" }
      : { rc: 6, reason: "external approval state unverified" };
  }
  try {
    const groups = await ascAllRows({ api, url: `/v1/apps/${appId}/betaGroups?limit=200&fields[betaGroups]=isInternalGroup,publicLinkEnabled` });
    if (!groups.ok) return { rc: 6, reason: "external groups unreadable" };
    let unknown = groups.rows.some(group => typeof group.attributes?.isInternalGroup !== "boolean");
    let foundAssigned = false;
    for (const group of groups.rows.filter(group => group.attributes?.isInternalGroup === false)) {
      try {
        const builds = await ascAllRows({ api, url: `/v1/betaGroups/${group.id}/builds?limit=200&fields[builds]=expired,processingState` });
        if (!builds.ok) { unknown = true; continue; }
        const assigned = builds.rows.find(build => build.id === buildId);
        if (!assigned) continue;
        if (assigned.attributes?.expired === true ||
            (assigned.attributes?.processingState && assigned.attributes.processingState !== "VALID")) {
          return { rc: 8, reason: "assigned build is expired or not valid" };
        }
        if (assigned.attributes?.expired !== false || assigned.attributes?.processingState !== "VALID") {
          unknown = true;
          continue;
        }
        foundAssigned = true;
        if (group.attributes?.publicLinkEnabled === true) {
          return { rc: 0, reason: "exact build verified in a reachable external group", groupId: group.id };
        }
        const testers = await api("GET", `/v1/betaGroups/${group.id}/betaTesters?limit=1&fields[betaTesters]=email`);
        if (!testers.ok || !Array.isArray(testers.parsed?.data)) { unknown = true; continue; }
        if (ascRows(testers).length) {
          return { rc: 0, reason: "exact build verified in a reachable external group", groupId: group.id };
        }
        if (group.attributes?.publicLinkEnabled !== false) unknown = true;
      } catch {
        unknown = true;
      }
    }
    if (unknown) return { rc: 6, reason: "external assignment, validity, or reachability unverified" };
    return foundAssigned
      ? { rc: 5, reason: "assigned external groups have neither testers nor a public link" }
      : { rc: 8, reason: "exact build is not assigned to an external group" };
  } catch {
    return { rc: 6, reason: "external readiness unreadable" };
  }
}

// Delete the app's internal beta groups.  Owner directive 2026-10-18 ("delete
// internal group if that isn't problem to do"), made automatic 2026-10-19:
// covered apps carry no internal testing groups.  Deleting a beta group only
// ends its access to the builds; it never deletes the testers from TestFlight.
// Returns { deleted, failed }; a failed delete is a warning, never a throw.
export async function deleteInternalGroups({ api, appId, log, warn }) {
  if (!DELETE_INTERNAL_GROUPS_APP_IDS.has(String(appId))) {
    log(`internal-group cleanup skipped: app ${appId} is not in the owner's external-only set`);
    return { deleted: 0, failed: 0 };
  }
  const groupsRes = await ascAllRows({ api, url: `/v1/apps/${appId}/betaGroups?limit=200&fields[betaGroups]=name,isInternalGroup` });
  if (!groupsRes.ok) {
    warn(`could not list groups for internal-group cleanup (${groupsRes.error})`);
    return { deleted: 0, failed: 1 };
  }
  const internal = groupsRes.rows.filter((g) => g.attributes?.isInternalGroup === true);
  let deleted = 0;
  let failed = 0;
  for (const g of internal) {
    const del = await api("DELETE", `/v1/betaGroups/${g.id}`);
    if (del.ok || del.status === 204 || del.status === 404) {
      deleted += 1;
      log(`deleted internal group "${g.attributes?.name}" id=${g.id} (owner directive 2026-10-18/19: external testing only)`);
    } else {
      failed += 1;
      warn(`could not delete internal group "${g.attributes?.name}" id=${g.id} (${ascErrorText(del)})`);
    }
  }
  return { deleted, failed };
}

async function setWhatToTest({ api, buildId, appId, marketing }) {
  const mode = process.env.IOS_TF_RELEASE_NOTES;
  if (mode === "0") {
    console.error("release-notes: disabled (IOS_TF_RELEASE_NOTES=0)");
    return;
  }
  const repoRoot = process.env.IOS_TF_NOTES_REPO || "";
  const prevSha = process.env.IOS_TF_NOTES_PREV_SHA || "";
  const displayName = process.env.IOS_TF_NOTES_APP || "";
  const title = process.env.IOS_TF_RELEASE_TITLE || "";
  const iosPathPrefix = process.env.IOS_TF_NOTES_IOS_PREFIX || "";
  if (!repoRoot) {
    console.error("release-notes: IOS_TF_NOTES_REPO not set; skipping");
    return;
  }

  const { subjects, note } = gitSubjects(repoRoot, prevSha);
  if (note) console.error(`release-notes: ${note}`);
  const bodyText = buildReleaseNotes({
    marketing, displayName, title, subjects, iosPathPrefix, repoRoot, prevSha
  });

  console.error("release-notes: rendered body follows");
  for (const line of bodyText.split("\n")) console.error(`release-notes:   ${line}`);

  // Final assertion on the FULLY RENDERED body. Skip the upload rather than
  // publish a violation; never fail the ship over it.
  if (AGENT_NAME_DENY.test(bodyText)) {
    console.error("release-notes: ERROR - an internal agent name survived into the rendered body; NOT uploading");
    return;
  }

  if (mode !== "1") {
    console.error("release-notes: DRY RENDER only (set IOS_TF_RELEASE_NOTES=1 to publish this to TestFlight)");
    return;
  }

  const existing = await api("GET", `/v1/builds/${buildId}/betaBuildLocalizations`);
  if (!existing.ok) {
    console.error(`release-notes: could not read localizations (HTTP ${existing.status}); skipping`);
    return;
  }
  const enUs = (existing.parsed.data || []).find((x) => x.attributes?.locale === "en-US");
  if (enUs) {
    const res = await api("PATCH", `/v1/betaBuildLocalizations/${enUs.id}`, JSON.stringify({
      data: { type: "betaBuildLocalizations", id: enUs.id, attributes: { whatsNew: bodyText } }
    }));
    console.error(res.ok
      ? `release-notes: updated en-US What to Test (${bodyText.length} chars)`
      : `release-notes: PATCH failed HTTP ${res.status}`);
    return;
  }
  // No row exists yet -- CREATE it. This POST shape was NOT verified against a
  // live write (no ASC write was performed while implementing this); treat the
  // first real run as the verification, and read the printed HTTP status.
  let res = await api("POST", "/v1/betaBuildLocalizations", JSON.stringify({
    data: {
      type: "betaBuildLocalizations",
      attributes: { locale: "en-US", whatsNew: bodyText },
      relationships: { build: { data: { type: "builds", id: buildId } } }
    }
  }));
  if (!res.ok && appId) {
    // Some apps are not localized to en-US; fall back to a locale the app has.
    const locales = await api("GET", `/v1/apps/${appId}/betaAppLocalizations`);
    const alt = (locales.parsed?.data || [])[0]?.attributes?.locale;
    if (alt && alt !== "en-US") {
      console.error(`release-notes: en-US rejected (HTTP ${res.status}); retrying with ${alt}`);
      res = await api("POST", "/v1/betaBuildLocalizations", JSON.stringify({
        data: {
          type: "betaBuildLocalizations",
          attributes: { locale: alt, whatsNew: bodyText },
          relationships: { build: { data: { type: "builds", id: buildId } } }
        }
      }));
    }
  }
  console.error(res.ok
    ? `release-notes: created What to Test (${bodyText.length} chars)`
    : `release-notes: POST failed HTTP ${res.status}`);
}

async function main() {
  const cred = resolveCredential();
  if (cred.error) {
    console.error(`asc-auth: ${cred.error}`);
    process.exit(1);
  }
  if (!cred.privateKeyPem) {
    console.error(
      "asc-auth: no App Store Connect credential found. Tried, in order:\n" +
      "  1) APPLE_API_KEY_ID / APPLE_API_ISSUER_ID / APPLE_API_KEY_P8_BASE64 in the environment\n" +
      "  2) ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_P8 in the environment\n" +
      "  A path in ASC_KEY_PATH is not a credential source:  the shell layer that owns the\n" +
      "  credential hands the key over in ASC_KEY_P8"
    );
    process.exit(1);
  }
  console.error(`asc-auth: using ${cred.source} (key id length ${cred.keyId.length})`);
  const token = signJwt({ keyId: cred.keyId, issuerId: cred.issuerId, privateKeyPem: cred.privateKeyPem });
  const REQUIRED_APP_GROUP = process.env.IOS_REQUIRED_APP_GROUP || "";

  const [method, path, body, arg4, arg5] = process.argv.slice(2);
  if (!method || !path) {
    console.error("Usage: node asc-api.mjs <METHOD> <PATH> [JSON_BODY]");
    console.error("       node asc-api.mjs ensure-tf-ready <bundleId> <buildVersion> [marketingVersion] [appleId]");
    console.error("       node asc-api.mjs ensure-appstore-profiles <path-to-appstore-profiles.json>");
    console.error("       node asc-api.mjs ensure-standing-testers <appleId> [buildVersion]   (emails from ASC_STANDING_TESTERS)");
    console.error("       node asc-api.mjs latest-build-seq <bundleId> <prefix> [platform] [appleId]");
    console.error("       node asc-api.mjs latest-marketing-patch <bundleId> <prefix> [platform] [appleId]");
    console.error("       node asc-api.mjs build-floor <bundleId> <version> [platform] [appleId]");
    console.error("       node asc-api.mjs plan-release-build <bundleId> [pairedBundleId] [floor...] --merge-stamp <S> [--apple-id <id>]");
    console.error("       node asc-api.mjs platform-max-build <bundleId> [platform] [appleId]");
    process.exit(1);
  }

  async function api(methodName, apiPath, jsonBody) {
    const url = apiPath.startsWith("http") ? apiPath : `https://api.appstoreconnect.apple.com${apiPath}`;
    const res = await fetch(url, {
      method: methodName,
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json"
      },
      body: jsonBody ? jsonBody : undefined
    });
    const text = await res.text();
    let parsed;
    try { parsed = JSON.parse(text); } catch { parsed = { raw: text }; }
    return { status: res.status, ok: res.ok, parsed, text };
  }

  // filter[bundleId] is a PREFIX match on Apple's side (app.botfleet also
  // returns app.botfleet.macos), so always exact-match attributes.bundleId.
  // When the registry bundle is not registered yet but appleId is known, fall
  // back to GET /v1/apps/<appleId>.
  async function resolveAscAppId(bundleId, appleIdHint, logPrefix) {
    const hint = String(appleIdHint || process.env.ASC_APPLE_ID || "").trim();
    let appId = null;

    const apps = await ascGet(`/v1/apps?filter[bundleId]=${encodeURIComponent(bundleId)}&limit=50`);

    // A rejected key is not "app not found":  exit 4 so the ship refuses it.

    if (apps.status === 401 || apps.status === 403) {

      console.error(`${logPrefix || method}: App Store Connect rejected the API key (HTTP ${apps.status})`);

      process.exit(4);

    }
    if (apps.ok) {
      const exact = (apps.parsed.data || []).find(
        (a) => a?.attributes?.bundleId === bundleId
      );
      if (exact) {
        appId = exact.id;
      } else if ((apps.parsed.data || []).length) {
        console.error(
          `${logPrefix}: filter[bundleId]=${bundleId} returned ${apps.parsed.data.length} row(s) but no exact match` +
          ` (${apps.parsed.data.map((a) => a.attributes?.bundleId).join(", ")})`
        );
      }
    } else {
      console.error(`${logPrefix}: apps query failed (HTTP ${apps.status})`);
      return { appId: null, appsStatus: apps.status };
    }

    if (!appId && hint) {
      const byId = await ascGet(`/v1/apps/${encodeURIComponent(hint)}`);
      if (byId.ok && byId.parsed.data?.id) {
        appId = byId.parsed.data.id;
        const resolvedBundle = byId.parsed.data.attributes?.bundleId || "(unknown)";
        console.error(
          `${logPrefix}: bundle ${bundleId} not in ASC; using appleId ${hint} (${resolvedBundle})`
        );
      } else {
        console.error(
          `${logPrefix}: appleId fallback ${hint} failed (HTTP ${byId.status})`
        );
      }
    }

    return { appId, appsStatus: apps.status };
  }

  // Highest N already used by the "<prefix>.N" MARKETING version train
  // (e.g. 1.0.7). This is what makes App Store Connect -- not a single unbacked
  // local file -- the source of truth for "what has already shipped", so a
  // lost/reset counter cannot silently reuse a version that ASC rejects as a
  // duplicate.
  //
  // WHICH ASC FIELD IS WHICH (verified against live data 2026-08-12):
  //   preReleaseVersions[].attributes.version = CFBundleShortVersionString
  //                                             (the MARKETING version, "1.0.7")
  //   builds[].attributes.version             = CFBundleVersion
  //                                             (the BUILD number, "202608120521")
  // ship-testflight.sh sequences the MARKETING version, so this must read
  // preReleaseVersions. (Since AFC-517 the ship script asks for the next patch
  // through latest-marketing-patch instead; this method is kept for callers
  // that want the raw train.) Reading builds[].version only ever worked by accident,
  // during the window when the ship script wrote the same dotted string into
  // both fields. It was already silently wrong for socratic, whose newest
  // marketing version is 1.0.1 but whose build numbers are "2" / "1" /
  // "202608120212" -- none of which match "1.0.N", so ASC contributed 0 and
  // "verification" verified nothing.
  //
  // Build numbers are still scanned afterwards, purely so this can never report
  // a LOWER floor than the old behaviour did for an app whose build numbers do
  // happen to be dotted (congress 1.0.7/1.0.1, usage 1.0.1).
  //
  // stdout: the integer N (0 when the train has no versions yet). stderr: notes.
  // exit 0 = authoritative answer; exit 2 = could not determine (caller must
  // treat that as "unverified", NOT as zero).
  if (method === "latest-build-seq") {
    const bundleId = path;
    const prefix = body;
    if (!bundleId || !prefix) {
      console.error("Usage: node asc-api.mjs latest-build-seq <bundleId> <prefix> [platform] [appleId]");
      process.exit(2);
    }

    const appleIdHint = String(arg5 || process.env.ASC_APPLE_ID || "").trim();
    const { appId, appsStatus } = await resolveAscAppId(bundleId, appleIdHint, "latest-build-seq");
    if (!appId) {
      console.error(`latest-build-seq: app not found for bundle (HTTP ${appsStatus})`);
      process.exit(2);
    }

    // Escape the prefix so "1.0" cannot match "120" via the regex dot.
    const escaped = prefix.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const re = new RegExp(`^${escaped}\\.(\\d+)$`);

    let best = 0;
    const consider = (value) => {
      const m = re.exec(value || "");
      if (!m) return;
      const n = parseInt(m[1], 10);
      if (Number.isFinite(n) && n > best) best = n;
    };

    const platformArg = (arg4 || "").toUpperCase();
    const wantPlatform = (platformArg === "MACOS" || platformArg === "MAC_OS") ? "MAC_OS" : (platformArg === "IOS" ? "IOS" : null);

    // 1) Marketing version trains -- the authoritative record.
    let url = `/v1/preReleaseVersions?filter[app]=${appId}&limit=200`;
    let seenVersions = 0;
    for (let page = 0; page < 10 && url; page++) {
      const res = await api("GET", url);
      if (!res.ok) {
        console.error(`latest-build-seq: preReleaseVersions query failed (HTTP ${res.status})`);
        process.exit(2);
      }
      for (const v of res.parsed.data || []) {
        // If a specific platform is requested, filter by it. Default to IOS if unspecified.
        const plat = v.attributes?.platform || "IOS";
        if (wantPlatform ? plat !== wantPlatform : plat !== "IOS") continue;
        seenVersions++;
        consider(v.attributes?.version);
      }
      url = res.parsed.links?.next || "";
    }

    // 2) Build numbers, so the floor can never regress below what the previous
    //    implementation reported.
    url = `/v1/builds?filter[app]=${appId}&sort=-uploadedDate&limit=200`;
    let seenBuilds = 0;
    for (let page = 0; page < 10 && url; page++) {
      const res = await api("GET", url);
      if (!res.ok) {
        console.error(`latest-build-seq: builds query failed (HTTP ${res.status})`);
        process.exit(2);
      }
      for (const b of res.parsed.data || []) {
        seenBuilds++;
        consider(b.attributes?.version);
      }
      url = res.parsed.links?.next || "";
    }

    console.error(
      `latest-build-seq: ${seenVersions} marketing version(s) + ${seenBuilds} build(s) inspected; highest ${prefix}.N is N=${best}`
    );
    console.log(String(best));
    process.exit(0);
  }

  // -------------------------------------------------------------------------
  // VERSION NUMBERING (owner directive 2026-10-24, AFC-517)
  // -------------------------------------------------------------------------
  // These two commands feed scripts/ios-fleet/ship-testflight.sh.  The RULES
  // live in ./version-plan.mjs (pure, no I/O); this client only reads the App
  // Store Connect state they need.
  //
  //   latest-marketing-patch  one less than the next FREE patch on a train (P, so P + 1 is free);
  //                          drift trains (a <prefix>.N train holding build
  //                          "N") ignored
  //   build-floor             the build number the next ship has to exceed
  //
  // stdout is the answer (one integer); stderr carries the notes.  A non-zero
  // exit means "could not determine":  the caller must treat that as
  // UNVERIFIED, never as zero.

  // A to-one relationship's data is one { type, id } object (or null), not a list.
  const toOneId = (data) => (data && !Array.isArray(data) ? data.id || null : null);

  // Every App Store Connect read below goes through ascGet:  a throttled (429),
  // 5xx or network-failed answer is retried with backoff, because these
  // queries gate every ship and one rate-limit blip must not fail it.
  async function ascGet(url) {
    // A dropped connection or DNS failure makes fetch throw rather than
    // return a status, so a throw counts as a retryable failure too; the last
    // one is re-thrown.
    const once = async (last) => {
      try {
        return await api("GET", url);
      } catch (err) {
        if (last) throw err;
        return { ok: false, status: 0, networkError: true, parsed: {} };
      }
    };
    let res = await once(false);
    for (let attempt = 1; attempt <= 3 && !res.ok && (!res.status || res.status === 429 || res.status >= 500); attempt++) {
      await new Promise((resolve) => setTimeout(resolve, 500 * 2 ** attempt));
      res = await once(attempt === 3);
    }
    return res;
  }

  // A rejected credential (401/403) exits 4, not 2, so the ship script can
  // refuse it even under --allow-unverified-seq.
  const failExit = (status) => process.exit(status === 401 || status === 403 ? 4 : 2);

  // App Store Connect data is checked before it is used:  a version string
  // that is not dotted integers would misclassify drift trains, so a
  // malformed record fails the query instead of being guessed at.
  const ASC_VERSION_RE = /^\d+(\.\d+)*$/;
  // v === String(v) admits only a primitive string (a number or null fails).
  const validVersion = (v) => v === String(v) && ASC_VERSION_RE.test(v);

  // Every build of one train, page by page.  Used when the train's inline
  // build list is truncated, so a drift train is never mistaken for an
  // empty one.
  async function trainBuildVersions(trainId) {
    const out = [];
    let url = `/v1/preReleaseVersions/${encodeURIComponent(trainId)}/builds?limit=200`;
    for (let page = 0; page < 50 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) return { ok: false, status: res.status, builds: out };
      for (const b of res.parsed.data || []) {
        const bv = b?.attributes?.version;
        if (!validVersion(bv)) return { ok: false, status: `malformed build ${b?.id || "?"}`, builds: out };
        out.push(bv);
      }
      url = res.parsed.links?.next || "";
    }
    if (url) return { ok: false, status: "build list longer than 50 pages", builds: out };
    return { ok: true, status: 200, builds: out };
  }

  // The App Store Connect app id for a bundle id.  filter[bundleId] is a
  // PREFIX match on Apple's side, so this reuses resolveAscAppId (exact match
  // plus the appleId fallback) instead of taking the first row back.
  async function appIdForBundle(bundleId, appleIdHint, logPrefix) {
    const { appId, appsStatus } = await resolveAscAppId(bundleId, appleIdHint, logPrefix);
    if (!appId) {
      console.error(`${logPrefix}: app not found for bundle (HTTP ${appsStatus})`);
      return null;
    }
    return appId;
  }

  // The trains of an app: the TestFlight version strings and the builds each
  // one holds.  `include=builds` puts the build records in `included`.
  async function fetchTrains(appId, platform) {
    const trains = [];
    const buildVersionById = new Map();
    let url =
      `/v1/preReleaseVersions?filter[app]=${appId}` +
      `&filter[platform]=${encodeURIComponent(platform)}` +
      `&include=builds&limit=200&limit[builds]=50`;
    for (let page = 0; page < 10 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) return { ok: false, status: res.status, trains };
      for (const inc of res.parsed.included || []) {
        if (inc && inc.type === "builds") {
          if (!validVersion(inc.attributes?.version)) {
            return { ok: false, status: `malformed build ${inc.id || "?"}`, trains };
          }
          buildVersionById.set(inc.id, inc.attributes.version);
        }
      }
      for (const v of ascRows(res)) {
        if (!validVersion(v?.attributes?.version)) {
          return { ok: false, status: `malformed preReleaseVersion ${v?.id || "?"}`, trains };
        }
        const rel = v.relationships?.builds;
        const ids = (rel?.data || []).map((b) => b && b.id).filter(Boolean);
        let builds = ids.map((id) => buildVersionById.get(id)).filter((x) => x !== undefined);
        // The inline list stops at limit[builds]; when it is cut short (or a
        // build record is missing from `included`), read the whole train.
        const total = rel?.meta?.paging?.total;
        if (builds.length < ids.length || (Number.isInteger(total) && total > ids.length)) {
          const full = await trainBuildVersions(v.id);
          if (!full.ok) return { ok: false, status: full.status, trains };
          builds = full.builds;
        }
        trains.push({ version: v.attributes.version, builds });
      }
      url = res.parsed.links?.next || "";
    }
    if (url) return { ok: false, status: "more than 10 pages of trains", trains };
    return { ok: true, status: 200, trains };
  }

  // Highest patch already used on the <prefix> train, drift trains ignored.
  if (method === "latest-marketing-patch") {
    const bundleId = path;
    const prefix = body;
    const platform = (arg4 || "IOS").toUpperCase();
    const appleIdHint = String(arg5 || process.env.ASC_APPLE_ID || "").trim();
    if (!bundleId || !prefix) {
      console.error("Usage: node asc-api.mjs latest-marketing-patch <bundleId> <prefix> [platform] [appleId]");
      process.exit(2);
    }

    const appId = await appIdForBundle(bundleId, appleIdHint, "latest-marketing-patch");
    if (!appId) {
      process.exit(2);
    }

    // 1) The App Store versions.  They are never ignored:  a version that is
    //    on sale counts even when no TestFlight train carries it.
    const storeRes = await ascGet(`/v1/apps/${appId}/appStoreVersions?filter[platform]=${encodeURIComponent(platform)}&limit=200`
    );
    if (!storeRes.ok) {
      console.error(`latest-marketing-patch: appStoreVersions query failed (HTTP ${storeRes.status})`);
      failExit(storeRes.status);
    }
    // Every page of App Store versions, so the highest patch is never cut off.
    const storeRows = [...ascRows(storeRes)];
    let storeNext = storeRes.parsed.links?.next || "";
    for (let page = 1; page < 10 && storeNext; page++) {
      const more = await ascGet(storeNext);
      if (!more.ok) {
        console.error(`latest-marketing-patch: appStoreVersions page ${page + 1} failed (HTTP ${more.status})`);
        failExit(more.status);
      }
      storeRows.push(...ascRows(more));
      storeNext = more.parsed.links?.next || "";
    }
    if (storeNext) {
      console.error("latest-marketing-patch: more than 10 pages of App Store versions");
      process.exit(2);
    }
    const appStoreVersions = storeRows
      .map((v) => v?.attributes?.versionString);
    const badStore = appStoreVersions.findIndex((v) => !validVersion(v));
    if (badStore !== -1) {
      console.error(`latest-marketing-patch: malformed App Store version ${JSON.stringify(appStoreVersions[badStore] ?? null)}`);
      process.exit(2);
    }

    // 2) The TestFlight trains and their builds.
    const trainRes = await fetchTrains(appId, platform);
    if (!trainRes.ok) {
      console.error(`latest-marketing-patch: preReleaseVersions query failed (HTTP ${trainRes.status})`);
      failExit(trainRes.status);
    }
    const trains = trainRes.trains;

    // Print one less than the next FREE patch, so the caller's P + 1 never
    // lands on a patch a drift train already holds (see nextMarketingPatch).
    const patch = nextMarketingPatch({ prefix, appStoreVersions, trains }) - 1;
    const drift = trains.filter((t) => isDriftTrain(t.version, t.builds, prefix)).map((t) => t.version);

    console.error(
      `latest-marketing-patch: ${appStoreVersions.length} App Store version(s) + ${trains.length} train(s) ` +
      `inspected on ${platform}; next free ${prefix}.N is N=${patch + 1} (printed as ${patch}, so the caller's P + 1 lands on it)`
    );
    if (drift.length) {
      const shown = drift.slice(0, 5).join(", ");
      console.error(
        `latest-marketing-patch: ignored ${drift.length} drift train(s) (a ${prefix}.N train holding build "N"): ${shown}` +
        (drift.length > 5 ? ", ..." : "")
      );
    }
    console.log(String(patch));
    process.exit(0);
  }

  // Highest App Store version that has been (or is being) released, i.e. whose
  // train is closed to a lower or equal version.  Prints the version string,
  // or nothing when the app has none.  READ ONLY.
  if (method === "released-store-version") {
    const bundleId = path;
    const platform = String(body || "IOS").toUpperCase();
    if (!bundleId) {
      console.error("Usage: node asc-api.mjs released-store-version <bundleId> [platform=IOS]");
      process.exit(2);
    }
    const appleIdHint = String(arg4 || process.env.ASC_APPLE_ID || "").trim();
    const appId = await appIdForBundle(bundleId, appleIdHint, "released-store-version");
    if (!appId) {
      console.error(`released-store-version: app not found for bundle ${bundleId}`);
      process.exit(2);
    }
    const storeData = [];
    let storeUrl = `/v1/apps/${appId}/appStoreVersions?filter[platform]=${encodeURIComponent(platform)}&limit=200`;
    for (let page = 0; page < 10 && storeUrl; page += 1) {
      const storeRes = await ascGet(storeUrl);
      if (!storeRes.ok) {
        console.error(`released-store-version: appStoreVersions query failed (HTTP ${storeRes.status})`);
        failExit(storeRes.status);
      }
      storeData.push(...(storeRes.parsed.data || []));
      storeUrl = storeRes.parsed.links?.next || "";
    }
    if (storeUrl) {
      console.error("released-store-version: more than 10 pages of App Store versions; refusing to guess");
      process.exit(2);
    }
    const RELEASED = new Set([
      "READY_FOR_SALE", "READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION",
      "REMOVED_FROM_SALE", "DEVELOPER_REMOVED_FROM_SALE", "PREORDER_READY_FOR_SALE",
      "PENDING_DEVELOPER_RELEASE", "PENDING_APPLE_RELEASE", "ACCEPTED",
      // post-review, waiting on contract or export compliance: the version is approved
      // and holds its train, so it counts as released (fail closed)
      "PENDING_CONTRACT", "WAITING_FOR_EXPORT_COMPLIANCE",
      "PROCESSING_FOR_DISTRIBUTION", "PROCESSING_FOR_APP_STORE"
    ]);
    const NOT_RELEASED = new Set([
      "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW",
      "UNRESOLVED_ISSUES", "REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED", "INVALID_BINARY"
    ]);
    const parse = (v) => String(v).split(".").map((n) => parseInt(n, 10) || 0);
    const cmp = (a, b) => {
      const x = parse(a), y = parse(b);
      for (let i = 0; i < Math.max(x.length, y.length); i += 1) {
        const d = (x[i] || 0) - (y[i] || 0);
        if (d) return d;
      }
      return 0;
    };
    let best = "";
    for (const v of storeData) {
      const a = v?.attributes || {};
      if (!a.versionString) continue;
      const st = [a.appVersionState, a.appStoreState].filter(Boolean);
      if (!st.some((x) => RELEASED.has(x))) {
        // Empty state = not released (nothing to fail closed on). Unknown
        // non-empty states still fail closed so we never guess a closed train.
        if (st.length > 0 && !st.every((x) => NOT_RELEASED.has(x))) {
          console.error(`released-store-version: version ${a.versionString} has state ${JSON.stringify(st)}, which is not a known released or not-released state; not guessing`);
          process.exit(3);
        }
        continue;
      }
      if (!best || cmp(a.versionString, best) > 0) best = a.versionString;
    }
    console.error(`released-store-version: ${storeData.length} App Store version(s) inspected on ${platform}; highest released = ${best || "none"}`);
    console.log(best);
    process.exit(0);
  }

  // Read-only, fully paged shared MERGE-TIMESTAMP build (owner, Oct 29 2026):
  // build = max(S, M + 1), a plain integer, where S is the merge stamp (the
  // committer date of the squash-merge commit on main in America/Chicago as
  // YYYYMMDDHHMM, passed as --merge-stamp) and M is the highest first numeric
  // component among every iOS build and every macOS build on ALL trains
  // (expired included, old timestamp-style builds included) plus every extra
  // floor.  The planned build never exceeds 12 digits (the planner throws
  // above that, so the 12-digit gate never sees a longer value); a rebuild
  // of the same commit still goes up.
  // When the paired bundle id resolves to a different app, both platforms of
  // both apps are collected: IOS(app) + IOS(paired) and MAC_OS(app) + MAC_OS(paired).
  // The independent inventories are fetched concurrently (collectSharedBuilds);
  // the page cap still fails closed instead of truncating.
  //
  // A pure-integer middle arg is a floor, not a bundle id (bundle ids are
  // never bare integers), so a caller with no paired app passes only floors.
  // Floors stay strings so a long Sparkle floor never crosses Number
  // precision on its way to the planner.
  //
  // next-shared-build is the same planner under its earlier name; both
  // spellings take the same arguments and share this code path.
  //
  // Two ships at once would read the same inventory and pick the same build.
  // The CI ship plans once per release (the plan-build step) and hands that
  // one value to every platform ship job; the workflow is still serialised
  // (ios-ship.yml concurrency group, cancel-in-progress false), and a
  // duplicate CFBundleVersion is refused by App Store Connect at upload, so
  // the loser fails loudly and nothing is promoted.  Do not run a local ship
  // while the workflow is running.
  //
  // The plan-release-build / next-shared-build arguments:
  //   <bundleId> [pairedBundleId] [floor...] --merge-stamp <S> [--apple-id <id>]
  // At most one non-integer positional (the paired bundle id) is accepted.
  function parsePlanArgs(tokens, logPrefix) {
    let pairedBundleId = "";
    const floorArgs = [];
    let mergeStamp = "";
    let appleId = "";
    const rest = [...tokens];
    while (rest.length) {
      const a = rest.shift();
      if (a === "--merge-stamp") {
        mergeStamp = rest.shift() || "";
      } else if (a === "--apple-id") {
        appleId = rest.shift() || "";
      } else if (a === "") {
        continue;
      } else if (/^[0-9]+$/.test(a)) {
        floorArgs.push(a);
      } else if (!pairedBundleId) {
        pairedBundleId = a;
      } else {
        console.error(`${logPrefix}: unexpected argument ${JSON.stringify(a)}`);
        process.exit(2);
      }
    }
    if (!/^[1-9][0-9]{11}$/.test(mergeStamp)) {
      console.error(`${logPrefix}: --merge-stamp must be a 12-digit YYYYMMDDHHMM stamp (first digit non-zero)`);
      process.exit(2);
    }
    if (appleId && !/^[0-9]+$/.test(appleId)) {
      console.error(`${logPrefix}: --apple-id must be a bare Apple id (got ${JSON.stringify(appleId)})`);
      process.exit(2);
    }
    return {pairedBundleId, floorArgs, mergeStamp, appleId};
  }

  // Every raw builds[].attributes.version for one app on one platform, fully
  // paged.  Fail-closed: a failed page, malformed pagination, or more than
  // NEXT_SHARED_BUILD_MAX_PAGES pages exits instead of truncating.
  async function allBuildVersions(forAppId, platform, logPrefix) {
    const out = [];
    let url = `/v1/builds?filter[app]=${forAppId}&filter[preReleaseVersion.platform]=${platform}&limit=200`;
    for (let page = 0; page < NEXT_SHARED_BUILD_MAX_PAGES && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) {
        console.error(`${logPrefix}: builds query failed (HTTP ${res.status})`);
        failExit(res.status);
      }
      const parsed = res.parsed;
      if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
        console.error(`${logPrefix}: malformed pagination`);
        process.exit(2);
      }
      if (!Array.isArray(parsed.data)) {
        console.error(`${logPrefix}: inventory unavailable`);
        process.exit(2);
      }
      for (const b of parsed.data) out.push(b?.attributes?.version);
      const links = parsed.links;
      if (links === undefined) {
        url = "";
      } else {
        if (links === null || typeof links !== "object" || Array.isArray(links)) {
          console.error(`${logPrefix}: malformed pagination`);
          process.exit(2);
        }
        const next = links.next;
        if (next !== undefined && next !== null && typeof next !== "string") {
          console.error(`${logPrefix}: malformed pagination`);
          process.exit(2);
        }
        url = next || "";
      }
    }
    if (url) {
      console.error(`${logPrefix}: incomplete pagination`);
      process.exit(2);
    }
    return out;
  }

  async function planSharedBuild({bundleId, pairedBundleId, extraFloors, mergeStamp, appleIdHint, logPrefix}) {
    const appId = await appIdForBundle(bundleId, appleIdHint, logPrefix);
    if (!appId) {
      console.error(`${logPrefix}: app not found for bundle ${bundleId}`);
      process.exit(2);
    }
    let pairedAppId = "";
    if (pairedBundleId && pairedBundleId !== bundleId) {
      pairedAppId = await appIdForBundle(pairedBundleId, "", logPrefix);
      if (!pairedAppId) {
        console.error(`${logPrefix}: paired app not found`);
        process.exit(2);
      }
    }
    const fetchBuilds = (forAppId, platform) => allBuildVersions(forAppId, platform, logPrefix);
    const {iosBuilds, macBuilds} = await collectSharedBuilds({fetchBuilds, appId, pairedAppId});
    try {
      const planned = nextSharedBuild({iosBuilds, macBuilds, extraFloors, complete: true, mergeStamp});
      console.error(`${logPrefix}: ${iosBuilds.length} iOS build(s) + ${macBuilds.length} macOS build(s) inspected; merge stamp ${mergeStamp}; next is ${planned.build}`);
      console.log(planned.build);
    } catch (error) {
      console.error(`${logPrefix}: ${error.message}`);
      process.exit(3);
    }
    process.exit(0);
  }

  if (method === "plan-release-build" || method === "next-shared-build") {
    const bundleId = path;
    if (!bundleId) {
      console.error(`Usage: node asc-api.mjs ${method} <bundleId> [pairedBundleId] [floor...] --merge-stamp <S> [--apple-id <id>]`);
      process.exit(2);
    }
    const parsed = parsePlanArgs(process.argv.slice(4), method);
    const appleIdHint = parsed.appleId || String(process.env.ASC_APPLE_ID || "").trim();
    await planSharedBuild({bundleId, pairedBundleId: parsed.pairedBundleId, extraFloors: parsed.floorArgs, mergeStamp: parsed.mergeStamp, appleIdHint, logPrefix: method});
  }

  // The highest first numeric component among the builds of one app on one
  // platform (all trains, expired included): the floor an explicit --build in
  // fixed mode must clear.  The paired platform is deliberately NOT consulted,
  // so both platforms of one release can carry the same build number.  Prints
  // 0 when the platform holds no builds.  Read-only; incomplete or malformed
  // inventory fails closed, never 0.
  if (method === "platform-max-build") {
    const bundleId = path;
    const platform = String(body || "IOS").toUpperCase();
    const appleIdHint = String(arg4 || process.env.ASC_APPLE_ID || "").trim();
    if (!bundleId) {
      console.error("Usage: node asc-api.mjs platform-max-build <bundleId> [platform] [appleId]");
      process.exit(2);
    }
    const wantPlatform = platform === "MACOS" ? "MAC_OS" : platform;
    if (wantPlatform !== "IOS" && wantPlatform !== "MAC_OS") {
      console.error(`platform-max-build: platform must be IOS or MAC_OS (got ${JSON.stringify(body || "")})`);
      process.exit(2);
    }
    const appId = await appIdForBundle(bundleId, appleIdHint, "platform-max-build");
    if (!appId) {
      console.error(`platform-max-build: app not found for bundle ${bundleId}`);
      process.exit(2);
    }
    const versions = await allBuildVersions(appId, wantPlatform, "platform-max-build");
    const re = /^[0-9]+(\.[0-9]+){0,2}$/;
    let best = null;
    for (const v of versions) {
      if (typeof v !== "string" || !re.test(v)) {
        console.error("platform-max-build: malformed build inventory");
        process.exit(2);
      }
      const first = BigInt(v.split(".")[0]);
      if (best === null || first > best) best = first;
    }
    console.error(`platform-max-build: ${versions.length} ${wantPlatform} build(s) inspected; max is ${best === null ? "0" : String(best)}`);
    console.log(best === null ? "0" : String(best));
    process.exit(0);
  }

  // The build number the next ship has to exceed:  every build already in the
  // target train, plus the app's plain-integer builds below 1000000000 (every
  // build on macOS, where build numbers grow across trains).
  if (method === "build-floor") {
    const bundleId = path;
    const version = body;
    const platform = (arg4 || "IOS").toUpperCase();
    const appleIdHint = String(arg5 || process.env.ASC_APPLE_ID || "").trim();
    if (!bundleId || !version) {
      console.error("Usage: node asc-api.mjs build-floor <bundleId> <version> [platform] [appleId]");
      process.exit(2);
    }

    const appId = await appIdForBundle(bundleId, appleIdHint, "build-floor");
    if (!appId) {
      process.exit(2);
    }

    const trainBuilds = [];
    let url =
      `/v1/builds?filter[app]=${appId}` +
      `&filter[preReleaseVersion.version]=${encodeURIComponent(version)}` +
      `&filter[preReleaseVersion.platform]=${encodeURIComponent(platform)}&limit=200`;
    for (let page = 0; page < 10 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) {
        console.error(`build-floor: train builds query failed (HTTP ${res.status})`);
        failExit(res.status);
      }
      for (const b of ascRows(res)) {
        if (!validVersion(b?.attributes?.version)) {
          console.error(`build-floor: malformed build ${b?.id || "?"}`);
          process.exit(2);
        }
        trainBuilds.push(b.attributes.version);
      }
      url = res.parsed.links?.next || "";
    }

    const appBuilds = [];
    url =
      `/v1/builds?filter[app]=${appId}` +
      `&filter[preReleaseVersion.platform]=${encodeURIComponent(platform)}` +
      `&sort=-uploadedDate&limit=200`;
    for (let page = 0; page < 10 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) {
        console.error(`build-floor: app builds query failed (HTTP ${res.status})`);
        failExit(res.status);
      }
      for (const b of ascRows(res)) {
        if (!validVersion(b?.attributes?.version)) {
          console.error(`build-floor: malformed build ${b?.id || "?"}`);
          process.exit(2);
        }
        appBuilds.push(b.attributes.version);
      }
      url = res.parsed.links?.next || "";
    }

    const floor = buildFloor({ trainBuilds, appBuilds, platform });
    const trainFloor = buildFloor({ trainBuilds, appBuilds: [], platform });
    const appFloor = buildFloor({ trainBuilds: [], appBuilds, platform });
    // The note is machine-readable:  the shell layer splits it into the two
    // floors it prints in the version-plan log line.
    console.error(`build-floor: train=${trainFloor} app=${appFloor} -> floor=${floor}`);
    console.log(String(floor));
    process.exit(0);
  }

  // After upload: find THE BUILD THIS RUN JUST UPLOADED, declare export
  // compliance on it, set its TestFlight "What to Test" notes, and wait until
  // internal testers can actually install it.
  //
  // WHY THE BUILD VERSION IS A REQUIRED ARGUMENT (defect found 2026-08-13):
  // this used to do
  //     GET /v1/builds?filter[app]=<id>&sort=-uploadedDate&limit=1
  // and assume "newest" was the build the run had just uploaded. It never is.
  // ASC ingestion is asynchronous, so for the first minutes after an upload the
  // new build has NO record at all -- the newest build is the PREVIOUS ship,
  // which is already VALID and already IN_BETA_TESTING. So the compliance PATCH
  // was a no-op on an old build and the readiness poll returned success on poll
  // 1, printing "TestFlight internal testers can install this build" about a
  // build it had never inspected.
  //
  // Reproduced from two ships on 2026-08-13:
  //   usage       archive CURRENT_PROJECT_VERSION=202608131759
  //               ensure-tf-ready.json version=202608130439  (13h older)
  //   usage-local archive CURRENT_PROJECT_VERSION=202608131801
  //               ensure-tf-ready.json version=202608130441  (previous ship)
  //
  // CFBundleVersion is known exactly at archive time (ship-testflight.sh passes
  // it to xcodebuild as CURRENT_PROJECT_VERSION) and ASC ingests it verbatim as
  // builds[].attributes.version, so it is an exact key. There is deliberately NO
  // "newest build" fallback: that fallback IS the defect.
  //
  // Exit codes: 0 ready | 2 usage/API error | 3 readiness timeout (build found,
  // still processing) | 4 the uploaded build never appeared within the discovery
  // budget, so compliance was NOT declared | 5 exact build assigned but no
  // reachable external group | 6 external readiness unverified | 7 external
  // review pending | 8 missing assignment or build state needs attention.
  if (method === "ensure-appstore-profiles") {
    const mapPath = path;
    if (!mapPath) {
      console.error("Usage: node asc-api.mjs ensure-appstore-profiles <path-to-appstore-profiles.json>");
      process.exit(2);
    }
    // Hand-written boundary checks rather than zod, on purpose: this client is
    // dependency-free (see header) and hosted ios-ship runs it with plain
    // `node` before any `pnpm install`, so `import "zod"` would fail with
    // ERR_MODULE_NOT_FOUND and break every ship.  Same reasoning as
    // scripts/ci-build-resolver.mjs and scripts/update-botfleet-mac.mjs.
    /* oxlint-disable anti-slop/no-runtime-typeof -- hand-written boundary parse; zod is not installed on the ios-ship runner (see comment above). */
    const BUNDLE_ID_RE = /^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/;
    const isPlainObject = (v) => Object.prototype.toString.call(v) === "[object Object]";
    const isNonEmptyString = (v) => typeof v === "string" && v.trim().length > 0;
    const apiRows = (res, key) => {
      const rows = isPlainObject(res.parsed) ? res.parsed[key] : undefined;
      if (rows === undefined) return [];
      if (!Array.isArray(rows)) {
        console.error(`ensure-appstore-profiles: unexpected App Store Connect response shape (${key} is not an array)`);
        process.exit(2);
      }
      return rows.filter(isPlainObject);
    };
    let want;
    try {
      want = JSON.parse(readFileSync(mapPath, "utf8"));
    } catch (err) {
      console.error(`ensure-appstore-profiles: cannot read map: ${err && err.message ? err.message : err}`);
      process.exit(2);
    }
    if (!isPlainObject(want) || !Object.keys(want).length) {
      console.error("ensure-appstore-profiles: map must be a non-empty {bundleId: profileName} object");
      process.exit(2);
    }
    for (const [bundleId, profileName] of Object.entries(want)) {
      if (!BUNDLE_ID_RE.test(bundleId) || !isNonEmptyString(profileName)) {
        console.error(
          `ensure-appstore-profiles: invalid map entry ${JSON.stringify(bundleId)}: keys must be bundle ids and values non-empty profile names`
        );
        process.exit(2);
      }
    }
    /* oxlint-enable anti-slop/no-runtime-typeof */

    function installedCodesigningSha1s() {
      try {
        const out = execFileSync("security", ["find-identity", "-v", "-p", "codesigning"], {
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
          timeout: 30000
        });
        const shas = [];
        for (const line of out.split("\n")) {
          const m = line.match(/^\s*\d+\)\s+([0-9A-F]{40})\s+"/i);
          if (m) shas.push(m[1].toUpperCase());
        }
        return shas;
      } catch {
        return [];
      }
    }

    function certSha1FromContent(b64) {
      if (!b64) return null;
      try {
        const der = Buffer.from(b64, "base64");
        return createHash("sha1").update(der).digest("hex").toUpperCase();
      } catch {
        return null;
      }
    }

    const installed = new Set(installedCodesigningSha1s());
    if (installed.size === 0) {
      console.error("ensure-appstore-profiles: no codesigning identities in keychain (import IOS_CERT_* first)");
      process.exit(2);
    }

    const certRes = await api("GET", "/v1/certificates?filter[certificateType]=DISTRIBUTION&limit=200");
    if (!certRes.ok) {
      console.error(`ensure-appstore-profiles: certificate list failed (HTTP ${certRes.status})`);
      process.exit(2);
    }
    let distCertId = null;
    for (const row of apiRows(certRes, "data")) {
      const sha = certSha1FromContent(row.attributes?.certificateContent);
      if (sha && installed.has(sha)) {
        distCertId = row.id;
        console.error(`ensure-appstore-profiles: using distribution certificate id=${distCertId} (sha1=${sha})`);
        break;
      }
    }
    if (!distCertId) {
      console.error("ensure-appstore-profiles: no App Store Connect DISTRIBUTION certificate matches an installed identity");
      process.exit(2);
    }

    const profRes = await api("GET", "/v1/profiles?filter[profileType]=IOS_APP_STORE&limit=200&include=bundleId");
    if (!profRes.ok) {
      console.error(`ensure-appstore-profiles: profile list failed (HTTP ${profRes.status})`);
      process.exit(2);
    }
    const bundleIdByResource = new Map();
    for (const inc of apiRows(profRes, "included")) {
      if (inc.type === "bundleIds") {
        bundleIdByResource.set(inc.id, inc.attributes?.identifier);
      }
    }
    const activeByBundleAndName = new Map();
    for (const row of apiRows(profRes, "data")) {
      const rel = row.relationships?.bundleId?.data?.id;
      const identifier = bundleIdByResource.get(rel);
      const attrs = row.attributes || {};
      if (!identifier || attrs.profileState !== "ACTIVE") continue;
      activeByBundleAndName.set(`${identifier}\0${attrs.name}`, row);
    }

    for (const [bundleId, profileName] of Object.entries(want)) {
      const key = `${bundleId}\0${profileName}`;
      const existing = activeByBundleAndName.get(key);
      if (existing) {
        if (REQUIRED_APP_GROUP) {
          let content = existing.attributes?.profileContent;
          if (!content) {
            const fetched = await api("GET", `/v1/profiles/${existing.id}`);
            if (!fetched.ok) {
              console.error(`ensure-appstore-profiles: profile fetch failed for name=${profileName} bundle=${bundleId} (HTTP ${fetched.status}); aborting rather than reusing a profile whose required App Group cannot be verified`);
              process.exit(2);
            }
            content = fetched.parsed?.data?.attributes?.profileContent;
          }
          const groups = content ? profileAppGroups(content) : null;
          if (groups === null) {
            console.error(`ensure-appstore-profiles: cannot read profile content name=${profileName} bundle=${bundleId} even after fetching the profile; reusing ACTIVE profile rather than deleting a profile whose required App Group cannot be proven missing`);
            continue;
          } else if (!carriesGroup(groups, REQUIRED_APP_GROUP)) {
            console.error(`ensure-appstore-profiles: profile name=${profileName} bundle=${bundleId} lacks required App Group ${REQUIRED_APP_GROUP}; deleting and recreating`);
            await api("DELETE", `/v1/profiles/${existing.id}`);
          } else {
            console.error(`ensure-appstore-profiles: reusing ACTIVE profile name=${profileName} bundle=${bundleId}`);
            continue;
          }
        } else {
          console.error(`ensure-appstore-profiles: reusing ACTIVE profile name=${profileName} bundle=${bundleId}`);
          continue;
        }
      }

      const bidRes = await api("GET", `/v1/bundleIds?filter[identifier]=${encodeURIComponent(bundleId)}&limit=5`);
      if (!bidRes.ok) {
        console.error(`ensure-appstore-profiles: bundleId lookup failed for ${bundleId} (HTTP ${bidRes.status})`);
        process.exit(2);
      }
      const bundleRow = apiRows(bidRes, "data").find((r) => r.attributes?.identifier === bundleId);
      if (!bundleRow) {
        console.error(`ensure-appstore-profiles: bundle id ${bundleId} not registered in App Store Connect`);
        process.exit(2);
      }

      const body = JSON.stringify({
        data: {
          type: "profiles",
          attributes: {
            name: profileName,
            profileType: "IOS_APP_STORE"
          },
          relationships: {
            bundleId: { data: { type: "bundleIds", id: bundleRow.id } },
            certificates: { data: [{ type: "certificates", id: distCertId }] }
          }
        }
      });
      const created = await api("POST", "/v1/profiles", body);
      if (!created.ok) {
        const err = (created.parsed.errors || [])[0] || {};
        console.error(
          `ensure-appstore-profiles: create failed for ${bundleId} name=${profileName} (HTTP ${created.status} ${err.code || err.title || ""})`
        );
        process.exit(2);
      }
      // Post-creation validation: a fresh profile must carry the required App
      // Group.  App Groups come from the App ID on the Apple Developer Portal;
      // if the App ID lacks the group, no profile created against it can carry
      // it either.  Fail with an actionable message instead of silently
      // shipping a profile that cannot sign for the target entitlements.
      if (REQUIRED_APP_GROUP) {
        const createdProfile = created.parsed?.data;
        const createdContent = createdProfile?.attributes?.profileContent;
        const createdGroups = createdContent ? profileAppGroups(createdContent) : null;
        if (createdGroups === null) {
          console.error(
            `ensure-appstore-profiles: cannot read content of created profile name=${profileName} bundle=${bundleId}; aborting`
          );
          process.exit(2);
        }
        if (!carriesGroup(createdGroups, REQUIRED_APP_GROUP)) {
          console.error(
            `ensure-appstore-profiles: created profile name=${profileName} bundle=${bundleId} lacks required App Group ${REQUIRED_APP_GROUP}.  Add App Group ${REQUIRED_APP_GROUP} to the App ID ${bundleId} on the Apple Developer Portal, then re-run.`
          );
          process.exit(2);
        }
      }
      console.error(`ensure-appstore-profiles: created profile name=${profileName} bundle=${bundleId}`);
    }
    process.exit(0);
  }

  // ensure-standing-testers <appleId> [buildVersion]
  //
  // The fleet's standing TestFlight testers (asc-standing-testers skill) must
  // sit in an EXTERNAL beta group of every fleet iOS app and get each new
  // build.  The emails come from ASC_STANDING_TESTERS (comma/space separated,
  // a GitHub secret), never from a file in this public repo, and are printed
  // masked only.  Idempotent: reuses the external group, existing tester
  // records and existing group/build links.  Only ever ADDS the listed
  // emails; never removes or invites anyone else.  When the build needs Beta
  // App Review for external testing it submits it (real submission, nothing
  // faked) and reports Apple's error verbatim if the app record is missing
  // review data.
  //
  // Exit codes: 0 everything in place | 3 partial (warnings printed) |
  // 2 usage / config error.  The ship workflow treats non-zero as a loud
  // warning and never fails the TestFlight ship on it.
  if (method === "ensure-standing-testers") {
    const appId = String(path || "").trim();
    const wantBuild = String(body || "").trim();
    const prefix = "standing-testers";
    // Hand-written parse, not zod: see ensure-appstore-profiles above.
    const EMAIL_RE = /^[^\s@,]+@[^\s@,]+\.[^\s@,]+$/;
    const raw = String(process.env.ASC_STANDING_TESTERS || "");
    const emails = [...new Set(raw.split(/[\s,;]+/).map((e) => e.trim().toLowerCase()).filter(Boolean))];
    const mask = maskEmail;
    if (!/^\d+$/.test(appId)) {
      console.error(`${prefix}: usage: node asc-api.mjs ensure-standing-testers <appleId> [buildVersion]`);
      process.exit(2);
    }
    if (!emails.length) {
      console.error(`${prefix}: ASC_STANDING_TESTERS is empty; set the repo secret to the standing tester emails`);
      process.exit(2);
    }
    const bad = emails.filter((e) => !EMAIL_RE.test(e));
    if (bad.length) {
      console.error(`${prefix}: ASC_STANDING_TESTERS has ${bad.length} malformed entr${bad.length === 1 ? "y" : "ies"}; nothing changed`);
      process.exit(2);
    }
    if (emails.length > 5) {
      console.error(`${prefix}: ASC_STANDING_TESTERS lists ${emails.length} emails; the standing list is three.  Refusing to invite`);
      process.exit(2);
    }
    const rows = ascRows;
    const errText = ascErrorText;
    let warnings = 0;
    const warn = (msg) => { warnings += 1; console.error(`${prefix}: WARNING ${msg}`); };

    // 1) External beta group: reuse "Public Beta" or the first external group;
    //    create a private "Public Beta" (public link off) only when none exists.
    const groupsRes = await api("GET", `/v1/apps/${appId}/betaGroups?limit=200&fields[betaGroups]=name,isInternalGroup,publicLinkEnabled`);
    if (!groupsRes.ok) {
      console.error(`${prefix}: beta group list failed (${errText(groupsRes)})`);
      process.exit(3);
    }
    const external = rows(groupsRes).filter((g) => g.attributes?.isInternalGroup === false);
    let group = external.find((g) => g.attributes?.name === "Public Beta") || external[0];
    if (group) {
      console.error(`${prefix}: reusing external group "${group.attributes?.name}" id=${group.id} publicLink=${group.attributes?.publicLinkEnabled ? "on" : "off"}`);
    } else {
      const created = await api("POST", "/v1/betaGroups", JSON.stringify({
        data: {
          type: "betaGroups",
          attributes: { name: "Public Beta" },
          relationships: { app: { data: { type: "apps", id: appId } } }
        }
      }));
      if (!created.ok) {
        console.error(`${prefix}: could not create external group "Public Beta" (${errText(created)})`);
        process.exit(3);
      }
      group = created.parsed.data;
      console.error(`${prefix}: created external group "Public Beta" id=${group.id} (public link off)`);
    }

    // 2) Testers: add each standing email to the group, reusing tester records.
    const inGroupRes = await ascAllRows({ api, url: `/v1/betaGroups/${group.id}/betaTesters?limit=200&fields[betaTesters]=email` });
    if (!inGroupRes.ok) {
      warn(`could not list testers in group "${group.attributes?.name}" (${inGroupRes.error}); not re-adding anyone`);
      process.exit(3);
    }
    const inGroup = new Set(inGroupRes.rows.map((t) => String(t.attributes?.email || "").toLowerCase()));
    for (const email of emails) {
      if (inGroup.has(email)) {
        console.error(`${prefix}: ${mask(email)} already in group`);
        continue;
      }
      const added = await addTesterToGroup({ api, appId, groupId: group.id, email, createFirst: true });
      const res = added.res;
      const existing = added.existing;
      if (res.ok || res.status === 204) {
        console.error(`${prefix}: added ${mask(email)} to group (${existing ? "existing tester" : "new tester"})`);
      } else {
        warn(`could not add ${mask(email)} to group (${errText(res)})`);
      }
    }

    // 2b) Internal group: NOT created here.  Owner directive 2026-10-18/19:
    //     public external testing only, so a ship must not re-create the
    //     internal "Internal Testers" group.  The creation helper was removed
    //     with it: this repo has no internal-testing flow.

    // 2c) Internal groups that DO exist: delete them.  Owner directive
    //     2026-10-18 ("delete internal group if that isn't problem to do")
    //     made automatic 2026-10-19 ("do the same for all other apps too and
    //     make that automatic").  A group deleted here only ends its access to
    //     the builds; it never deletes the testers from TestFlight.  Failure
    //     to delete warns instead of failing the sync.
    await deleteInternalGroups({
      api,
      appId,
      log: (m) => console.error(`${prefix}: ${m}`),
      warn
    });

    // 3) Build: the given CFBundleVersion, else the newest upload.
    const buildQuery = wantBuild
      ? `/v1/builds?filter[app]=${appId}&filter[version]=${encodeURIComponent(wantBuild)}&limit=5`
      : `/v1/builds?filter[app]=${appId}&sort=-uploadedDate&limit=1`;
    const buildRes = await api("GET", buildQuery);
    const build = rows(buildRes)[0];
    if (!build) {
      warn(`no build found for app ${appId}${wantBuild ? ` version ${wantBuild}` : ""} (${buildRes.ok ? "empty" : errText(buildRes)})`);
      process.exit(3);
    }
    const buildLabel = `build ${build.attributes?.version} id=${build.id}`;
    if (build.attributes?.processingState !== "VALID") {
      warn(`${buildLabel} processingState=${build.attributes?.processingState}; not distributing yet`);
      process.exit(3);
    }
    const link = await api("POST", `/v1/betaGroups/${group.id}/relationships/builds`,
      JSON.stringify({ data: [{ type: "builds", id: build.id }] }));
    if (link.ok || link.status === 204) {
      console.error(`${prefix}: ${buildLabel} assigned to group "${group.attributes?.name}"`);
      // Independently verify the assignment took: Apple forbids reading a
      // build's betaGroups (403 FORBIDDEN_ERROR, observed 2026-10-26), so read
      // the group's builds (documented GET /v1/betaGroups/{id}/builds).
      const inGroup = await ascAllRows({ api, url: `/v1/betaGroups/${group.id}/builds?limit=200&fields[builds]=version` });
      if (!inGroup.ok) {
        warn(`could not verify ${buildLabel} in group "${group.attributes?.name}" (${inGroup.error}); the assignment POST already succeeded`);
      } else if (inGroup.rows.some((b) => b.id === build.id)) {
        console.error(`${prefix}: verified ${buildLabel} is in group "${group.attributes?.name}"`);
      } else {
        warn(`${buildLabel} is not in group "${group.attributes?.name}" after a successful assignment POST; external testers cannot see it`);
      }
    } else {
      warn(`could not assign ${buildLabel} to group (${errText(link)})`);
    }

    // 4) Beta App Review: external testers only get a build Apple approved.
    const detail = await api("GET", `/v1/builds/${build.id}/buildBetaDetail`);
    if (!detail.ok) {
      warn(`could not read buildBetaDetail for ${buildLabel} (${errText(detail)}); Beta App Review submission skipped`);
      process.exit(3);
    }
    const ext = detail.parsed?.data?.attributes?.externalBuildState || "unknown";
    console.error(`${prefix}: ${buildLabel} externalBuildState=${ext}`);
    if (ext === "READY_FOR_BETA_SUBMISSION") {
      const sub = await api("POST", "/v1/betaAppReviewSubmissions", JSON.stringify({
        data: { type: "betaAppReviewSubmissions", relationships: { build: { data: { type: "builds", id: build.id } } } }
      }));
      if (sub.ok) {
        console.error(`${prefix}: submitted ${buildLabel} for Beta App Review; testers are notified when Apple approves`);
      } else {
        const errs = (sub.parsed?.errors || []).map((e) => `${e.code || ""}: ${e.detail || e.title || ""}`).join(" | ");
        warn(`Beta App Review submission failed (HTTP ${sub.status}) ${errs}.  Fill the TestFlight Test Information (beta app description, feedback email, review contact) in App Store Connect for app ${appId}`);
      }
    } else if (["BETA_REJECTED", "MISSING_EXPORT_COMPLIANCE", "PROCESSING_EXCEPTION", "EXPIRED"].includes(ext)) {
      warn(`${buildLabel} cannot reach external testers (externalBuildState=${ext})`);
    }

    console.error(`${prefix}: done (${emails.length} standing tester(s), ${warnings} warning(s))`);
    process.exit(warnings ? 3 : 0);
  }

  if (method === "ensure-tf-ready") {
    const bundleId = path;
    const wantBuildVersion = body;
    const wantMarketing = arg4;
    const appleIdHint = String(arg5 || process.env.ASC_APPLE_ID || "").trim();
    if (!bundleId || !wantBuildVersion) {
      console.error("Usage: node asc-api.mjs ensure-tf-ready <bundleId> <buildVersion> [marketingVersion] [appleId]");
      console.error("  <buildVersion> is CFBundleVersion (CURRENT_PROJECT_VERSION) of the build");
      console.error("  this run uploaded. It is required: without it there is no way to tell the");
      console.error("  new build from the previous ship, and ASC has no record of the new build");
      console.error("  for the first minutes after upload.");
      process.exit(2);
    }

    const totalTimeoutSec = (() => {
      const raw = process.env.IOS_TF_READY_TIMEOUT_SEC;
      const n = raw ? parseInt(raw, 10) : NaN;
      return Number.isFinite(n) && n > 0 ? n : 900;
    })();
    const deadline = Date.now() + totalTimeoutSec * 1000;
    const POLL_MS = 15000;
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

    const { appId, appsStatus } = await resolveAscAppId(bundleId, appleIdHint, "ensure-tf-ready");
    if (!appId) {
      console.error(`ensure-tf-ready: app not found for bundle (HTTP ${appsStatus})`);
      process.exit(2);
    }

    // ---- Phase A: discovery. Poll until the uploaded build has an ASC record.
    let query = `/v1/builds?filter[app]=${appId}&filter[version]=${encodeURIComponent(wantBuildVersion)}`;
    if (wantMarketing) {
      query += `&filter[preReleaseVersion.version]=${encodeURIComponent(wantMarketing)}`;
    }
    query += "&limit=2&include=buildBetaDetail,preReleaseVersion";

    let build = null;
    let attempt = 0;
    let transientErrors = 0;
    while (Date.now() < deadline) {
      attempt++;
      const res = await api("GET", query);
      if (!res.ok) {
        // A rate-limit or a 5xx is exactly what a ~60-poll loop against a
        // third-party API should expect, and the whole export-compliance fix
        // hangs off this loop -- so one transient blip must not abandon it.
        // Genuine client errors (400/401/403/404) still fail fast.
        if (res.status === 429 || res.status >= 500) {
          transientErrors++;
          console.error(`ensure-tf-ready: discovery query transient HTTP ${res.status} (attempt ${attempt}); retrying`);
          await sleep(POLL_MS);
          continue;
        }
        console.error(`ensure-tf-ready: discovery query failed (HTTP ${res.status})`);
        process.exit(2);
      }
      const rows = res.parsed.data || [];
      if (rows.length > 1) {
        console.error(`ensure-tf-ready: ${rows.length} builds match version ${wantBuildVersion} -- ambiguous, refusing to guess`);
        process.exit(2);
      }
      if (rows.length === 1) {
        build = rows[0];
        build.__included = res.parsed.included || [];
        console.error(`ensure-tf-ready: discovered build ${wantBuildVersion} after ${attempt} attempt(s)`);
        break;
      }
      console.error(`ensure-tf-ready: build ${wantBuildVersion} not visible yet (attempt ${attempt}); waiting`);
      await sleep(POLL_MS);
    }

    if (!build) {
      // Name what IS present, so the log answers "then what did ASC have?".
      let newest = "unknown";
      try {
        const probe = await api("GET", `/v1/builds?filter[app]=${appId}&sort=-uploadedDate&limit=1`);
        newest = probe.parsed?.data?.[0]?.attributes?.version || "none";
      } catch { /* diagnostic only */ }
      console.error(
        `ensure-tf-ready: build version ${wantBuildVersion} never appeared for ${bundleId} within ${totalTimeoutSec}s; ` +
        `newest present is ${newest}. Export compliance was NOT declared on the build this run uploaded.` +
        (transientErrors ? ` (${transientErrors} transient API error(s) during discovery)` : "")
      );
      console.log(JSON.stringify({
        ok: false, wanted: wantBuildVersion, newestPresent: newest,
        discoveryTimedOut: true, transientErrors
      }));
      process.exit(4);
    }

    const buildId = build.id;
    const version = build.attributes?.version;
    const enc = build.attributes?.usesNonExemptEncryption;
    const beta = (build.__included || []).find((x) => x.type === "buildBetaDetails")?.attributes || {};
    console.error(`ensure-tf-ready: build=${version} id=${buildId} enc=${enc} internal=${beta.internalBuildState || "unknown"}`);

    // ---- Phase B: export compliance, on the DISCOVERED build.
    if (enc !== false) {
      const patch = await api("PATCH", `/v1/builds/${buildId}`, JSON.stringify({
        data: { type: "builds", id: buildId, attributes: { usesNonExemptEncryption: false } }
      }));
      if (!patch.ok) {
        console.error(`ensure-tf-ready: compliance patch failed HTTP ${patch.status}`);
        process.exit(2);
      }
      console.error("ensure-tf-ready: declared usesNonExemptEncryption=false");
    }

    // ---- Phase B2: TestFlight "What to Test". Before the readiness wait, so a
    // Phase C timeout cannot lose the notes. Never fails the caller.
    try {
      await setWhatToTest({ api, buildId, appId, marketing: wantMarketing });
    } catch (err) {
      console.error(`ensure-tf-ready: release-notes step failed (non-fatal): ${err && err.message ? err.message : err}`);
    }

    // ---- Phase C: readiness, drawing from the same overall deadline. Always
    // polls at least once: if discovery consumed nearly the whole budget, a
    // zero-poll "timed out" line would be misleading, and by this point the
    // compliance PATCH (the part that actually matters) has already landed.
    let pollNo = 0;
    while (pollNo === 0 || Date.now() < deadline) {
      pollNo++;
      const again = await api("GET", `/v1/builds/${buildId}?include=buildBetaDetail`);
      const attrs = again.parsed?.data?.attributes || {};
      const detail = readExactBuildBetaDetail(again, buildId);
      if (!detail) {
        if (again.ok && again.parsed?.data?.type === "builds" && again.parsed.data.id === buildId && attrs.processingState === "PROCESSING") {
          await sleep(POLL_MS);
          continue;
        }
        console.error("ensure-tf-ready: exact build beta detail could not be verified");
        console.log(JSON.stringify({ ok: false, buildId, version, externalInstallPath: null }));
        process.exit(6);
      }
      const state = detail.internalBuildState || "";
      console.error(`ensure-tf-ready: poll ${pollNo} enc=${attrs.usesNonExemptEncryption} internal=${state}`);
      if (state === "IN_BETA_TESTING" || state === "READY_FOR_BETA_TESTING") {
        const externalBuildState = detail.externalBuildState || null;
        const readiness = await externalBuildReadiness({ api, appId, buildId, externalBuildState });
        console.error(`ensure-tf-ready: external=${externalBuildState || "unknown"} ${readiness.reason}`);
        console.log(JSON.stringify({
          ok: readiness.rc === 0,
          buildId,
          version,
          internalBuildState: state,
          externalBuildState,
          usesNonExemptEncryption: attrs.usesNonExemptEncryption,
          externalInstallPath: readiness.rc === 6 ? null : readiness.rc === 0,
          readiness
        }));
        process.exit(readiness.rc);
      }
      await sleep(POLL_MS);
    }
    console.error("ensure-tf-ready: timed out waiting for IN_BETA_TESTING (upload may still be processing)");
    console.log(JSON.stringify({ ok: false, buildId, version, timedOut: true }));
    process.exit(3);
  }

  const url = path.startsWith("http") ? path : `https://api.appstoreconnect.apple.com${path}`;
  const res = await fetch(url, {
    method,
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json"
    },
    body: body ? body : undefined
  });
  const text = await res.text();
  console.error(`HTTP ${res.status}`);
  console.log(text);
  if (!res.ok) process.exit(2);
}

// Run only when invoked as a script, so a test can import the helpers above.
if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  main().catch((err) => {
    console.error(String(err && err.stack ? err.stack : err));
    process.exit(1);
  });
}
