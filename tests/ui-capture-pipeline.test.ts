import { describe, expect, it } from "vitest";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

/**
 * The screenshot pipeline asserts what it captures (K4).
 *
 * The repository shipped a capture pipeline and no assertions.  The UI
 * tests took pictures, attached them to the result bundle, and compared
 * them against a baseline that was not in the checkout:  both Baselines
 * folders held nothing but a .gitkeep.  Every comparison therefore took
 * the "no baseline" path, and that path skipped the test, so a surface
 * that rendered wrong could not fail a build.
 *
 * These checks pin the contract of that pipeline so it cannot quietly go
 * back to capturing without asserting:
 *
 *  - the capture helper fails a run on a missing surface, an empty
 *    capture, a blank canvas and a surface that does not show what it is
 *    supposed to show,
 *  - the helper never skips a capture it did not compare, because a skip
 *    is a green build that proves nothing,
 *  - every capture in the suite names the content it has to show,
 *  - the Baselines folders the pipeline reads are wired into the test
 *    targets, so a baseline that is recorded is a baseline that is found,
 *    and a baseline in the folder is a baseline the suite captures.
 *
 * They run on the Linux verify job:  pure Node, no Xcode, no simulator.
 */

const ROOT = join(__dirname, "..");
const read = (rel: string): string => readFileSync(join(ROOT, rel), "utf8");

const HELPER = "ios/UITests/Support/SnapshotAssert.swift";

interface Capture {
  file: string;
  name: string;
  expects: string[];
  declaresExpects: boolean;
}

/** The Swift files of a UI test directory, Support included. */
function swiftFilesIn(dir: string): string[] {
  const entries = readdirSync(join(ROOT, dir), { withFileTypes: true });
  const files = entries
    .filter((entry) => entry.isFile() && entry.name.endsWith(".swift"))
    .map((entry) => dir + "/" + entry.name);
  const support = dir + "/Support";
  if (existsSync(join(ROOT, support))) {
    for (const entry of readdirSync(join(ROOT, support))) {
      if (entry.endsWith(".swift")) files.push(support + "/" + entry);
    }
  }
  return files.sort();
}

/** The body of one assertSnapshot or assertCapture call. */
function callBody(source: string, from: number): string {
  let depth = 1;
  let end = from;
  while (end < source.length && depth > 0) {
    const character = source[end];
    if (character === "(") depth += 1;
    if (character === ")") depth -= 1;
    end += 1;
  }
  return source.slice(from, end - 1);
}

/** Every asserted capture in a Swift file. */
function capturesIn(rel: string): Capture[] {
  const source = read(rel);
  const found: Capture[] = [];
  const call = /assert(?:Snapshot|Capture)\s*\(/g;
  let match: RegExpExecArray | null;
  while ((match = call.exec(source)) !== null) {
    const body = callBody(source, match.index + match[0].length);
    const name = body.match(/"([^"]+)"/)?.[1] ?? "";
    const declared = /expects:\s*\[/.test(body);
    const expects = declared
      ? [...(body.match(/expects:\s*\[([^\]]*)\]/)?.[1] ?? "").matchAll(/"([^"]*)"/g)].map(
          (found) => found[1] ?? "",
        )
      : [];
    found.push({ file: rel, name, expects, declaresExpects: declared });
  }
  return found;
}

const iosCaptures = swiftFilesIn("ios/UITests")
  .flatMap(capturesIn)
  .filter((capture) => capture.file !== HELPER);
const macCaptures = swiftFilesIn("ios/MacUITests")
  .flatMap(capturesIn)
  .filter((capture) => capture.file !== HELPER);
const everyCapture = [...iosCaptures, ...macCaptures];

/** The block of a YAML mapping that starts at a key of the given name. */
function yamlBlock(yml: string, key: string): string {
  const lines = yml.split("\n");
  const start = lines.findIndex((line) => line === "  " + key + ":");
  if (start === -1) return "";
  const rest = lines.slice(start + 1);
  const end = rest.findIndex((line) => /^ {2}\S/.test(line));
  return (end === -1 ? rest : rest.slice(0, end)).join("\n");
}

describe("the capture helper asserts instead of stepping over a broken surface", () => {
  const helper = read(HELPER);

  it("fails the run when the surface is missing", () => {
    expect(helper).toContain("the surface does not exist");
  });

  it("fails the run when the capture is empty", () => {
    expect(helper).toContain("the capture is empty");
  });

  it("fails the run when the capture is a blank canvas", () => {
    expect(helper).toContain("the capture is a blank canvas");
  });

  it("fails the run when the surface does not show what it has to show", () => {
    expect(helper).toContain("does not show");
  });

  it("never skips a capture it did not compare", () => {
    // A skip leaves the rest of the test unrun and reports a state that was
    // never looked at as a state that passed.  The pipeline reports the
    // gap instead, and the capture is asserted either way.
    expect(helper).not.toContain("XCTSkip(");
  });

  it("keeps the baseline comparison for the surfaces that have a baseline", () => {
    expect(helper).toContain("Baselines/");
    expect(helper).toContain("snapshotTolerance");
    expect(helper).toContain("differs from its baseline");
  });
});

