import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

import { Bridge } from "../src/web/chat-bridge.ts";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const LAUNCHER = join(ROOT, "scripts", "muse-code-acp.sh");
const VENDORED = join(ROOT, "scripts", "vendor", "muse-code-acp");

type Run = { status: number | null; stdout: string; stderr: string };

function run(command: string, args: string[], env: NodeJS.ProcessEnv): Run {
  const result = spawnSync(command, args, { env, input: "", encoding: "utf8", timeout: 20_000 });
  return { status: result.status, stdout: result.stdout ?? "", stderr: result.stderr ?? "" };
}

/** A fake adapter in a bin/ layout; withMarker adds the launch-option support marker next to it. */
function makeFakeAdapter(dir: string, withMarker: boolean): string {
  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  if (withMarker) {
    mkdirSync(join(dir, "dist"), { recursive: true });
    writeFileSync(join(dir, "dist", "clutch-launch-options.js"), "// marker\n");
  }
  const adapter = join(binDir, "muse-code-acp");
  writeFileSync(adapter, `#!/usr/bin/env bash\nprintf '%s\\n' "$@" > ${JSON.stringify(join(dir, "adapter-argv.txt"))}\n`);
  chmodSync(adapter, 0o755);
  return adapter;
}

function makeFakeMuse(dir: string): string {
  const muse = join(dir, "muse");
  writeFileSync(muse, `#!/usr/bin/env bash\nprintf '%s\\n' "$@" >> ${JSON.stringify(join(dir, "muse-argv.txt"))}\n`);
  chmodSync(muse, 0o755);
  return muse;
}

function launcherEnv(overrides: NodeJS.ProcessEnv): NodeJS.ProcessEnv {
  const env = { ...process.env };
  for (const key of [
    "MUSE_CODE_ACP_BIN",
    "MUSE_CODE_ACP_SEARCH_PATHS",
    "MUSE_CODE_ACP_PREFER_NATIVE",
    "MUSE_CODE_ACP_LAUNCH_CONTRIBUTOR_MODE",
    "MUSE_CODE_ACP_LAUNCH_DISABLE_SANDBOX",
    "MUSE_CODE_ACP_LAUNCH_TRUST_WORKSPACE",
  ]) {
    delete env[key];
  }
  // META_API_KEY gates the macOS desktop-helper route, which sits outside what
  // these tests exercise (the adapter/native dispatch).
  return { META_API_KEY: "1", ...env, ...overrides };
}

const YOLO_ARGS = ["--contributor-mode", "off", "--disable-sandbox", "--trust-workspace"];

