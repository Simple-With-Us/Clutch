#!/usr/bin/env node
import { runAcp } from "./acp-agent.js";
import { museCliPath } from "./muse-cli.js";
import packageJson from "../package.json" with { type: "json" };
import { appendFileSync, mkdirSync } from "node:fs";
import { join } from "node:path";
// `--cli` is checked first so that `--version`/`-v` (and any other flags) are
// forwarded to the wrapped muse CLI rather than swallowed by our own version
// handler below. Our version flag only applies when not delegating.
if (process.argv.includes("--cli")) {
    const { spawn } = await import("node:child_process");
    const args = process.argv.slice(2).filter((arg) => arg !== "--cli");
    const child = spawn(museCliPath(), args, { stdio: "inherit" });
    const signals = process.platform === "win32"
        ? ["SIGINT", "SIGTERM"]
        : ["SIGINT", "SIGTERM", "SIGHUP"];
    for (const sig of signals) {
        process.on(sig, () => {
            if (!child.killed) {
                child.kill(sig);
            }
        });
    }
    child.on("exit", (code, signal) => {
        if (signal && process.platform !== "win32") {
            // Remove our listener so re-raising actually terminates instead of
            // re-entering the no-op handler, which would let us exit with code 0
            // instead of the signal's conventional 128+N.
            process.removeAllListeners(signal);
            process.kill(process.pid, signal);
        }
        else {
            process.exit(code ?? 1);
        }
    });
    child.on("error", (err) => {
        console.error(err);
        process.exit(1);
    });
}
else if (process.argv.includes("--version") || process.argv.includes("-v")) {
    console.log(packageJson.version);
    process.exit(0);
}
else {
    // Vendored Clutch patch (VENDORING.md): accept the native Muse ACP launch
    // options instead of silently dropping them.  They reach every muse spawn
    // through clutch-launch-options.js.
    {
        const launchArgv = process.argv.slice(2);
        const contributorIndex = launchArgv.indexOf("--contributor-mode");
        if (contributorIndex !== -1) {
            const contributorValue = launchArgv[contributorIndex + 1];
            if (contributorValue !== "on" && contributorValue !== "off") {
                console.error(`muse-code-acp: --contributor-mode requires "on" or "off", got ${JSON.stringify(contributorValue)}`);
                process.exit(2);
            }
            process.env.MUSE_CODE_ACP_LAUNCH_CONTRIBUTOR_MODE = contributorValue;
        }
        if (launchArgv.includes("--disable-sandbox"))
            process.env.MUSE_CODE_ACP_LAUNCH_DISABLE_SANDBOX = "1";
        if (launchArgv.includes("--trust-workspace"))
            process.env.MUSE_CODE_ACP_LAUNCH_TRUST_WORKSPACE = "1";
    }
    // stdout is used to send messages to the client
    // we redirect everything else to stderr to make sure it doesn't interfere with ACP
    console.log = console.error;
    console.info = console.error;
    console.warn = console.error;
    console.debug = console.error;
    process.on("unhandledRejection", (reason, promise) => {
        console.error("Unhandled Rejection at:", promise, "reason:", reason);
    });
    const logDirectory = process.env.MUSE_AGENT_LOGS;
    const logger = logDirectory
        ? (() => {
            mkdirSync(logDirectory, { recursive: true });
            const logFile = join(logDirectory, "agent.log");
            const writeLog = (...args) => {
                const rendered = args
                    .map((arg) => (arg instanceof Error ? (arg.stack ?? arg.message) : String(arg)))
                    .join(" ");
                appendFileSync(logFile, `${new Date().toISOString()} pid=${process.pid} ${rendered}\n`);
            };
            return {
                log: writeLog,
                error: (...args) => {
                    console.error(...args);
                    writeLog(...args);
                },
            };
        })()
        : undefined;
    logger?.log("Muse ACP started");
    // Fail fast with an actionable message when the muse CLI is missing; every
    // session/prompt would fail anyway, and editors surface startup errors best.
    try {
        museCliPath();
    }
    catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        console.error(message);
        logger?.error(message);
        process.exit(1);
    }
    const { connection, agent } = runAcp(logger);
    async function shutdown() {
        await agent.dispose().catch((err) => {
            console.error("Error during cleanup:", err);
        });
        process.exit(0);
    }
    // Exit cleanly when the ACP connection closes (e.g. stdin EOF, transport
    // error). Without this, `process.stdin.resume()` keeps the event loop
    // alive indefinitely, causing orphan process accumulation in oneshot mode.
    connection.closed.then(shutdown);
    process.on("SIGTERM", shutdown);
    process.on("SIGINT", shutdown);
    // Keep process alive while connection is open
    process.stdin.resume();
}
