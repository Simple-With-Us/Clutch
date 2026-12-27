import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import {
  applyAgentProxyToProcessEnv,
  initClutchSettings,
  CLUTCH_SETTINGS_SCHEMA,
  isSecretSetting,
  type ClutchSettings,
} from "../src/shared/clutchSettings.ts";
import { createInfisicalSettings } from "../src/shared/infisicalSettings.ts";

// =============================================================================
// clutchSettings — no real Infisical, no real secret values.  process.env is
// snapshotted and restored around every test.
// =============================================================================

const MANAGED_KEYS = CLUTCH_SETTINGS_SCHEMA.map((d) => d.key);

const READ_TOKEN = "st.fixture-read-token-value-123456789";
const WRITE_TOKEN = "st.fixture-write-token-value-123456789";

function jsonResponse(body: unknown, status = 200): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    json: () => Promise.resolve(body),
  } as Response;
}

interface Scenario {
  fetchMock: (input: unknown, init?: RequestInit) => Promise<Response>;
  serverSecrets: Array<{ secretKey: string; secretValue: string }>;
  calls: string[];
  failList: boolean;
  metadataEnvironment: string;
}

function makeScenario(): Scenario {
  const calls: string[] = [];
  const scenario: Scenario = {
    calls,
    failList: false,
    metadataEnvironment: "prod",
    serverSecrets: [
      { secretKey: "CLUTCH_WEB_PORT", secretValue: "3199" },
      { secretKey: "MINIMAX_API_KEY", secretValue: "test-key-value" },
    ],
    fetchMock: (async (input: unknown, init?: RequestInit) => {
      const url = String(input);
      const method = (init?.method ?? "GET").toUpperCase();
      calls.push(`${method} ${url}`);
      if (url.endsWith("/api/v2/service-token") && method === "GET") {
        const authorization = (init?.headers as Record<string, string>)?.Authorization;
        const permission = authorization === `Bearer ${READ_TOKEN}` ? "read" : authorization === `Bearer ${WRITE_TOKEN}` ? "write" : undefined;
        if (!permission) return jsonResponse({}, 401);
        return jsonResponse({
          projectId: "077fd6f3-9f9b-438e-9b6f-5c69076cf36c",
          workspace: "077fd6f3-9f9b-438e-9b6f-5c69076cf36c",
          scopes: [{ secretPath: "/", environment: scenario.metadataEnvironment }],
          permissions: [permission],
        });
      }
      if (url.includes("/api/v3/secrets/raw?") && method === "GET") {
        return scenario.failList ? jsonResponse({ message: "unauthorized" }, 401) : jsonResponse({ secrets: scenario.serverSecrets });
      }
      if (url.includes("/api/v3/secrets/raw/") && method === "PATCH") {
        return jsonResponse({ secret: { secretKey: "x" } });
      }
      throw new Error(`unexpected fetch: ${method} ${url}`);
    }) as typeof fetch,
  };
  return scenario;
}

let savedEnv: Record<string, string | undefined>;
let consoleErrorSpy: ReturnType<typeof vi.spyOn>;

const PROXY_ENV_KEYS = [
  "HTTP_PROXY",
  "HTTPS_PROXY",
  "http_proxy",
  "https_proxy",
  "ALL_PROXY",
  "all_proxy",
  "NO_PROXY",
  "no_proxy",
  "INFISICAL_AGENT_PROXY_ADDRESS",
  "INFISICAL_PROJECT_ID",
  "INFISICAL_ENVIRONMENT",
  "INFISICAL_SECRET_PATH",
  "SSL_CERT_FILE",
  "NODE_EXTRA_CA_CERTS",
];

let isolatedHome = "";

beforeEach(() => {
  savedEnv = {};
  for (const key of [...MANAGED_KEYS, ...PROXY_ENV_KEYS, "INFISICAL_TOKEN", "INFISICAL_WRITE_TOKEN", "CLUTCH_INFISICAL_ENV", "CLUTCH_HOME", "HOME"]) {
    savedEnv[key] = process.env[key];
    delete process.env[key];
  }
  // The settings layer reads its Infisical credentials from $CLUTCH_HOME, so a
  // test that does not point that at a temporary directory reads the
  // operator's real credential file and writes to the real project.
  isolatedHome = mkdtempSync(join(tmpdir(), "clutch-settings-"));
  process.env.CLUTCH_HOME = isolatedHome;
  process.env.HOME = isolatedHome;
  consoleErrorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
});

