#!/usr/bin/env bash
# Shellular ACP spawn for Muse Code.  Stdout is JSON-RPC only — every
# diagnostic below goes to stderr.
#
# Current Muse Code builds expose experimental ACP v1 directly as `muse acp`.
# Older builds still work through the community `@bex-co/muse-code-acp`
# MSP-to-ACP adapter.  The Mac saved-login route starts the bundled desktop
# helper directly; other hosts probe native support before adapter fallback.
# Older Muse builds with the helper require explicit adapter mode.
#
# Deliberately does not source lib/clutch-env.sh: Muse Code is not the DSH
# engine, so it has no use for Clutch's engine home.  Same rule as grok.
set -euo pipefail

die() { printf 'muse-code-acp: %s\n' "$1" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
GUI_BROKER="$(cd -- "${SCRIPT_DIR}/../bridges/muse" && pwd -P)/gui-acp.py"

BACKEND="${MUSE_CODE_ACP_BACKEND:-auto}"
case "$BACKEND" in
  auto|native|adapter) ;;
  *) die "MUSE_CODE_ACP_BACKEND must be auto, native, or adapter" ;;
esac

# Host launch settings are native ACP options; an adapter that cannot forward
# them must never accept a turn after silently discarding them.  Supporting
# adapters (the repo-vendored one) are detected after resolution below; any
# other adapter build still fails closed.
REQUIRE_NATIVE="${MUSE_CODE_ACP_REQUIRE_NATIVE:-0}"

# 1. The adapter.  An explicit MUSE_CODE_ACP_BIN wins, then PATH, then the
#    usual global-install prefixes (a GUI app's PATH is often thinner than an
#    interactive shell's).
#
#    MUSE_CODE_ACP_SEARCH_PATHS replaces that list with colon-separated
#    directories, so a machine that keeps the adapter outside the global
#    npm prefix (the fleet runtime does) can point at it exactly, and a
#    machine that must not find a stray global copy can point somewhere
#    empty.
find_adapter() {
  if [ -n "${MUSE_CODE_ACP_BIN:-}" ] && [ -x "$MUSE_CODE_ACP_BIN" ]; then
    printf '%s' "$MUSE_CODE_ACP_BIN"; return 0
  fi
  # An explicit MUSE_CODE_ACP_SEARCH_PATHS pins the adapter: the fleet
  # runtime uses it to say exactly which adapter runs, so when it is set
  # those directories - and only those - are searched.
  if [ -n "${MUSE_CODE_ACP_SEARCH_PATHS:-}" ]; then
    local explicit_dir
    local explicit_saved_ifs="$IFS"
    IFS=':'
    for explicit_dir in $MUSE_CODE_ACP_SEARCH_PATHS; do
      IFS="$explicit_saved_ifs"
      if [ -n "$explicit_dir" ] && [ -x "$explicit_dir/muse-code-acp" ]; then
        printf '%s' "$explicit_dir/muse-code-acp"; return 0
      fi
      IFS=':'
    done
    IFS="$explicit_saved_ifs"
    return 1
  fi
  # The repo-vendored adapter is the only build guaranteed to forward the
  # native launch options, so it wins over PATH and global installs.
  local vendored="${SCRIPT_DIR}/vendor/muse-code-acp/bin/muse-code-acp"
  if [ -x "$vendored" ]; then
    printf '%s' "$vendored"; return 0
  fi
  local found
  if found="$(command -v muse-code-acp 2>/dev/null)"; then printf '%s' "$found"; return 0; fi
  local candidates="${HOME}/.local/bin:$(npm prefix -g 2>/dev/null)/bin:/opt/homebrew/bin:/usr/local/bin"
  local dir
  local saved_ifs="$IFS"
  IFS=':'
  for dir in $candidates; do
    IFS="$saved_ifs"
    [ -n "$dir" ] || continue
    if [ -x "$dir/muse-code-acp" ]; then printf '%s' "$dir/muse-code-acp"; return 0; fi
    IFS=':'
  done
  IFS="$saved_ifs"
  return 1
}

# Launch options (Contributor Mode / YOLO) only work through an adapter that
# forwards them; a supporting build ships dist/clutch-launch-options.js next
# to its bin/ entry point.
adapter_supports_launch_options() {
  local adapter_dir
  adapter_dir="$(cd -- "$(dirname -- "$1")" && pwd -P)"
  [ -f "$adapter_dir/../dist/clutch-launch-options.js" ]
}

# 2. The Muse host.  The adapter defaults to PATH discovery, but a GUI-launched
#    client does not inherit the shell PATH, so point it at the `muse`
#    launcher explicitly.  The launcher — not a versioned `muse-bin-*` — is the
#    durable target: the adapter's own docs note that pinning an old launcher
#    cache does not survive the launcher's update-and-prune cycle.
find_muse() {
  if [ -n "${MUSE_CODE_EXECUTABLE:-}" ] && [ -x "$MUSE_CODE_EXECUTABLE" ]; then
    printf '%s' "$MUSE_CODE_EXECUTABLE"; return 0
  fi
  local found
  if found="$(command -v muse 2>/dev/null)"; then printf '%s' "$found"; return 0; fi
  if [ -x "$HOME/.local/bin/muse" ]; then printf '%s' "$HOME/.local/bin/muse"; return 0; fi
  return 1
}

