/**
 * MiniMax driver support — pure engine logic for the Clutch MiniMax bridge.
 *
 * Shellular MiniMax now spawns `dsh --profile minimax-headless` (coding path
 * with MiniMax as the LLM) via `bridges/minimax/minimax-acp.py`.  This TypeScript
 * module remains the model catalog, error classifier, and env contract for
 * BotFleet / package consumers.  HTTP chat URL helpers in `../http-client`
 * stay for direct API callers; they are no longer the Shellular path.
 *
 * ACP runtime (JSON-RPC client, spawn) stays in BotFleet.  See
 * `docs/decisions/0002-acp-core-stays-in-botfleet.md`.
 */
import type { EffortLevel, ModelCatalog, ProviderErrorCode } from "../../shared/contracts.ts";
import type { AcpSupport } from "../../shared/acp-core.ts";
import {
  MINIMAX_API_KEY_ENV,
  MINIMAX_DEFAULT_MODEL,
  minimaxIsAuthenticated,
  minimaxTransformEnv,
} from "../http-client/index.ts";

export {
  MINIMAX_API_KEY_ENV,
  MINIMAX_API_KEY_NAME_ENV,
  MINIMAX_CHAT_COMPLETIONS_PATH,
  MINIMAX_DEFAULT_BASE_URL,
  MINIMAX_DEFAULT_MODEL,
  minimaxChatCompletionsUrl,
  minimaxIsAuthenticated,
  minimaxNormalizeBaseUrl,
  minimaxTransformEnv,
} from "../http-client/index.ts";

const MINIMAX_EFFORT_LEVELS = ["none"] as const satisfies readonly EffortLevel[];

/**
 * Per-model effort levels for MiniMax models.  MiniMax-M3.1-Flash forces
 * thinking on, so its list starts at "low"; the M2.7 family stays on the
 * driver default ("none") via fallback.  MiniMax-M3 carried its own range
 * until it was retired fleet-wide (MiniMax is M3.1 only, owner ruling
 * 2026-11-21/22); a saved M3 selection rewrites onto M3.1-Flash before it
 * reaches this lookup (src/shared/retired-model-ids.ts).
 */
const MINIMAX_PER_MODEL_EFFORT_LEVELS = {
  "MiniMax-M3.1-Flash": ["low", "medium", "high", "xhigh", "max"],
  "MiniMax-M4": ["low", "medium", "high", "xhigh", "max"],
} as const satisfies Readonly<Record<string, readonly EffortLevel[]>>;

export function minimaxSpawnArgs(): string[] {
  return [];
}

/**
 * Effective effort levels for a MiniMax model id: the per-model override
 * when present, otherwise the driver-wide default.
 */
export function minimaxEffortLevelsForModel(modelId: string): readonly EffortLevel[] {
  return MINIMAX_PER_MODEL_EFFORT_LEVELS[modelId as keyof typeof MINIMAX_PER_MODEL_EFFORT_LEVELS] ?? MINIMAX_EFFORT_LEVELS;
}

/** Per-model image support, keyed by catalog id.
 *
 *  The installed pi-ai catalog is the authority: it declares the whole
 *  M2.7 family as `input: [text]`.  A row absent here inherits the
 *  engine-wide {@link minimaxSupport.images} answer.
 *
 *  MiniMax-M3.1-Flash is the stable successor to the retired
 *  MiniMax-M3.1-Flash-Preview: the MiniMax API lists it on the managed and
 *  the direct route, and it declares `input: [text, image, video]`.  The
 *  Preview id was retired on 2026-10-18 (BF-2494 /
 *  minimax/drop-m31-flash-preview) and must not come back.
 *
 *  MiniMax-M3's row left with its catalog row when M3 was retired
 *  fleet-wide (MiniMax is M3.1 only, owner ruling 2026-11-21/22); a saved
 *  M3 selection rewrites onto M3.1-Flash, whose row above answers for it. */
export const MINIMAX_PER_MODEL_IMAGES: Readonly<Record<string, boolean>> = {
  "MiniMax-M3.1-Flash": true,
  "MiniMax-M4": false,
  "MiniMax-M2.7-highspeed": false,
  "MiniMax-M2.7": false,
};

