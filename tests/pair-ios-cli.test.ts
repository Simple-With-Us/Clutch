import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it } from "vitest";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

describe("clutch-pair-ios CLI", () => {
  const dirs: string[] = [];
  afterEach(() => {
    for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
  });

  it("reports a tokenless launch URL as a clean error, not a crash", () => {
    const dir = mkdtempSync(join(tmpdir(), "pair-ios-test-"));
    dirs.push(dir);
    const launchFile = join(dir, "web-launch-url");
    const tokenFile = join(dir, "chat-token");
    writeFileSync(launchFile, "https://example.ts.net:3180/no-token-here");
    writeFileSync(tokenFile, "fixture-chat-token");
    const result = spawnSync(join(ROOT, "node_modules", ".bin", "tsx"), [join(ROOT, "src", "web", "pair-ios.ts"), "--print"], {
      cwd: ROOT,
      encoding: "utf8",
      env: {
        ...process.env,
        CLUTCH_HOME: dir,
        CLUTCH_LAUNCH_URL_FILE: launchFile,
        CLUTCH_CHAT_TOKEN_FILE: tokenFile,
        CLUTCH_TAILNET_HOST: "loopback-test.ts.net",
      },
    });
    expect(result.status).toBe(2);
    expect(result.stderr).toContain("launch URL has no token");
    expect(result.stderr).not.toContain("at main (");
  });

  it("stops and names CLUTCH_TAILNET_HOST when no tailnet name can be read", () => {
    const dir = mkdtempSync(join(tmpdir(), "pair-ios-nohost-"));
    dirs.push(dir);
    const launchFile = join(dir, "web-launch-url");
    writeFileSync(launchFile, "https://example.ts.net:3180/?token=fixture-launch-token");
    const tokenFile = join(dir, "chat-token");
    writeFileSync(tokenFile, "fixture-chat-token");
    const bin = join(dir, "bin");
    mkdirSync(bin);
    symlinkSync(process.execPath, join(bin, "node"));
    const env: NodeJS.ProcessEnv = {
      ...process.env,
      CLUTCH_HOME: dir,
      CLUTCH_LAUNCH_URL_FILE: launchFile,
      CLUTCH_CHAT_TOKEN_FILE: tokenFile,
      // A path holding only node, so there is no tailscale binary to ask.
      PATH: bin,
    };
    delete env.CLUTCH_TAILNET_HOST;
    const result = spawnSync(join(ROOT, "node_modules", ".bin", "tsx"), [join(ROOT, "src", "web", "pair-ios.ts"), "--print"], {
      cwd: ROOT,
      encoding: "utf8",
      env,
    });
    expect(result.status).toBe(2);
    expect(result.stderr).toContain("CLUTCH_TAILNET_HOST");
    expect(result.stdout).toBe("");
  });

  it("refuses standard pairing when the chat sidecar token is missing or empty", () => {
    for (const [caseName, tokenContents, args] of [
      ["missing", null, ["--print"]],
      ["empty", "  \n", ["--simulator", "--print"]],
    ] as const) {
      const dir = mkdtempSync(join(tmpdir(), `pair-ios-${caseName}-`));
      dirs.push(dir);
      const launchFile = join(dir, "web-launch-url");
      const tokenFile = join(dir, "chat-token");
      writeFileSync(launchFile, "https://example.ts.net:3180/?token=fixture-launch-token");
      if (tokenContents !== null) writeFileSync(tokenFile, tokenContents);

      const result = spawnSync(join(ROOT, "node_modules", ".bin", "tsx"), [join(ROOT, "src", "web", "pair-ios.ts"), ...args], {
        cwd: ROOT,
        encoding: "utf8",
        env: {
          ...process.env,
          CLUTCH_HOME: dir,
          CLUTCH_LAUNCH_URL_FILE: launchFile,
          CLUTCH_CHAT_TOKEN_FILE: tokenFile,
          CLUTCH_TAILNET_HOST: "loopback-test.ts.net",
        },
      });

      expect(result.status, caseName).toBe(2);
      expect(result.stderr, caseName).toContain("native chat sidecar token is missing or empty");
      expect(result.stderr, caseName).toContain("start or restart clutch-web");
      expect(result.stderr, caseName).toContain("run clutch-pair-ios again");
      expect(result.stdout, caseName).toBe("");
      expect(result.stderr, caseName).not.toContain("fixture-launch-token");
    }
  });
});
