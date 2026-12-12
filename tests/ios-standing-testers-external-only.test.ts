import { describe, expect, it, vi } from "vitest";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { deleteInternalGroups, externalBuildReadiness, readExactBuildBetaDetail } from "../scripts/ios-fleet/asc-api.mjs";

const ROOT = join(__dirname, "..");
const read = (rel: string): string => readFileSync(join(ROOT, rel), "utf8");

// Owner directive 2026-10-18/19: TestFlight is public external testing only.
// The ensure-standing-testers sync runs after every ship; it must not
// re-create the internal "Internal Testers" group.  ensureInternalTesterGroup
// itself stays exported for flows that need an internal group on purpose.
describe("standing testers sync is external-only", () => {
  it("never calls ensureInternalTesterGroup from ensure-standing-testers", () => {
    const mjs = read("scripts/ios-fleet/asc-api.mjs");
    const start = mjs.indexOf('method === "ensure-standing-testers"');
    const end = mjs.indexOf('method === "ensure-tf-ready"');
    expect(start).toBeGreaterThan(-1);
    expect(end).toBeGreaterThan(start);
    const branch = mjs.slice(start, end);
    expect(branch).not.toMatch(/await ensureInternalTesterGroup\(/);
  });

  it("has no internal-group creation surface at all", () => {
    // Kody #208 finding 3 resolved by removal (minimum correction): Clutch is
    // external-only and had no consumer of ensureInternalTesterGroup, so the
    // dead helper and any CLI route to it are gone rather than wired up.
    const mjs = read("scripts/ios-fleet/asc-api.mjs");
    expect(mjs).not.toMatch(/ensureInternalTesterGroup/);
    expect(mjs).not.toMatch(/ensure-internal-testers/);
    expect(mjs).not.toMatch(/INTERNAL_GROUP_NAME/);
    const yml = read(".github/workflows/ios-ship.yml");
    expect(yml).not.toMatch(/ensure-internal-testers/);
  });

  it("deletes leftover internal groups during the sync", () => {
    // Owner directive 2026-10-18 ("delete internal group if that isn't
    // problem to do"), made automatic 2026-10-19.  The sync must remove any
    // internal group the old pipeline left behind; deleting a group never
    // deletes the testers themselves.
    const mjs = read("scripts/ios-fleet/asc-api.mjs");
    const start = mjs.indexOf('method === "ensure-standing-testers"');
    const end = mjs.indexOf('method === "ensure-tf-ready"');
    expect(start).toBeGreaterThan(-1);
    expect(end).toBeGreaterThan(start);
    const branch = mjs.slice(start, end);
    expect(branch).toMatch(/await deleteInternalGroups\(/);
    // After assigning the build to the external group, the sync independently
    // verifies membership through the group-side builds read (Apple forbids
    // reading a build's betaGroups).
    expect(branch).toMatch(/\/v1\/betaGroups\/\$\{group\.id\}\/builds/);
    // Standing testers join the external group with createFirst: an email
    // whose only tester record belongs to another app of the team cannot be
    // related to this app's group (409 STATE_ERROR, seen live 2026-10-09),
    // so the external add must create this app's own betaTester record first.
    expect(branch).toMatch(/createFirst: true/);
    expect(mjs).toMatch(/export async function deleteInternalGroups\(/);
    expect(mjs).toMatch(/api\("DELETE", `\/v1\/betaGroups\/\$\{g\.id\}`\)/);
  });
});

// Installability no longer comes from an internal tester count: there is no
// internal group. Readiness is based on exact external approval, assignment,
// and reachability in the same group.
describe("ensure-tf-ready readiness is external-only", () => {
  it("never calls countInternalTesters from ensure-tf-ready", () => {
    const mjs = read("scripts/ios-fleet/asc-api.mjs");
    const start = mjs.indexOf('method === "ensure-tf-ready"');
    expect(start).toBeGreaterThan(-1);
    const branch = mjs.slice(start);
    expect(branch).not.toMatch(/countInternalTesters\(/);
    expect(branch).toMatch(/externalBuildReadiness\(/);
  });



  it("ship-testflight and tf-ready-rc use external-only readiness copy", () => {
    const sh = read("scripts/ios-fleet/ship-testflight.sh");
    const rc = read("scripts/ios-fleet/tf-ready-rc.sh");
    expect(sh).toMatch(/source "\$\{FLEET_DIR\}\/tf-ready-rc\.sh"/);
    expect(sh).not.toMatch(/TestFlight internal testers can install this build/);
    expect(rc).toMatch(/approved and assigned to a reachable external group/);
    expect(rc).not.toMatch(/external install path is live/);
    expect(rc).not.toMatch(/has no internal TestFlight tester/);
  });
});

// Behavior tests against a mock App Store Connect API.  These exercise the
// actual delete/readiness logic against external-group and public-link state,
// not string assertions.
const group = (id, name, internal, publicLink = false) => ({
  id,
  attributes: { name, isInternalGroup: internal, publicLinkEnabled: publicLink }
});
const listRes = (data) => ({ ok: true, status: 200, parsed: { data } });

describe("deleteInternalGroups behavior", () => {
  const logs = [];
  const log = (m) => logs.push(m);
  const warn = (m) => logs.push("WARN " + m);

  it("deletes every internal group and leaves external groups alone", async () => {
    const deleted = [];
    const api = vi.fn(async (method: string, path: string) => {
      if (method === "GET") return listRes([
        group("g-int", "Internal Testers", true),
        group("g-ext", "Public Beta", false)
      ]);
      if (method === "DELETE") { deleted.push(path); return { ok: true, status: 204, parsed: {} }; }
      throw new Error(`unexpected ${method} ${path}`);
    });
    const out = await deleteInternalGroups({ api, appId: "6817951255", log, warn });
    expect(out).toEqual({ deleted: 1, failed: 0 });
    expect(deleted).toEqual(["/v1/betaGroups/g-int"]);
  });

  it("treats an already-gone group (404) as deleted", async () => {
    const api = vi.fn(async (method) =>
      method === "GET" ? listRes([group("g1", "Internal Testers", true)]) : { ok: false, status: 404, parsed: {} });
    const out = await deleteInternalGroups({ api, appId: "6817951255", log, warn });
    expect(out).toEqual({ deleted: 1, failed: 0 });
  });

  it("leaves every group alone for an app outside the external-only set", async () => {
    const api = vi.fn(async () => { throw new Error("must not be called"); });
    const out = await deleteInternalGroups({ api, appId: "6798076688", log, warn });
    expect(out).toEqual({ deleted: 0, failed: 0 });
    expect(api).not.toHaveBeenCalled();
  });

  it("warns instead of throwing when the delete fails", async () => {
    const api = vi.fn(async (method) =>
      method === "GET" ? listRes([group("g1", "Internal Testers", true)]) : { ok: false, status: 500, parsed: { errors: [{ detail: "boom" }] } });
    const out = await deleteInternalGroups({ api, appId: "6817951255", log, warn });
    expect(out).toEqual({ deleted: 0, failed: 1 });
  });
});

it("binds exact external approval to the requested build and its beta-detail relationship", () => {
  const included = { type: "buildBetaDetails", id: "detail-target", attributes: { externalBuildState: "IN_BETA_TESTING" } };
  const old = { ...included, id: "detail-old", attributes: { externalBuildState: "WAITING_FOR_BETA_REVIEW" } };
  const primary = { type: "builds", id: "target", attributes: {}, relationships: { buildBetaDetail: { data: { type: included.type, id: included.id } } } };
  const response = (data: typeof primary | Omit<typeof primary, "relationships"> & { relationships: object }, rows: Array<typeof included>, ok = true) => ({ ok, parsed: { data, included: rows } });
  expect(readExactBuildBetaDetail(response(primary, [old, included]), "target")).toEqual(included.attributes);
  expect(readExactBuildBetaDetail(response({ ...primary, id: "older" }, [included]), "target")).toBeNull();
  expect(readExactBuildBetaDetail(response({ ...primary, relationships: {} }, [included]), "target")).toBeNull();
  expect(readExactBuildBetaDetail(response(primary, [old]), "target")).toBeNull();
  expect(readExactBuildBetaDetail(response(primary, [included, included]), "target")).toBeNull();
  expect(readExactBuildBetaDetail(response(primary, [included], false), "target")).toBeNull();
});

describe("exact external build readiness", () => {
  const current = { appId: "app-1", buildId: "target", externalBuildState: "IN_BETA_TESTING" };
  const build = (id, expired = false, processingState = "VALID") => ({ id, attributes: { expired, processingState } });
  const publicGroup = group("public", "Public Beta", false, true);
  const mock = (groups: Array<{ id: string; attributes: { isInternalGroup?: boolean; publicLinkEnabled: boolean } }>, builds: Record<string, ReturnType<typeof build>[]>, testers: Array<{ id: string; attributes: { email: string } }> = []) => vi.fn(async (method: string, path: string) => {
    expect(method).toBe("GET");
    if (path.includes("/apps/")) return listRes(groups);
    if (path.includes("/builds")) return listRes(builds[path.split("/")[3]] || []);
    if (path.includes("/betaTesters")) return listRes(testers);
    throw new Error("Unexpected fixture route");
  });

  it("ignores the old build's public link when the target is pending review", async () => {
    const api = mock([publicGroup], { public: [build("older")] });
    expect(await externalBuildReadiness({ ...current, api, externalBuildState: "WAITING_FOR_BETA_REVIEW" })).toMatchObject({ rc: 7 });
    expect(api).not.toHaveBeenCalled();
  });

  it("ignores the old build's link when the target is approved but not assigned", async () => {
    const api = mock([publicGroup], { public: [build("older")] });
    expect(await externalBuildReadiness({ ...current, api })).toMatchObject({ rc: 8 });
    expect(api).toHaveBeenCalledWith("GET", expect.stringContaining("/v1/betaGroups/public/builds?"));
  });

  it("accepts the exact approved, valid, unexpired build in the public group", async () => {
    const api = mock([publicGroup], { public: [build("older"), build("target")] });
    expect(await externalBuildReadiness({ ...current, api })).toMatchObject({ rc: 0, groupId: "public" });
  });

  it("cannot combine membership in one group with a different group's public link", async () => {
    const api = mock([publicGroup, group("empty", "Empty", false)], { public: [build("older")], empty: [build("target")] });
    expect(await externalBuildReadiness({ ...current, api })).toMatchObject({ rc: 5 });
  });

  it("accepts testers in the assigned external group without a public link", async () => {
    const api = mock([group("named", "Named Beta", false)], { named: [build("target")] }, [{ id: "tester", attributes: { email: "tester@example.invalid" } }]);
    expect(await externalBuildReadiness({ ...current, api })).toMatchObject({ rc: 0, groupId: "named" });
  });

  it.each([build("target", true), build("target", false, "PROCESSING")])("rejects an expired or invalid exact build", async (target) => {
    const api = mock([publicGroup], { public: [target] });
    expect(await externalBuildReadiness({ ...current, api })).toMatchObject({ rc: 8 });
  });

  it("never assumes groups with missing internal flags are external or an unreadable assignment means ready", async () => {
    const noFlag = mock([{ id: "unknown", attributes: { publicLinkEnabled: true } }], { unknown: [build("target")] });
    expect(await externalBuildReadiness({ ...current, api: noFlag })).toMatchObject({ rc: 6 });
    const error = vi.fn(async (method: string, path: string) => path.includes("/apps/") ? listRes([publicGroup]) : { ok: false, status: 500, parsed: {} });
    expect(await externalBuildReadiness({ ...current, api: error })).toMatchObject({ rc: 6 });
  });
});
