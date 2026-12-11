import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

// The token layer is the one file allowed to hold a design literal:  it is
// where the roles live, and the guard exempts it by name.
const THEME = "ios/App/Design/ClutchTheme.swift";

// A fixed font size, in any of its spellings.
const FIXED_FONT = /\.system\(\s*size:\s*[0-9]+(?:\.[0-9]+)?[^)]*\)/g;

// The two sites where a fixed size is the right answer.  Both are glyphs:
// a picture, not text.  A glyph that tracked Dynamic Type would grow past
// the card it sits in, so these two keep their size on purpose and the
// comment at each site says so.
const DELIBERATE_GLYPHS = [
  { path: "ios/App/Views/HostGateView.swift", literal: ".system(size: 44, weight: .regular)" },
  { path: "ios/App/Views/ChatView.swift", literal: ".system(size: 36, weight: .regular)" },
];

/** Every tracked Swift file under a directory, sorted, relative to the root. */
function trackedSwiftFiles(dir: string): string[] {
  return execFileSync("git", ["ls-files", "-z", dir], { cwd: ROOT, encoding: "utf8" })
    .split("\0")
    .filter(Boolean)
    .filter((path) => path.endsWith(".swift") && path !== THEME)
    .sort();
}

/** Every fixed font size in a file, normalized. */
function fixedFonts(path: string): string[] {
  const text = readFileSync(join(ROOT, path), "utf8");
  return [...text.matchAll(FIXED_FONT)].map((m) => m[0].replace(/\s+/g, " ").trim());
}

/**
 * The surfaces draw text with the token layer's roles.
 *
 * The design system carries one role per concept, and every role is a
 * semantic text style, so text tracks Dynamic Type.  A fixed point size on
 * a text surface is a frozen size:  it does not move when the owner turns
 * the text size up.
 *
 * This test is the ratchet that keeps it that way.  The guard in
 * design-literal-guard.test.ts budgets the literals that are left, and this
 * one proves what those literals are:  the two glyphs that must keep a fixed
 * size, and nothing else.
 */
describe("the token layer is what the surfaces use", () => {
  it("scans the app and the Mac app", () => {
    const files = trackedSwiftFiles("ios");
    expect(files.length).toBeGreaterThan(40);
    expect(files).toContain("ios/App/Views/ThreadSidebar.swift");
    expect(files).toContain("ios/App/Views/SessionsView.swift");
    expect(files).toContain("ios/App/Views/ChatView.swift");
    expect(files).toContain("ios/App/Views/FleetRecallView.swift");
    expect(files).toContain("ios/Mac/ChatViewMac.swift");
    expect(files).toContain("ios/Mac/MacChatInputBar.swift");
  });

  it("holds no fixed font size outside the two deliberate glyphs", () => {
    const offenders: string[] = [];

    for (const path of trackedSwiftFiles("ios")) {
      const allowed = DELIBERATE_GLYPHS.filter((g) => g.path === path).map((g) => g.literal);
      for (const literal of fixedFonts(path)) {
        if (!allowed.includes(literal)) {
          offenders.push(`${path}: ${literal}`);
        }
      }
    }

    expect(
      offenders,
      `fixed font sizes outside the deliberate glyphs:\n${offenders.join("\n")}`,
    ).toEqual([]);
  });

  it("keeps the two deliberate glyphs exactly where they are", () => {
    for (const glyph of DELIBERATE_GLYPHS) {
      const found = fixedFonts(glyph.path);
      expect(found, `${glyph.path} no longer holds ${glyph.literal}`).toContain(glyph.literal);
    }

    // And there is no third one hiding somewhere.
    const total = trackedSwiftFiles("ios").reduce((n, path) => n + fixedFonts(path).length, 0);
    expect(total).toBe(DELIBERATE_GLYPHS.length);
  });

  it("says at each deliberate glyph why the size stays fixed", () => {
    for (const glyph of DELIBERATE_GLYPHS) {
      const text = readFileSync(join(ROOT, glyph.path), "utf8");
      const lines = text.split("\n");
      const at = lines.findIndex((line) => line.includes(glyph.literal));
      expect(at, `${glyph.path} no longer holds ${glyph.literal}`).toBeGreaterThan(-1);

      // The comment sits above the site and says the size is deliberate.
      const above = lines.slice(Math.max(0, at - 4), at).join("\n").toLowerCase();
      expect(above, `${glyph.path} does not explain the fixed size`).toContain("fixed");
      expect(above, `${glyph.path} does not explain the fixed size`).toContain("glyph");
    }
  });

  it("draws the migrated surfaces with the token layer's roles", () => {
    // The role names come from the token layer, so a surface that uses one
    // names a role the layer defines.
    const theme = readFileSync(join(ROOT, THEME), "utf8");
    const roles = new Set(
      [...theme.matchAll(/public static let (\w+)\s*=\s*Font\./g)].map((m) => m[1]!),
    );
    expect(roles.size).toBeGreaterThan(10);

    const migrated = [
      "ios/App/Views/ThreadSidebar.swift",
      "ios/App/Views/SessionsView.swift",
      "ios/App/Views/ChatView.swift",
      "ios/App/Views/FleetRecallView.swift",
      "ios/App/Views/HostsSheet.swift",
      "ios/App/Views/PairingScannerSheet.swift",
      "ios/Mac/ChatViewMac.swift",
      "ios/Mac/MacChatInputBar.swift",
    ];

    for (const path of migrated) {
      const text = readFileSync(join(ROOT, path), "utf8");
      const used = [...text.matchAll(/ClutchFont\.(\w+)/g)].map((m) => m[1]!);
      expect(used.length, `${path} uses no token role`).toBeGreaterThan(0);
      for (const role of used) {
        expect(
          roles.has(role),
          `${path} uses ClutchFont.${role}, which the token layer does not define`,
        ).toBe(true);
      }
    }
  });
});
