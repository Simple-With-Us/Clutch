import { describe, expect, it } from "vitest";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

/**
 * The accent colour and the launch screen are build settings and an asset
 * name, and no Swift test target reaches build settings.  The check is a Node
 * test:  it reads ios/project.yml and the committed
 * ios/Clutch.xcodeproj/project.pbxproj and holds both to one contract.
 *
 * ios/project.yml is the source XcodeGen reads.  The committed pbxproj is the
 * copy the owner opens in Xcode without running XcodeGen first, and the
 * Info.plist it names is the one the app ships, so a change that lands in
 * one and not the other is a build that ships one thing and an Xcode that
 * shows another.  That drift is what this test exists to fail on.
 */

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const YML = readFileSync(join(ROOT, "ios", "project.yml"), "utf8");
const PBXPROJ = readFileSync(join(ROOT, "ios", "Clutch.xcodeproj", "project.pbxproj"), "utf8");

/** The build setting that names the accent colour of the app. */
const ACCENT_SETTING = "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME";

/** The accent colour set the app ships. */
const ACCENT_COLOR = "AccentColor";

/** The asset catalog the app compiles. */
const CATALOG = join(ROOT, "ios", "Assets.xcassets");

/** The app targets: the iOS app and the macOS app. */
const APP_TARGETS = ["Clutch", "Clutch macOS"];

/** The number of leading spaces on a line. */
function indentOf(line: string): number {
  return line.length - line.trimStart().length;
}

/**
 * The lines under a key in a block of lines, where the key sits at the given
 * indent.  A sibling at the same indent ends the block.
 */
function blockUnder(lines: string[], indent: number, key: string): string[] {
  const start = lines.findIndex(
    (line) => indentOf(line) === indent && line.trim() === key + ":",
  );
  if (start === -1) return [];
  const out: string[] = [];
  for (let i = start + 1; i < lines.length; i++) {
    const line = lines[i];
    if (line.trim() === "") continue;
    if (indentOf(line) <= indent) break;
    out.push(line);
  }
  return out;
}

/** The targets section of project.yml, without the schemes after it. */
function targetsSection(): string[] {
  const lines = YML.split("\n");
  const start = lines.findIndex((line) => line === "targets:");
  const end = lines.findIndex((line, i) => i > start && line === "schemes:");
  return lines.slice(start + 1, end === -1 ? lines.length : end);
}

/** The block of one target in the targets section. */
function targetBlock(name: string): string[] {
  return blockUnder(targetsSection(), 2, name);
}

/** The build settings the target declares under settings.base. */
function baseSettings(target: string[]): string[] {
  return blockUnder(blockUnder(target, 4, "settings"), 6, "base");
}

/** The accent colour the target's base settings name. */
function ymlAccent(target: string[]): string | undefined {
  const line = baseSettings(target).find((l) =>
    l.trim().startsWith(ACCENT_SETTING + ":"),
  );
  return line?.trim().slice(ACCENT_SETTING.length + 1).trim();
}

/**
 * The launch screen the target's Info.plist properties declare:  whether it
 * is empty, and the colour it names.
 */
function ymlLaunchScreen(target: string[]): { empty: boolean; color: string } {
  const props = blockUnder(blockUnder(target, 4, "info"), 6, "properties");
  const index = props.findIndex((line) => line.trim().startsWith("UILaunchScreen:"));
  if (index === -1) return { empty: true, color: "" };
  const rest = props[index]!.trim().slice("UILaunchScreen:".length).trim();
  if (rest === "{}") return { empty: true, color: "" };
  if (rest.startsWith("{")) {
    const inline = /UIColorName:\s*([^\s,}]+)/.exec(rest.replace(/[{}]/g, " "));
    return { empty: false, color: inline?.[1] ?? "" };
  }
  // The key opens a block, and the colour is one of its children.
  const childIndent = indentOf(props[index]!) + 2;
  for (let i = index + 1; i < props.length; i++) {
    const line = props[i]!;
    if (line.trim() === "") continue;
    if (indentOf(line) !== childIndent) break;
    const child = /^\s*UIColorName:\s*(\S+)\s*$/.exec(line);
    if (child) return { empty: false, color: child[1]! };
  }
  return { empty: true, color: "" };
}