describe("every capture names the content it has to show", () => {
  it("asserts a capture on the iOS surface and on the macOS surface", () => {
    expect(iosCaptures.length).toBeGreaterThan(0);
    expect(macCaptures.length).toBeGreaterThan(0);
  });

  it.each(everyCapture.map((capture) => [capture.file + ": " + capture.name, capture] as const))(
    "%s declares the content the surface has to show",
    (_label, capture) => {
      expect(capture.declaresExpects, "the capture declares no expected content").toBe(true);
      expect(capture.expects.length).toBeGreaterThan(0);
      expect(capture.name).toMatch(/^[a-z0-9-]+$/);
    },
  );

  it("names every surface once", () => {
    const names = everyCapture.map((capture) => capture.name);
    expect([...new Set(names)].sort()).toEqual([...names].sort());
  });
});

describe("the capture helper sees a row that is covered", () => {
  const helper = read(HELPER);

  it("fails the run when the row is covered by another view", () => {
    // A row under a cover is still in the accessibility tree, so the
    // failure has to say that the pixels are gone rather than that the
    // row is missing.
    expect(helper).toContain("another view is drawn over it");
  });

  it("keeps the presence check and says what it cannot see", () => {
    // Presence in the tree is not the pixels, and the helper says so
    // where a reader of it will find it.
    expect(helper).toContain("presence in the accessibility tree");
  });

  it("says that a cover outside the tree is a cover it cannot see", () => {
    // The check finds a cover that is in the surface's accessibility
    // tree.  A cover outside the tree is not found, and the helper says
    // so where a reader of it will find it, instead of claiming a
    // capture is clear when it has not looked at every pixel.
    expect(helper).toContain("in the surface's accessibility tree");
    expect(helper).toContain("cannot see");
  });

  it("says the fixture's cover is deliberately discoverable", () => {
    // The fixture's cover is in the tree on purpose, so the detection
    // path the capture uses is the one a real cover takes.  A cover
    // outside the tree is a case a tree-based check cannot see.
    const fixture = read("ios/App/Services/DebugOverlayFixture.swift");
    expect(fixture).toContain("deliberately in the accessibility tree");
    expect(fixture).toContain("cannot see");
  });

  it("answers with a value the suite can ask about", () => {
    // The assessment is a value and not a failure, so a test can ask the
    // surface what it found and decide for itself.
    expect(helper).toContain("enum SnapshotVisibility");
    expect(helper).toContain("func snapshotVisibility(");
  });

  it("wires the fixture that covers a row", () => {
    expect(read("ios/App/Services/DebugLaunch.swift")).toContain("-ClutchOverlayFixture");
    const fixture = read("ios/App/Services/DebugOverlayFixture.swift");
    expect(fixture).toContain("snapshot-overlay-fixture");
    expect(existsSync(join(ROOT, "ios/App/Services/SnapshotVisibility.swift"))).toBe(true);
    expect(existsSync(join(ROOT, "ios/App/Services/DebugOverlayFixture.swift"))).toBe(true);
  });

  it("covers a row in the suite that reads it as covered", () => {
    const suite = read("ios/UITests/ClutchSnapshotOcclusionUITests.swift");
    expect(suite).toContain("-ClutchOverlayFixture");
    expect(suite).toContain(".occluded");
    expect(suite).toContain(".visible");
  });
});

describe("the Baselines folders are wired into the test targets", () => {
  const yml = read("ios/project.yml");

  it("ships the iOS Baselines folder to the UI test target", () => {
    const block = yamlBlock(yml, "ClutchUITests");
    expect(block).toContain("path: UITests/Baselines");
    expect(block).toContain("type: folder");
    expect(block).toContain("buildPhase: resources");
  });

  it("ships the macOS Baselines folder to the Mac UI test target", () => {
    const block = yamlBlock(yml, "ClutchMacUITests");
    expect(block).toContain("path: MacUITests/Baselines");
    expect(block).toContain("type: folder");
    expect(block).toContain("buildPhase: resources");
  });

  it("has both folders in the checkout", () => {
    expect(existsSync(join(ROOT, "ios/UITests/Baselines"))).toBe(true);
    expect(existsSync(join(ROOT, "ios/MacUITests/Baselines"))).toBe(true);
  });

  it("holds no baseline the suite does not capture", () => {
    const names = new Set(everyCapture.map((capture) => capture.name));
    for (const dir of ["ios/UITests/Baselines", "ios/MacUITests/Baselines"]) {
      for (const entry of readdirSync(join(ROOT, dir))) {
        if (!entry.endsWith(".png")) continue;
        const name = entry.replace(/\.png$/, "");
        expect([...names], dir + "/" + entry + " is not captured by the suite").toContain(name);
      }
    }
  });
});
