# Vendored @bex-co/muse-code-acp

- Upstream: `@bex-co/muse-code-acp` **0.7.0** from the npm registry
  (<https://github.com/bex-co/muse-code-acp>).
- Vendored on 2026-12-03: copied verbatim from the global npm install, then
  patched as listed below. Every patched region carries a
  "Vendored Clutch patch" comment.
- License: Apache-2.0 (see `LICENSE`; `NOTICE` preserved).

## Why vendored

Native Muse ACP accepts the Contributor Mode and YOLO launch options
(`--contributor-mode on|off`, `--disable-sandbox`, `--trust-workspace`), but
the published adapter silently drops them, so `scripts/muse-code-acp.sh`
refuses adapter mode whenever they are set (`MUSE_CODE_ACP_REQUIRE_NATIVE=1`).
Clutch needs the adapter anyway - only the adapter advertises steering
(`_muse/steer`) - so the adapter must forward the launch options. Until the
patch lands upstream, Clutch carries it here.

## Patches on top of 0.7.0

1. `dist/index.js`: parse `--contributor-mode on|off` (fail closed on a bad
   value), `--disable-sandbox` and `--trust-workspace` from the adapter argv
   into `MUSE_CODE_ACP_LAUNCH_*` env vars instead of ignoring them.
2. `dist/clutch-launch-options.js` (new): maps those env vars back to muse
   CLI flags.
3. `dist/muse-exec.js`, `dist/sdk-control-host.js`, `dist/muse-sdk-host.js`,
   `dist/model-discovery.js`: append the flags to every `muse exec` and
   `muse serve` spawn.
4. `dist/modes.js` + `dist/acp-agent.js`: advertise an `allowAll` approval
   mode on the sdk backend when the host was launched with
   `--disable-sandbox`; it maps to the same automatic approve-once decision
   as `bypassApprovals`.
5. `bin/muse-code-acp` (new): repo-local entry shim. Its presence together
   with `dist/clutch-launch-options.js` is how `scripts/muse-code-acp.sh`
   detects launch-option support.

## Deviations from the npm tarball

- `node_modules/@agentclientprotocol/sdk/dist/v2/schema/zod.gen.d.ts`
  (generated type declarations, 1.1 MB) is omitted: it exceeds the fleet
  relay per-file push limit and is never read at runtime.
- `node_modules/zod/src/` (TypeScript sources and tests) is omitted:
  zod runs from its compiled `index.js`/`v3`/`v4` entries, and the test
  fixtures under `src/` trip the fleet relay secret scan.

## Updating

Re-vendor from a newer upstream release, then reapply the five patches above
(or drop them once upstream accepts the equivalent change).