/** The pbxproj object with this id. */
function pbxObject(id: string): string {
  const start = PBXPROJ.indexOf("\n\t\t" + id + " /*");
  if (start === -1) return "";
  const end = PBXPROJ.indexOf("\n\t\t};", start);
  return PBXPROJ.slice(start, end === -1 ? undefined : end);
}

/** The body of one pbxproj section. */
function pbxSection(name: string): string {
  const start = PBXPROJ.indexOf("/* Begin " + name + " section */");
  const end = PBXPROJ.indexOf("/* End " + name + " section */");
  return PBXPROJ.slice(start, end);
}

/** Every native target in the project, by name. */
function nativeTargets(): { id: string; name: string }[] {
  const out: { id: string; name: string }[] = [];
  for (const match of pbxSection("PBXNativeTarget").matchAll(
    /\n\t\t([0-9A-F]{24}) \/\* (.+?) \*\/ = \{/g,
  )) {
    const body = pbxObject(match[1]!);
    const name = /^\t\t\tname = "?([^";]+)"?;$/m.exec(body)?.[1];
    if (name) out.push({ id: match[1]!, name });
  }
  return out;
}

/** The build configuration ids of a native target, by configuration name. */
function targetConfigs(target: string): Map<string, string> {
  const configs = new Map<string, string>();
  const list = new RegExp(
    'buildConfigurationList = ([0-9A-F]{24}) /\\* Build configuration list for PBXNativeTarget "' +
      target +
      '" \\*/',
  ).exec(PBXPROJ);
  if (!list) return configs;
  for (const match of pbxObject(list[1]!).matchAll(
    /([0-9A-F]{24}) \/\* (Debug|Release) \*\//g,
  )) {
    configs.set(match[2]!, match[1]!);
  }
  return configs;
}

/** The build settings of one build configuration. */
function configSettings(id: string): string {
  const object = pbxObject(id);
  const start = object.indexOf("buildSettings = {");
  if (start === -1) return "";
  const end = object.indexOf("\n\t\t\t};", start);
  return object.slice(start, end === -1 ? undefined : end);
}

/** The value of one build setting in a build settings block. */
function settingValue(settings: string, name: string): string | undefined {
  return new RegExp("\n\t+" + name + ' = "?([^";\n]+)"?;').exec(settings)?.[1];
}

/** The Info.plist the target's build configurations name. */
function targetPlist(target: string): string {
  for (const id of targetConfigs(target).values()) {
    const file = settingValue(configSettings(id), "INFOPLIST_FILE");
    if (file) return file;
  }
  return "";
}

/**
 * The launch screen the Info.plist declares:  whether it is empty, and the
 * colour it names.
 */
function plistLaunchScreen(path: string): { empty: boolean; color: string } {
  const plist = readFileSync(join(ROOT, "ios", path), "utf8");
  const found =
    /<key>UILaunchScreen<\/key>\s*(<dict\/>|<dict>([\s\S]*?)<\/dict>)/.exec(plist);
  if (!found) return { empty: true, color: "" };
  if (found[1] === "<dict/>") return { empty: true, color: "" };
  const color = /<key>UIColorName<\/key>\s*<string>([^<]+)<\/string>/.exec(
    found[2] ?? "",
  );
  return { empty: false, color: color?.[1] ?? "" };
}

