#!/usr/bin/env node
/**
 * clutch-pair-ios — pair the Clutch iOS app with this Mac's clutch web.
 *
 * Reads the current launch URL that `scripts/capture-launch-url.cjs` saves
 * (`~/.dsh/web-launch-url`), points it at this Mac's Tailscale name, and
 * hands it to the phone as a `clutch://pair?url=…` link:
 *
 *   clutch-pair-ios              copy the link to the clipboard (Universal
 *                                 Clipboard reaches the iPhone) and open a QR
 *                                 code to scan with the app
 *   clutch-pair-ios --simulator  open the link in the booted iOS Simulator,
 *                                 pointed at http://127.0.0.1:<port>
 *   clutch-pair-ios --print      print the link (it contains the launch token)
 *   clutch-pair-ios --shell [--print]
 *                                 copy/open a QR for the MiniMax Code remote
 *                                 shell instead: https://<tailnet>:<chatPort>/
 *                                 minimax-code/?token=<chatToken> (needs the
 *                                 chat sidecar running; on this Mac use
 *                                 http://127.0.0.1:<chatPort>/minimax-code/
 *                                 with the same token)
 *   clutch-pair-ios --server [--print]
 *                                 pair this machine as a MiniMax Code server
 *                                 host (chat sidecar only, no clutch web —
 *                                 the Linux server case).  The link carries
 *                                 the sidecar token and `kind=mcode`; off
 *                                 macOS it is saved to
 *                                 `$CLUTCH_HOME/server-pairing-link.txt`
 *                                 (mode 600) instead of the clipboard.
 *
 * The link stays valid until clutch web restarts; the cookie it mints on the
 * phone lasts 30 days.  The token is never printed unless --print is given.
 */
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { homedir, hostname, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { clutchChatPort, clutchWebPort } from "../shared/ports.ts";
import { initClutchSettings } from "../shared/clutchSettings.ts";
import { minimaxShellUrl, pairingLink, serverPairingLink, tailnetDnsName } from "./pair-link.ts";

// Infisical is the sole source of truth for app settings (see INFISICAL.md).
await initClutchSettings();

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..");
const PORT = clutchWebPort();
const CLUTCH_HOME = process.env.CLUTCH_HOME ?? join(homedir(), ".clutch");
const LAUNCH_URL_FILE = process.env.CLUTCH_LAUNCH_URL_FILE ?? join(CLUTCH_HOME, "web-launch-url");

function log(line: string): void {
  process.stderr.write(`clutch-pair-ios: ${line}\n`);
}

function detectTailnetHost(): string {
  if (process.env.CLUTCH_TAILNET_HOST) return process.env.CLUTCH_TAILNET_HOST;
  const result = spawnSync("tailscale", ["status", "--self", "--json"], { encoding: "utf8", timeout: 30000 });
  if (result.status === 0) {
    try {
      const name = tailnetDnsName(JSON.parse(result.stdout));
      if (name) return name;
    } catch {
      /* fall through */
    }
  }
  // No name is baked in: a stale literal would pair the phone with a host that no longer answers.
  log("could not read this Mac's Tailscale name; set CLUTCH_TAILNET_HOST or start Tailscale, then run this again.");
  process.exit(2);
}

function readLaunchUrl(): string {
  if (!existsSync(LAUNCH_URL_FILE)) {
    log(`${LAUNCH_URL_FILE} not found — start clutch web first (pm2 clutch-web).`);
    process.exit(2);
  }
  return readFileSync(LAUNCH_URL_FILE, "utf8").trim();
}

function run(cmd: string, args: string[], input?: string): boolean {
  const result = spawnSync(cmd, args, { input, stdio: [input === undefined ? "ignore" : "pipe", "ignore", "inherit"] });
  return result.status === 0;
}

function showQr(link: string): void {
  if (process.platform !== "darwin") {
    log("QR rendering is macOS-only; use --print or the saved pairing-link file instead.");
    return;
  }
  const dir = mkdtempSync(join(tmpdir(), "clutch-pair-"));
  const png = join(dir, "clutch-pairing-code.png");
  const script = join(ROOT, "scripts", "qr-png.swift");
  // The link goes over stdin, never argv, so the token stays out of the process table.
  if (!run("/usr/bin/swift", [script, png], link)) {
    log("could not render the QR code (needs Xcode command line tools); the link is still on the clipboard.");
    return;
  }
  spawn("/usr/bin/open", [png], { stdio: "ignore", detached: true }).unref();
  log(`opened the pairing code: ${png}`);
}

/**
 * Hand a link to the operator without ever printing the token by default:
 * clipboard + QR on macOS, an owner-only file everywhere else (a headless
 * Linux server has neither a clipboard nor a screen to scan from).
 */
function deliverLink(link: string, fileName: string): void {
  if (process.platform === "darwin" && run("/usr/bin/pbcopy", [], link)) {
    log("copied the pairing link to the clipboard — on the iPhone, open Clutch and tap Paste Pairing Link.");
    showQr(link);
    return;
  }
  const file = join(CLUTCH_HOME, fileName);
  writeFileSync(file, `${link}\n`, { mode: 0o600 });
  log(`saved the pairing link to ${file} (mode 600) — copy its contents into Clutch on the phone or Mac.`);
}

function main(): void {
  const args = new Set(process.argv.slice(2));
  if (args.has("-h") || args.has("--help")) {
    process.stdout.write(
      [
        "usage: clutch-pair-ios [--simulator | --print | --shell [--print] | --server [--print]]",
        "  (default)    copy the pairing link to the clipboard and open a QR code for the Clutch iOS app",
        "  --simulator  open the pairing link in the booted iOS Simulator (http://127.0.0.1:<port>)",
        "  --print      print the pairing link (contains a token)",
        "  --shell      copy/open a QR for the MiniMax Code remote shell (needs the chat sidecar)",
        "  --server     pair a MiniMax Code server host: a machine running only the chat",
        "               sidecar (no clutch web).  Saves the link owner-only off macOS.",
        "",
      ].join("\n"),
    );
    return;
  }
  if (args.has("--shell")) {
    pairShell(args);
    return;
  }
  if (args.has("--server")) {
    pairServer(args);
    return;
  }
  const launchUrl = readLaunchUrl();
  const simulator = args.has("--simulator");
  const chatTokenFile = process.env.CLUTCH_CHAT_TOKEN_FILE ?? join(CLUTCH_HOME, "chat-token");
  const chatToken = existsSync(chatTokenFile) ? readFileSync(chatTokenFile, "utf8").trim() : "";
  if (!chatToken) {
    log(`the native chat sidecar token is missing or empty at ${chatTokenFile} — start or restart clutch-web, then run clutch-pair-ios again.`);
    process.exit(2);
  }
  const origin = simulator ? `http://127.0.0.1:${PORT}` : `https://${detectTailnetHost()}:${PORT}`;
  const name = simulator ? "This Mac" : hostname().replace(/\.local$/, "");
  // Read the token into the link, but never log it.
  const link = pairingLink({ launchUrl, origin, name, chatToken, chatPort: clutchChatPort() });

  if (args.has("--print")) {
    process.stdout.write(`${link}\n`);
    return;
  }
  if (simulator) {
    if (!run("xcrun", ["simctl", "openurl", "booted", link])) {
      log("no booted simulator accepted the link (is the Clutch app installed?).");
      process.exit(1);
    }
    log(`paired the booted simulator with ${origin}.`);
    return;
  }
  deliverLink(link, "pairing-link.txt");
  log(`the app will open ${origin} over Tailscale; the link works until clutch web restarts.`);
}

/**
 * Pair a MiniMax Code server host: this machine runs the chat sidecar only
 * (a Linux server with `mcode` installed and signed in), so the link carries
 * the sidecar's Bearer token and no web launch token at all.  The app stores
 * it as a MiniMax Code host and opens on the Code surface.
 */
function pairServer(args: Set<string>): void {
  const chatTokenFile = process.env.CLUTCH_CHAT_TOKEN_FILE ?? join(CLUTCH_HOME, "chat-token");
  if (!existsSync(chatTokenFile)) {
    log(`${chatTokenFile} not found — start the chat sidecar first (scripts/chat-bridge.sh, or the systemd unit from scripts/install-server-bridge.sh).`);
    process.exit(2);
  }
  const chatToken = readFileSync(chatTokenFile, "utf8").trim();
  if (!chatToken) {
    log(`${chatTokenFile} is empty — restart the chat sidecar.`);
    process.exit(2);
  }
  const host = detectTailnetHost();
  const name = hostname().replace(/\.local$/, "");
  // Name the code engine the server actually runs, so the app opens on the
  // right surface instead of guessing.
  const engine = process.env.CLUTCH_SERVER_ENGINE?.trim()
    || (existsSync("/usr/local/bin/muse-code-acp") || existsSync(join(homedir(), ".local", "bin", "muse-code-acp"))
      ? "muse"
      : existsSync(join(homedir(), ".local", "bin", "zcode")) || existsSync(join(homedir(), ".zcode", "bin", "zcode"))
        ? "zcode"
        : "mcode");
  const link = serverPairingLink({ host, name, chatToken, chatPort: clutchChatPort(), engine });
  if (args.has("--print")) {
    process.stdout.write(`${link}\n`);
    return;
  }
  deliverLink(link, "server-pairing-link.txt");
  log(`the app will reach the MiniMax Code sidecar at https://${host}:${clutchChatPort()} over Tailscale.`);
}

/**
 * Mint the MiniMax Code remote shell link: the sidecar origin on this Mac's
 * Tailscale name plus the chat-bridge Bearer token. Fails clearly when the
 * sidecar has never booted (no token file yet) instead of minting a dead link.
 */
function pairShell(args: Set<string>): void {
  const chatTokenFile = process.env.CLUTCH_CHAT_TOKEN_FILE ?? join(CLUTCH_HOME, "chat-token");
  if (!existsSync(chatTokenFile)) {
    log(`${chatTokenFile} not found — start the chat sidecar first (pm2 clutch-web).`);
    process.exit(2);
  }
  const chatToken = readFileSync(chatTokenFile, "utf8").trim();
  if (!chatToken) {
    log(`${chatTokenFile} is empty — restart the chat sidecar (pm2 restart clutch-web).`);
    process.exit(2);
  }
  const chatPort = clutchChatPort();
  const shellUrl = minimaxShellUrl({ origin: `https://${detectTailnetHost()}:${chatPort}`, chatToken });
  if (args.has("--print")) {
    process.stdout.write(`${shellUrl}\n`);
    return;
  }
  deliverLink(shellUrl, "minimax-shell-link.txt");
  log(`the shell opens over Tailscale; on this Mac use http://127.0.0.1:${chatPort}/minimax-code/ with the same token.`);
}

try {
  main();
} catch (error) {
  log(error instanceof Error ? error.message : String(error));
  process.exit(2);
}