describe("vendored muse-code-acp adapter", () => {
  it("maps launch-option env vars back to muse CLI flags", () => {
    const helper = join(VENDORED, "dist", "clutch-launch-options.js");
    const script = `import { museLaunchOptionArgs } from ${JSON.stringify("file://" + helper)}; console.log(JSON.stringify(museLaunchOptionArgs(process.env)));`;
    const all = run(process.execPath, ["--input-type=module", "-e", script], launcherEnv({
      MUSE_CODE_ACP_LAUNCH_CONTRIBUTOR_MODE: "on",
      MUSE_CODE_ACP_LAUNCH_DISABLE_SANDBOX: "1",
      MUSE_CODE_ACP_LAUNCH_TRUST_WORKSPACE: "1",
    }));
    expect(all.status).toBe(0);
    expect(JSON.parse(all.stdout)).toEqual(["--contributor-mode", "on", "--disable-sandbox", "--trust-workspace"]);
    const contributorOnly = run(process.execPath, ["--input-type=module", "-e", script], launcherEnv({
      MUSE_CODE_ACP_LAUNCH_CONTRIBUTOR_MODE: "off",
    }));
    expect(JSON.parse(contributorOnly.stdout)).toEqual(["--contributor-mode", "off"]);
    const none = run(process.execPath, ["--input-type=module", "-e", script], launcherEnv({}));
    expect(JSON.parse(none.stdout)).toEqual([]);
  });

  it("fails closed on a malformed --contributor-mode value", () => {
    const bad = run(process.execPath, [join(VENDORED, "dist", "index.js"), "--contributor-mode", "bogus"], launcherEnv({}));
    expect(bad.status).toBe(2);
    expect(bad.stderr).toContain("--contributor-mode");
  });

  it("dies when an adapter without launch-option support gets native-only settings", () => {
    const dir = mkdtempSync(join(tmpdir(), "clutch-mca-"));
    try {
      const adapter = makeFakeAdapter(dir, false);
      const muse = makeFakeMuse(dir);
      const result = run("bash", [LAUNCHER, ...YOLO_ARGS], launcherEnv({
        MUSE_CODE_ACP_BACKEND: "adapter",
        MUSE_CODE_ACP_REQUIRE_NATIVE: "1",
        MUSE_CODE_ACP_BIN: adapter,
        MUSE_CODE_EXECUTABLE: muse,
      }));
      expect(result.status).toBe(1);
      expect(result.stderr).toContain("require native Muse ACP");
      expect(existsSync(join(dir, "adapter-argv.txt"))).toBe(false);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("execs a launch-option-capable adapter with the flags when settings are on", () => {
    const dir = mkdtempSync(join(tmpdir(), "clutch-mca-"));
    try {
      const adapter = makeFakeAdapter(dir, true);
      const muse = makeFakeMuse(dir);
      const result = run("bash", [LAUNCHER, ...YOLO_ARGS], launcherEnv({
        MUSE_CODE_ACP_BACKEND: "adapter",
        MUSE_CODE_ACP_REQUIRE_NATIVE: "1",
        MUSE_CODE_ACP_BIN: adapter,
        MUSE_CODE_EXECUTABLE: muse,
      }));
      expect(result.status).toBe(0);
      expect(readFileSync(join(dir, "adapter-argv.txt"), "utf8").trim().split("\n")).toEqual(YOLO_ARGS);
      expect(existsSync(join(dir, "muse-argv.txt"))).toBe(false);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("prefers a launch-option-capable adapter over native in auto mode when settings are on", () => {
    const dir = mkdtempSync(join(tmpdir(), "clutch-mca-"));
    try {
      const adapter = makeFakeAdapter(dir, true);
      const muse = makeFakeMuse(dir);
      const result = run("bash", [LAUNCHER, ...YOLO_ARGS], launcherEnv({
        MUSE_CODE_ACP_BACKEND: "auto",
        MUSE_CODE_ACP_REQUIRE_NATIVE: "1",
        MUSE_CODE_ACP_BIN: adapter,
        MUSE_CODE_EXECUTABLE: muse,
      }));
      expect(result.status).toBe(0);
      expect(readFileSync(join(dir, "adapter-argv.txt"), "utf8").trim().split("\n")).toEqual(YOLO_ARGS);
      expect(existsSync(join(dir, "muse-argv.txt"))).toBe(false);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("falls through to native in auto mode when the adapter cannot forward settings", () => {
    const dir = mkdtempSync(join(tmpdir(), "clutch-mca-"));
    try {
      const adapter = makeFakeAdapter(dir, false);
      const muse = makeFakeMuse(dir);
      const result = run("bash", [LAUNCHER, ...YOLO_ARGS], launcherEnv({
        MUSE_CODE_ACP_BACKEND: "auto",
        MUSE_CODE_ACP_REQUIRE_NATIVE: "1",
        MUSE_CODE_ACP_BIN: adapter,
        MUSE_CODE_EXECUTABLE: muse,
      }));
      expect(result.status).toBe(0);
      expect(existsSync(join(dir, "adapter-argv.txt"))).toBe(false);
      const museArgv = readFileSync(join(dir, "muse-argv.txt"), "utf8").trim().split("\n");
      expect(museArgv.slice(0, 2)).toEqual(["acp", "--help"]); // native_supported probe
      expect(museArgv.slice(2)).toEqual(["acp", ...YOLO_ARGS]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("advertises allowAll on the sdk backend only when the host launched without a sandbox", async () => {
    const modesScript = `import { modeAvailability, MODES } from ${JSON.stringify("file://" + join(VENDORED, "dist", "modes.js"))};
const out = {
  hasAllowAll: Object.hasOwn(MODES, "allowAll"),
  exec: modeAvailability("allowAll", { env: {}, isRoot: false }, "exec"),
  sdkNoSandbox: modeAvailability("allowAll", { env: {}, isRoot: false }, "sdk"),
  sdkSandboxOff: modeAvailability("allowAll", { env: { MUSE_CODE_ACP_LAUNCH_DISABLE_SANDBOX: "1" }, isRoot: false }, "sdk"),
  sdkRoot: modeAvailability("allowAll", { env: { MUSE_CODE_ACP_LAUNCH_DISABLE_SANDBOX: "1" }, isRoot: true }, "sdk"),
};
console.log(JSON.stringify(out));`;
    const result = run(process.execPath, ["--input-type=module", "-e", modesScript], launcherEnv({}));
    expect(result.status).toBe(0);
    const out = JSON.parse(result.stdout);
    expect(out.hasAllowAll).toBe(true);
    expect(out.exec.available).toBe(false);
    expect(out.sdkNoSandbox.available).toBe(false);
    expect(out.sdkSandboxOff.available).toBe(true);
    expect(out.sdkRoot.available).toBe(false);
  });

  it("allows launch settings on a forced adapter backend when the vendored adapter supports them", async () => {
    const env = { ...process.env, MUSE_CODE_ACP_BACKEND: "adapter" };
    delete env.MUSE_CODE_ACP_BIN;
    delete env.MUSE_CODE_ACP_SEARCH_PATHS;
    const bridge = new Bridge("muse", env, { command: process.execPath, args: ["-e", ""] });
    await expect(bridge.configureMuseLaunch({ yolo: true, contributorMode: false })).resolves.toBe(true);
  });

  it("rejects launch settings when MUSE_CODE_ACP_BIN selects an unsupported adapter", async () => {
    const dir = mkdtempSync(join(tmpdir(), "clutch-mca-"));
    try {
      const adapter = makeFakeAdapter(dir, false);
      const bridge = new Bridge("muse", { ...process.env, MUSE_CODE_ACP_BACKEND: "adapter", MUSE_CODE_ACP_BIN: adapter }, { command: process.execPath, args: ["-e", ""] });
      await expect(bridge.configureMuseLaunch({ yolo: true, contributorMode: false })).rejects.toMatchObject({
        message: expect.stringContaining("require native Muse ACP"),
      });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("allows launch settings when MUSE_CODE_ACP_BIN selects a launch-option-capable adapter", async () => {
    const dir = mkdtempSync(join(tmpdir(), "clutch-mca-"));
    try {
      const adapter = makeFakeAdapter(dir, true);
      const bridge = new Bridge("muse", { ...process.env, MUSE_CODE_ACP_BACKEND: "adapter", MUSE_CODE_ACP_BIN: adapter }, { command: process.execPath, args: ["-e", ""] });
      await expect(bridge.configureMuseLaunch({ yolo: true, contributorMode: false })).resolves.toBe(true);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("searches explicit MUSE_CODE_ACP_SEARCH_PATHS before PATH and the vendored adapter", () => {
    const dir = mkdtempSync(join(tmpdir(), "clutch-mca-"));
    try {
      const pinned = join(dir, "pinned");
      const onPath = join(dir, "onpath");
      mkdirSync(pinned, { recursive: true });
      mkdirSync(onPath, { recursive: true });
      for (const [target, name] of [[pinned, "pinned"], [onPath, "onpath"]] as const) {
        const adapter = join(target, "muse-code-acp");
        writeFileSync(adapter, `#!/usr/bin/env bash\necho ${name}\n`);
        chmodSync(adapter, 0o755);
      }
      const muse = makeFakeMuse(dir);
      const result = run("bash", [LAUNCHER], launcherEnv({
        MUSE_CODE_ACP_BACKEND: "adapter",
        MUSE_CODE_ACP_SEARCH_PATHS: pinned,
        MUSE_CODE_EXECUTABLE: muse,
        PATH: `${onPath}:/usr/bin:/bin`,
      }));
      expect(result.status).toBe(0);
      expect(result.stdout.trim()).toBe("pinned");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("finds no adapter when an explicit MUSE_CODE_ACP_SEARCH_PATHS points nowhere", () => {
    const dir = mkdtempSync(join(tmpdir(), "clutch-mca-"));
    try {
      const onPath = join(dir, "onpath");
      mkdirSync(onPath, { recursive: true });
      const stray = join(onPath, "muse-code-acp");
      writeFileSync(stray, "#!/usr/bin/env bash\necho stray\n");
      chmodSync(stray, 0o755);
      const muse = makeFakeMuse(dir);
      const result = run("bash", [LAUNCHER], launcherEnv({
        MUSE_CODE_ACP_BACKEND: "adapter",
        MUSE_CODE_ACP_SEARCH_PATHS: join(dir, "empty"),
        MUSE_CODE_EXECUTABLE: muse,
        PATH: `${onPath}:/usr/bin:/bin`,
      }));
      expect(result.status).toBe(1);
      expect(result.stderr).toContain("muse-code-acp was not found");
      expect(result.stdout).not.toContain("stray");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