/** The Resources build phase of a native target. */
function targetResourcesPhase(target: string): string {
  const found = nativeTargets().find((t) => t.name === target);
  if (!found) return "";
  const phases = /buildPhases = \(([\s\S]*?)\);/.exec(pbxObject(found.id))?.[1] ?? "";
  for (const match of phases.matchAll(/([0-9A-F]{24}) \/\* (.+?) \*\//g)) {
    if (match[2] === "Resources") return match[1]!;
  }
  return "";
}

describe("the accent colour reaches the app", () => {
  it("names the accent colour set in project.yml for both app targets", () => {
    for (const target of APP_TARGETS) {
      expect(ymlAccent(targetBlock(target)), target + " in project.yml").toBe(
        ACCENT_COLOR,
      );
    }
  });

  it("names the accent colour set in the committed project for both app targets", () => {
    for (const target of APP_TARGETS) {
      for (const [name, id] of targetConfigs(target)) {
        expect(
          settingValue(configSettings(id), ACCENT_SETTING),
          target + " " + name + " in the committed project",
        ).toBe(ACCENT_COLOR);
      }
    }
  });

  it("gives both app targets a Debug and a Release configuration", () => {
    for (const target of APP_TARGETS) {
      expect([...targetConfigs(target).keys()].sort()).toEqual(["Debug", "Release"]);
    }
  });

  it("holds the two files to the same accent colour", () => {
    for (const target of APP_TARGETS) {
      const fromYml = ymlAccent(targetBlock(target));
      for (const id of targetConfigs(target).values()) {
        expect(
          settingValue(configSettings(id), ACCENT_SETTING),
          target + " in the committed project",
        ).toBe(fromYml);
      }
    }
  });

  it("ships the accent colour set in the asset catalog", () => {
    expect(existsSync(join(CATALOG, ACCENT_COLOR + ".colorset"))).toBe(true);
  });
});

describe("the launch screen is not a white flash", () => {
  it("gives the iOS app a launch screen that names a colour", () => {
    const launch = ymlLaunchScreen(targetBlock("Clutch"));
    expect(launch.empty, "UILaunchScreen in project.yml").toBe(false);
    expect(launch.color, "the launch screen colour in project.yml").not.toBe("");
  });

  it("gives the committed project the same launch screen", () => {
    const plist = targetPlist("Clutch");
    expect(plist, "the Info.plist the committed project names").not.toBe("");
    const launch = plistLaunchScreen(plist);
    expect(launch.empty, "UILaunchScreen in " + plist).toBe(false);
    expect(launch.color, "the launch screen colour in " + plist).not.toBe("");
  });

  it("holds the two files to the same launch screen", () => {
    const fromYml = ymlLaunchScreen(targetBlock("Clutch"));
    const fromPlist = plistLaunchScreen(targetPlist("Clutch"));
    expect(fromPlist.color, "the launch screen colour").toBe(fromYml.color);
  });

  it("names a colour the app actually ships", () => {
    const color = ymlLaunchScreen(targetBlock("Clutch")).color;
    expect(color, "the launch screen colour").not.toBe("");
    expect(
      existsSync(join(CATALOG, color + ".colorset")),
      "ios/Assets.xcassets/" + color + ".colorset",
    ).toBe(true);
  });

  it("names one Info.plist in the Debug and the Release configuration", () => {
    const files = [...targetConfigs("Clutch").values()].map((id) =>
      settingValue(configSettings(id), "INFOPLIST_FILE"),
    );
    expect(files).toHaveLength(2);
    expect(new Set(files).size, "the Info.plist of both configurations").toBe(1);
  });
});

describe("the asset catalog belongs to the app targets", () => {
  it("compiles the asset catalog in both app targets", () => {
    for (const target of APP_TARGETS) {
      const phase = targetResourcesPhase(target);
      expect(phase, "the Resources phase of " + target).not.toBe("");
      expect(
        pbxObject(phase),
        "Assets.xcassets in the Resources phase of " + target,
      ).toContain("Assets.xcassets in Resources");
    }
  });

  it("ships the colour sets the launch screen and the accent need", () => {
    expect(existsSync(join(CATALOG, ACCENT_COLOR + ".colorset"))).toBe(true);
    const launch = ymlLaunchScreen(targetBlock("Clutch")).color;
    expect(existsSync(join(CATALOG, launch + ".colorset"))).toBe(true);
  });
});