afterEach(() => {
  for (const [key, value] of Object.entries(savedEnv)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  consoleErrorSpy.mockRestore();
  vi.unstubAllGlobals();
  if (isolatedHome) rmSync(isolatedHome, { recursive: true, force: true });
});

describe("clutchSettings", () => {
  it("schema covers every managed key exactly once", () => {
    const keys = CLUTCH_SETTINGS_SCHEMA.map((d) => d.key);
    expect(new Set(keys).size).toBe(keys.length);
    expect(keys).toContain("MINIMAX_API_KEY");
    expect(keys).toContain("DEEPSEEK_API_KEY");
    expect(keys).toContain("CLUTCH_WEB_PORT");
    expect(keys).toContain("CLUTCH_MINIMAX_MODEL");
    expect(isSecretSetting("MINIMAX_API_KEY")).toBe(true);
    expect(isSecretSetting("DEEPSEEK_API_KEY")).toBe(true);
    expect(isSecretSetting("CLUTCH_WEB_PORT")).toBe(false);
  });

  it("bash backfill list matches the schema exactly", () => {
    const root = join(dirname(fileURLToPath(import.meta.url)), "..");
    const sh = readFileSync(join(root, "scripts", "lib", "clutch-infisical-env.sh"), "utf8");
    const m = /^CLUTCH_MANAGED_KEYS="([^"]*)"/m.exec(sh);
    expect(m?.[1]).toBeTruthy();
    expect(new Set(m?.[1]?.split(" "))).toEqual(new Set(MANAGED_KEYS));
  });

  it("INFISICAL.md key inventory matches the schema exactly", () => {
    const root = join(dirname(fileURLToPath(import.meta.url)), "..");
    const md = readFileSync(join(root, "INFISICAL.md"), "utf8").split("\n");
    for (const def of CLUTCH_SETTINGS_SCHEMA) {
      const row = md.find((line) => line.startsWith(`| \`${def.key}\` |`));
      expect(row, `INFISICAL.md has no inventory row for ${def.key}`).toBeTruthy();
      // | Key | Kind | Default | Notes | — cells shift by one for the leading pipe.
      const [, , kind, value] = row!.split("|").map((cell) => cell.trim());
      expect(kind, `INFISICAL.md kind for ${def.key}`).toBe(def.kind);
      // The doc renders defaults in backticks and uses — for an empty default.
      expect(value!.replace(/`/g, ""), `INFISICAL.md default for ${def.key}`).toBe(
        def.defaultValue === "" ? "—" : def.defaultValue,
      );
    }
  });

  it("seeds from process.env with a loud warning when Infisical is unconfigured", async () => {
    process.env.CLUTCH_WEB_PORT = "4000";
    const settings = await initClutchSettings();
    try {
      expect(settings.source).toBe("env-seed");
      expect(settings.get("CLUTCH_WEB_PORT")).toBe("4000");
      // Schema default applies when neither env nor Infisical provides it.
      expect(settings.get("CLUTCH_WEB_HOST")).toBe("127.0.0.1");
      expect(consoleErrorSpy).toHaveBeenCalled();
      const warned = consoleErrorSpy.mock.calls.some((c) => String(c[0]).includes("INFISICAL_TOKEN"));
      expect(warned).toBe(true);
    } finally {
      settings.stop();
    }
  });

  it("projects valid Infisical settings over inherited values, blanks, and missing keys", async () => {
    const scenario = makeScenario();
    vi.stubGlobal("fetch", scenario.fetchMock);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;
    process.env.CLUTCH_WEB_PORT = "9876";
    process.env.CLUTCH_WEB_HOST = "0.0.0.0";
    process.env.DEEPSEEK_API_KEY = "old-sentinel";
    scenario.serverSecrets.push({ secretKey: "CLUTCH_WEB_HOST", secretValue: "" });

    const settings: ClutchSettings = await initClutchSettings();
    try {
      expect(settings.source).toBe("infisical");
      // A valid snapshot owns the managed values, including explicit blanks.
      expect(settings.get("CLUTCH_WEB_PORT")).toBe("3199");
      expect(process.env.CLUTCH_WEB_PORT).toBe("3199");
      expect(process.env.CLUTCH_WEB_HOST).toBe("");
      expect(settings.get("CLUTCH_WEB_HOST")).toBe("");
      expect(process.env.DEEPSEEK_API_KEY).toBeUndefined();
      expect(process.env.INFISICAL_TOKEN).toBe(READ_TOKEN);
      expect(process.env.INFISICAL_WRITE_TOKEN).toBe(WRITE_TOKEN);
      // Secret from Infisical is readable via get() but backfilled into env.
      expect(settings.get("MINIMAX_API_KEY")).toBe("test-key-value");
      // Schema default for a key present nowhere.
      expect(settings.get("CLUTCH_MINIMAX_MODEL")).toBe("MiniMax-M3.1-Flash");
    } finally {
      settings.stop();
    }
  });

  it("reads the prod environment by default", async () => {
    const scenario = makeScenario();
    vi.stubGlobal("fetch", scenario.fetchMock);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;

    const settings = await initClutchSettings();
    try {
      const reads = scenario.calls.filter((c) => c.startsWith("GET") && c.includes("/api/v3/secrets/raw?"));
      expect(reads.length).toBeGreaterThan(0);
      expect(reads.every((c) => c.includes("environment=prod"))).toBe(true);
    } finally {
      settings.stop();
    }
  });

  it.each(["dev", "staging", "production"])(
    "ignores CLUTCH_INFISICAL_ENV=%s with a loud error and still reads prod",
    async (requested) => {
      const scenario = makeScenario();
      vi.stubGlobal("fetch", scenario.fetchMock);
      process.env.INFISICAL_TOKEN = READ_TOKEN;
      process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;
      process.env.CLUTCH_INFISICAL_ENV = requested;

      const settings = await initClutchSettings();
      try {
        expect(settings.source).toBe("infisical");
        const reads = scenario.calls.filter((c) => c.startsWith("GET") && c.includes("/api/v3/secrets/raw?"));
        expect(reads.length).toBeGreaterThan(0);
        expect(reads.every((c) => c.includes("environment=prod"))).toBe(true);
        expect(scenario.calls.some((c) => c.includes(`environment=${requested}`))).toBe(false);
        const warned = consoleErrorSpy.mock.calls.some(
          (c) => String(c[0]).includes("CLUTCH_INFISICAL_ENV") && String(c[0]).includes("ignored"),
        );
        expect(warned).toBe(true);
      } finally {
        settings.stop();
      }
    },
  );

  it("falls back to env seeding when the Infisical load fails", async () => {
    const scenario = makeScenario();
    scenario.failList = true;
    vi.stubGlobal("fetch", scenario.fetchMock);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;
    process.env.CLUTCH_WEB_PORT = "4001";

    const settings = await initClutchSettings();
    try {
      expect(settings.source).toBe("env-seed");
      expect(settings.get("CLUTCH_WEB_PORT")).toBe("4001");
      expect(consoleErrorSpy).toHaveBeenCalled();
    } finally {
      settings.stop();
    }
  });

  it("set() writes through to Infisical before updating process.env", async () => {
    const scenario = makeScenario();
    vi.stubGlobal("fetch", scenario.fetchMock);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;

    const settings = await initClutchSettings();
    try {
      scenario.calls.length = 0;
      await settings.set("CLUTCH_WEB_PORT", "3200");
      const patchIdx = scenario.calls.findIndex((c) => c.startsWith("PATCH") && c.includes("/api/v3/secrets/raw/CLUTCH_WEB_PORT"));
      expect(patchIdx).toBeGreaterThanOrEqual(0);
      expect(process.env.CLUTCH_WEB_PORT).toBe("3200");
      expect(settings.get("CLUTCH_WEB_PORT")).toBe("3200");
    } finally {
      settings.stop();
    }
  });

  it("set() refuses unknown keys and refuses in env-seed mode", async () => {
    const settings = await initClutchSettings(); // no creds -> env-seed
    try {
      await expect(settings.set("NOT_A_MANAGED_KEY", "x")).rejects.toThrow(/unknown key/);
      await expect(settings.set("CLUTCH_WEB_PORT", "1234")).rejects.toThrow(/not configured/);
      // process.env untouched by the refused writes.
      expect(process.env.CLUTCH_WEB_PORT).toBeUndefined();
    } finally {
      settings.stop();
    }
  });

  it("refresh() is a no-op in env-seed mode and re-backfills after Infisical refresh", async () => {
    const scenario = makeScenario();
    vi.stubGlobal("fetch", scenario.fetchMock);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;

    const settings = await initClutchSettings();
    try {
      // Change the server-side value, then refresh.
      scenario.serverSecrets = [{ secretKey: "CLUTCH_WEB_PORT", secretValue: "3210" }];
      expect(process.env.CLUTCH_WEB_PORT).toBe("3199");
      await settings.refresh();
      expect(settings.get("CLUTCH_WEB_PORT")).toBe("3210");
      expect(process.env.CLUTCH_WEB_PORT).toBe("3210");
      expect(process.env.MINIMAX_API_KEY).toBeUndefined();
      scenario.serverSecrets.push({ secretKey: "CLUTCH_WEB_PORT", secretValue: "duplicate" });
      await expect(settings.refresh()).rejects.toThrow(/duplicate keys/);
      expect(process.env.CLUTCH_WEB_PORT).toBe("3210");
      scenario.failList = true;
      await expect(settings.refresh()).rejects.toThrow();
      expect(settings.get("CLUTCH_WEB_PORT")).toBe("3210");
      expect(process.env.CLUTCH_WEB_PORT).toBe("3210");
    } finally {
      settings.stop();
    }

    // Env-seed mode: refresh() resolves without network.
    delete process.env.INFISICAL_TOKEN;
    const seeded = await initClutchSettings();
    try {
      await expect(seeded.refresh()).resolves.toBeUndefined();
    } finally {
      seeded.stop();
    }
  });

  it("projects automatic interval updates from the authoritative timer setting", async () => {
    const scenario = makeScenario();
    vi.stubGlobal("fetch", scenario.fetchMock);
    vi.useFakeTimers({ toFake: ["setInterval", "clearInterval"] });
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.CLUTCH_SETTINGS_REFRESH_MS = "0";
    scenario.serverSecrets.push({ secretKey: "CLUTCH_SETTINGS_REFRESH_MS", secretValue: "50" });
    const settings = await initClutchSettings();
    try {
      scenario.serverSecrets = [{ secretKey: "CLUTCH_WEB_PORT", secretValue: "3300" }];
      await vi.advanceTimersByTimeAsync(50);
      expect(settings.get("CLUTCH_WEB_PORT")).toBe("3300");
      expect(process.env.CLUTCH_WEB_PORT).toBe("3300");
      expect(process.env.MINIMAX_API_KEY).toBeUndefined();
    } finally {
      settings.stop();
      vi.useRealTimers();
    }
  });

  it("runtime reads make zero fetch calls after init", async () => {
    const scenario = makeScenario();
    let runtimeCalls = 0;
    const countingFetch = (async (input: unknown, init?: RequestInit) => {
      runtimeCalls += 1;
      return scenario.fetchMock(input, init);
    }) as typeof fetch;
    vi.stubGlobal("fetch", countingFetch);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;

    const settings = await initClutchSettings();
    try {
      const callsAfterInit = scenario.calls.length;
      runtimeCalls = 0;
      for (const def of CLUTCH_SETTINGS_SCHEMA) {
        settings.get(def.key);
        settings.has(def.key);
      }
      settings.getAll();
      expect(runtimeCalls).toBe(0);
      expect(scenario.calls.length).toBe(callsAfterInit);
    } finally {
      settings.stop();
    }
  });

  it("vendored client is the fleet reference implementation", async () => {
    const scenario = makeScenario();
    scenario.metadataEnvironment = "dev";
    const client = createInfisicalSettings({
      projectId: "077fd6f3-9f9b-438e-9b6f-5c69076cf36c",
      environment: "dev",
      refreshIntervalMs: 0,
      readToken: READ_TOKEN,
      writeToken: WRITE_TOKEN,
      fetchImpl: scenario.fetchMock as typeof fetch,
    });
    await client.init();
    try {
      expect(client.get("CLUTCH_WEB_PORT")).toBe("3199");
    } finally {
      client.stop();
    }
  });

  it("injects proxy environment variables when CLUTCH_AGENT_PROXY_ENABLED is true", async () => {
    process.env.CLUTCH_AGENT_PROXY_ENABLED = "true";
    process.env.CLUTCH_AGENT_PROXY_ADDRESS = "127.0.0.1:17322";
    process.env.CLUTCH_AGENT_PROXY_PROJECT_ID = "custom-project";
    process.env.CLUTCH_AGENT_PROXY_ENV = "prod";
    process.env.CLUTCH_AGENT_PROXY_PATH = "/scope";
    process.env.CLUTCH_AGENT_PROXY_CA_CERT_PATH = "/tmp/ca.crt";

    const settings = await initClutchSettings();
    try {
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:17322");
      expect(process.env.HTTPS_PROXY).toBe("http://127.0.0.1:17322");
      expect(process.env.ALL_PROXY).toBe("http://127.0.0.1:17322");
      expect(process.env.NO_PROXY).toBe("localhost,127.0.0.1");
      expect(process.env.INFISICAL_AGENT_PROXY_ADDRESS).toBe("127.0.0.1:17322");
      expect(process.env.INFISICAL_PROJECT_ID).toBe("custom-project");
      expect(process.env.INFISICAL_ENVIRONMENT).toBe("prod");
      expect(process.env.INFISICAL_SECRET_PATH).toBe("/scope");
      expect(process.env.SSL_CERT_FILE).toBe("/tmp/ca.crt");
      expect(process.env.NODE_EXTRA_CA_CERTS).toBe("/tmp/ca.crt");
    } finally {
      settings.stop();
    }
  });

  it("removes the proxy variables it injected when the agent proxy is disabled, and keeps operator-set ones", async () => {
    process.env.CLUTCH_AGENT_PROXY_ENABLED = "true";
    process.env.CLUTCH_AGENT_PROXY_CA_CERT_PATH = "/tmp/ca.crt";
    process.env.HTTPS_PROXY = "http://operator-proxy.invalid:8080";

    const settings = await initClutchSettings();
    try {
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:17322");
      expect(process.env.http_proxy).toBe("http://127.0.0.1:17322");
      expect(process.env.HTTPS_PROXY).toBe("http://operator-proxy.invalid:8080");
      expect(process.env.https_proxy).toBeUndefined();

      process.env.CLUTCH_AGENT_PROXY_ENABLED = "false";
      applyAgentProxyToProcessEnv();

      for (const key of PROXY_ENV_KEYS.filter((k) => k !== "HTTPS_PROXY")) {
        expect(process.env[key], key).toBeUndefined();
      }
      expect(process.env.HTTPS_PROXY).toBe("http://operator-proxy.invalid:8080");
    } finally {
      settings.stop();
    }
  });

  it("re-points injected proxy variables when the address changes, and leaves operator-set ones alone", async () => {
    process.env.CLUTCH_AGENT_PROXY_ENABLED = "true";
    process.env.CLUTCH_AGENT_PROXY_ADDRESS = "127.0.0.1:17322";
    process.env.ALL_PROXY = "socks5://operator-proxy.invalid:1080";

    const settings = await initClutchSettings();
    try {
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:17322");
      expect(process.env.ALL_PROXY).toBe("socks5://operator-proxy.invalid:1080");

      process.env.CLUTCH_AGENT_PROXY_ADDRESS = "127.0.0.1:18000";
      applyAgentProxyToProcessEnv();

      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:18000");
      expect(process.env.https_proxy).toBe("http://127.0.0.1:18000");
      expect(process.env.INFISICAL_AGENT_PROXY_ADDRESS).toBe("127.0.0.1:18000");
      expect(process.env.ALL_PROXY).toBe("socks5://operator-proxy.invalid:1080");
      expect(process.env.all_proxy).toBeUndefined();
    } finally {
      settings.stop();
    }
  });

  it("set() on the agent proxy keys applies, re-points, and then tears down the proxy variables", async () => {
    const scenario = makeScenario();
    vi.stubGlobal("fetch", scenario.fetchMock);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;

    const settings = await initClutchSettings();
    try {
      expect(process.env.HTTP_PROXY).toBeUndefined();

      await settings.set("CLUTCH_AGENT_PROXY_ENABLED", "true");
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:17322");

      await settings.set("CLUTCH_AGENT_PROXY_ADDRESS", "127.0.0.1:18000");
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:18000");

      await settings.set("CLUTCH_AGENT_PROXY_ENABLED", "false");
      expect(process.env.HTTP_PROXY).toBeUndefined();
      expect(process.env.INFISICAL_AGENT_PROXY_ADDRESS).toBeUndefined();
    } finally {
      settings.stop();
    }
  });

  it("refresh() re-points and then removes the proxy variables when Infisical changes, but not an operator-set key", async () => {
    const scenario = makeScenario();
    scenario.serverSecrets.push(
      { secretKey: "CLUTCH_AGENT_PROXY_ENABLED", secretValue: "true" },
      { secretKey: "CLUTCH_AGENT_PROXY_ADDRESS", secretValue: "127.0.0.1:19001" },
    );
    vi.stubGlobal("fetch", scenario.fetchMock);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;

    const settings = await initClutchSettings();
    try {
      expect(process.env.CLUTCH_AGENT_PROXY_ADDRESS).toBe("127.0.0.1:19001");
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:19001");

      const setServer = (key: string, value: string | undefined) => {
        const rest = scenario.serverSecrets.filter((s) => s.secretKey !== key);
        scenario.serverSecrets.length = 0;
        scenario.serverSecrets.push(...rest);
        if (value !== undefined) scenario.serverSecrets.push({ secretKey: key, secretValue: value });
      };

      setServer("CLUTCH_AGENT_PROXY_ADDRESS", "127.0.0.1:19002");
      await settings.refresh();
      expect(process.env.CLUTCH_AGENT_PROXY_ADDRESS).toBe("127.0.0.1:19002");
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:19002");
      expect(process.env.INFISICAL_AGENT_PROXY_ADDRESS).toBe("127.0.0.1:19002");

      setServer("CLUTCH_AGENT_PROXY_ENABLED", "false");
      await settings.refresh();
      expect(process.env.CLUTCH_AGENT_PROXY_ENABLED).toBe("false");
      expect(process.env.HTTP_PROXY).toBeUndefined();
      expect(process.env.https_proxy).toBeUndefined();
      expect(process.env.INFISICAL_AGENT_PROXY_ADDRESS).toBeUndefined();

      // A key deleted in Infisical drops back to its default.
      setServer("CLUTCH_AGENT_PROXY_ENABLED", "true");
      await settings.refresh();
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:19002");
      setServer("CLUTCH_AGENT_PROXY_ADDRESS", undefined);
      await settings.refresh();
      expect(process.env.CLUTCH_AGENT_PROXY_ADDRESS).toBeUndefined();
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:17322");
    } finally {
      settings.stop();
    }
  });

  it("refresh() applies the Infisical-managed proxy address over an inherited one", async () => {
    const scenario = makeScenario();
    scenario.serverSecrets.push(
      { secretKey: "CLUTCH_AGENT_PROXY_ENABLED", secretValue: "true" },
      { secretKey: "CLUTCH_AGENT_PROXY_ADDRESS", secretValue: "127.0.0.1:19101" },
    );
    vi.stubGlobal("fetch", scenario.fetchMock);
    process.env.INFISICAL_TOKEN = READ_TOKEN;
    process.env.INFISICAL_WRITE_TOKEN = WRITE_TOKEN;
    process.env.CLUTCH_AGENT_PROXY_ADDRESS = "127.0.0.1:19100";

    const settings = await initClutchSettings();
    try {
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:19101");
      const address = scenario.serverSecrets.find((s) => s.secretKey === "CLUTCH_AGENT_PROXY_ADDRESS");
      if (address) address.secretValue = "127.0.0.1:19102";
      await settings.refresh();
      expect(process.env.CLUTCH_AGENT_PROXY_ADDRESS).toBe("127.0.0.1:19102");
      expect(process.env.HTTP_PROXY).toBe("http://127.0.0.1:19102");
    } finally {
      settings.stop();
    }
  });

  it("leaves proxy environment untouched when agent proxy is disabled", async () => {
    const settings = await initClutchSettings();
    try {
      expect(process.env.HTTP_PROXY).toBeUndefined();
      expect(process.env.HTTPS_PROXY).toBeUndefined();
      expect(process.env.INFISICAL_AGENT_PROXY_ADDRESS).toBeUndefined();
    } finally {
      settings.stop();
    }
  });
});
