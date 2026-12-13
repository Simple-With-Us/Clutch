import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

/**
 * H1: the push entitlement is the code half of the Live Activity relay.
 * The credentials half lives in Infisical and is not this test's business:
 * the relay stays inert until APNS_KEY_ID, APNS_TEAM_ID and
 * APNS_KEY_P8_BASE64 exist, so this file only holds the entitlement the
 * signed app must carry for a background push to be possible at all.
 */

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const ENTITLEMENTS = readFileSync(
  join(ROOT, "ios", "Clutch.entitlements"),
  "utf8",
);
const YML = readFileSync(join(ROOT, "ios", "project.yml"), "utf8");

describe("the push entitlement reaches the signed app", () => {
  it("declares aps-environment in the app entitlements", () => {
    expect(ENTITLEMENTS).toContain("<key>aps-environment</key>");
  });

  it("keeps the shared App Group the widgets read", () => {
    expect(ENTITLEMENTS).toContain("group.codes.clutch.ios");
  });

  it("is the entitlements file the iOS target signs with", () => {
    expect(YML).toContain("CODE_SIGN_ENTITLEMENTS: Clutch.entitlements");
  });
});