if ! MUSE_HOST="$(find_muse)"; then
  printf 'muse-code-acp: muse not found on PATH — install Muse Code, or set MUSE_CODE_EXECUTABLE\n' >&2
  exit 1
fi
export MUSE_CODE_EXECUTABLE="$MUSE_HOST"

native_supported() {
  local gate="${MUSE_EXPERIMENTAL_ACP:-on}"
  MUSE_EXPERIMENTAL_ACP="$gate" "$MUSE_HOST" acp --help >/dev/null 2>&1 &
  local probe_pid=$!
  local ticks=0
  while kill -0 "$probe_pid" >/dev/null 2>&1; do
    if (( ticks >= 50 )); then
      kill "$probe_pid" >/dev/null 2>&1 || true
      sleep 0.2
      kill -KILL "$probe_pid" >/dev/null 2>&1 || true
      wait "$probe_pid" 2>/dev/null || true
      return 1
    fi
    sleep 0.1
    ((ticks += 1))
  done
  if wait "$probe_pid"; then
    return 0
  fi
  return 1
}

find_gui_helper() {
  local candidate
  local candidates=()
  if [ -n "${CLUTCH_MAC_APP:-}" ]; then
    candidates+=("${CLUTCH_MAC_APP}/Contents/Helpers/ClutchMuseACP.app")
  fi
  candidates+=("${HOME}/Applications/Clutch.app/Contents/Helpers/ClutchMuseACP.app")
  candidates+=("/Applications/Clutch.app/Contents/Helpers/ClutchMuseACP.app")
  for candidate in "${candidates[@]}"; do
    if [[ "$candidate" = /* && -x "$candidate/Contents/MacOS/ClutchMuseACP" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

find_python3() {
  local found
  if found="$(command -v python3 2>/dev/null)" && [[ "$found" != /usr/bin/python3 && -x "$found" ]]; then
    printf '%s' "$found"
    return 0
  fi
  local candidate
  for candidate in "${HOME}/.local/bin/python3" /opt/homebrew/bin/python3 /usr/local/bin/python3; do
    if [ -x "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  # Apple's python3 shim can open the Command Line Tools installer when its
  # toolchain is absent; accept it only after finding the installed tool.
  local developer_dir
  if [[ -x /usr/bin/python3 && -x /usr/bin/xcode-select ]] &&
     developer_dir="$(/usr/bin/xcode-select -p 2>/dev/null)" &&
     [[ -x "$developer_dir/usr/bin/python3" ]]; then
    printf '%s' /usr/bin/python3
    return 0
  fi
  return 1
}

if [ "$BACKEND" != "adapter" ]; then
  if [ "$(uname -s 2>/dev/null || true)" = "Darwin" ] && [ -z "${META_API_KEY:-}" ]; then
    if HELPER_APP="$(find_gui_helper)" && [ -f "$GUI_BROKER" ]; then
      export MUSE_EXPERIMENTAL_ACP="${MUSE_EXPERIMENTAL_ACP:-on}"
      PYTHON3="$(find_python3)" || die "Python 3 is unavailable for the bundled Muse desktop helper"
      exec "$PYTHON3" "$GUI_BROKER" "$HELPER_APP" "$MUSE_HOST" "$@"
    fi
  fi
  # Steering: native Muse ACP (1.4.x) does not advertise _muse/steer, while the
  # adapter does.  In auto mode prefer the adapter when it is installed so the
  # Steer button works, including launches with settings (REQUIRE_NATIVE)
  # when the adapter forwards them.  Native stays first for an explicit
  # native backend and MUSE_CODE_ACP_PREFER_NATIVE=1.
  if [ "$BACKEND" = "auto" ] && [ "${MUSE_CODE_ACP_PREFER_NATIVE:-0}" != "1" ]; then
    if ADAPTER="$(find_adapter)"; then
      # With launch options requested, only an adapter that forwards them may
      # take the launch; anything else must fall through to native.
      if [ "$REQUIRE_NATIVE" != "1" ] || adapter_supports_launch_options "$ADAPTER"; then
        exec "$ADAPTER" "$@"
      fi
    fi
  fi
  if native_supported; then
    export MUSE_EXPERIMENTAL_ACP="${MUSE_EXPERIMENTAL_ACP:-on}"
    exec "$MUSE_HOST" acp "$@"
  fi
  if [ "$BACKEND" = "native" ]; then
    die "native ACP is unavailable — update Muse Code, set MUSE_EXPERIMENTAL_ACP=on, or use MUSE_CODE_ACP_BACKEND=adapter"
  fi
  if [ "$REQUIRE_NATIVE" = "1" ]; then
    # Launch options requested but native unsupported: a launch-option-capable
    # adapter satisfies them; anything else fails closed.
    if ADAPTER="$(find_adapter)" && adapter_supports_launch_options "$ADAPTER"; then
      exec "$ADAPTER" "$@"
    fi
    die "native ACP is unavailable — update Muse Code, set MUSE_EXPERIMENTAL_ACP=on, or use MUSE_CODE_ACP_BACKEND=adapter"
  fi
fi

ADAPTER="$(find_adapter)" || die "native ACP is unavailable and muse-code-acp was not found — update Muse Code or install the fallback with: npm install -g @bex-co/muse-code-acp"
if [ "$REQUIRE_NATIVE" = "1" ] && ! adapter_supports_launch_options "$ADAPTER"; then
  die "YOLO and Contributor Mode settings require native Muse ACP"
fi
exec "$ADAPTER" "$@"