export const STATIC_MINIMAX_MODELS: ModelCatalog = {
  default: MINIMAX_DEFAULT_MODEL,
  options: [
    {
      id: "MiniMax-M3.1-Flash",
      label: "MiniMax M3.1 Flash",
      contextWindow: 1_000_000,
      images: true,
    },
    {
      id: "MiniMax-M4",
      label: "MiniMax-M4",
      contextWindow: 1_000_000,
      images: false,
    },
    {
      id: "MiniMax-M2.7-highspeed",
      label: "MiniMax M2.7 Highspeed",
      contextWindow: 204_800,
      badge: "2x the $",
      badgeTitle:
        "Same 204,800 context as M2.7 at $0.60 / M input and $2.40 / M output — exactly twice MiniMax M3's $0.30 / $1.20.",
      images: false,
    },
    { id: "MiniMax-M2.7", label: "MiniMax M2.7", contextWindow: 204_800, images: false },
  ],
};

export function classifyMinimaxError(error: unknown): ProviderErrorCode | undefined {
  // ACP transports reject with a plain `{ code, message }` object more often
  // than with an `Error`, and String() on one of those is "[object Object]", so
  // the only text worth matching would be lost.  Read `message` off any object
  // that carries one, the way the manifest tier's classifyError already does.
  const message =
    error instanceof Error
      ? error.message
      : typeof error === "object" && error !== null && typeof (error as { message?: unknown }).message === "string"
        ? (error as { message: string }).message
        : String(error ?? "");
  const code = error && typeof error === "object" ? (error as { code?: unknown }).code : undefined;
  const blob = `${code ?? ""} ${message}`.toLowerCase();
  if (/unauthoriz|unauthenticated|invalid api key|invalid_credentials|authentication required|auth.*(fail|missing|required)/.test(blob)) {
    return "invalid_credentials";
  }
  if (/inactive subscription|subscription.*(expired|inactive)|upgrade your (plan|subscription)/.test(blob)) {
    return "inactive_subscription";
  }
  if (/quota|rate.?limit|too many requests|insufficient.?balance|out of credits|credits? exhausted|\b429\b|\b402\b/.test(blob)) {
    return "quota_or_region_restriction";
  }
  if (/overloaded|capacity|service unavailable|bad gateway|upstream|\b502\b|\b503\b|\b504\b/.test(blob)) {
    return "upstream_outage";
  }
  if (/unknown model|model not found|no such model|invalid model/.test(blob)) {
    return "model_catalog_outage";
  }
  return undefined;
}

export const minimaxSupport: AcpSupport = {
  driverKind: "minimaxAgent",
  displayName: "Clutch (MiniMax)",
  // Engine-wide fallback, not the per-model answer: every row in the catalog
  // below carries its own exact `images`, and a consumer that resolves one
  // model reads that row.  M3.1 Flash takes images, so this matches the
  // documented AcpSupport default of yes, which is what a row absent from the
  // catalog would inherit anyway.
  images: true,
  models: STATIC_MINIMAX_MODELS,
  resolveModels: () => STATIC_MINIMAX_MODELS,
  effortLevels: MINIMAX_EFFORT_LEVELS,
  perModelEffortLevels: MINIMAX_PER_MODEL_EFFORT_LEVELS,
  perModelImages: MINIMAX_PER_MODEL_IMAGES,
  mcpServers: true,
  defaultCli: "minimax-acp.sh",
  // ACP at the edge, HTTP underneath.  The frames Clutch sees are JSON-RPC to
  // `dsh --profile minimax-headless`; the engine then calls MiniMax's own API
  // from inside its pi-ai provider route, which is not Clutch's transport.
  // Labelling these frames `minimax.http` put the wrong protocol in front of
  // anyone reading a native transcript, so match the fleet's `<id>.acp`.
  nativeSource: "minimax.acp",
  loginNote: "MiniMax API key missing — set MINIMAX_API_KEY or CLUTCH_MINIMAX_API_KEY_NAME",

  install: {
    command: {
      darwin: "python3 bridges/minimax/minimax-acp.py",
      linux: "python3 bridges/minimax/minimax-acp.py",
      win32: "python bridges/minimax/minimax-acp.py",
    },
    docsUrl: "https://platform.minimax.io",
    needsNode: false,
  },

  spawnArgs: minimaxSpawnArgs as AcpSupport["spawnArgs"],
  resumeMethod: "session/resume",
  transformEnv: minimaxTransformEnv,
  classifyError: (error: unknown) => classifyMinimaxError(error),
  credentialEnv: [MINIMAX_API_KEY_ENV, "CLUTCH_MINIMAX_API_KEY_NAME", "CLUTCH_MINIMAX_BASE_URL", "CLUTCH_MINIMAX_MODEL", "CLUTCH_MINIMAX_PROFILE"],
  pickAuthMethod: () => null,
  authFailure: "continue",
  isAuthenticated: minimaxIsAuthenticated,
  buildPromptText: (turn) => (turn.system ? `${turn.system}\n\n${turn.text}` : turn.text),
};
