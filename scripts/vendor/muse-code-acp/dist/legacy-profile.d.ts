import { RequestError } from "@agentclientprotocol/sdk";
export declare const LEGACY_AUTO_REVIEW_MESSAGE: string;
/**
 * w2/m2: a host without the automated reviewer cannot compose a saved
 * `:auto-review` profile. 1.2.1/1.3.0-R3057.1 refuse only `session/resume`
 * with the detail in the message; 1.3.0-R3401.1 also refuses the lease-free
 * `session/read` as `resume_refused_class_c` with the detail in `data.details`.
 */
export declare function isLegacyAutoReviewRefusal(error: unknown): boolean;
/** The actionable ACP error for a refused read; nothing was submitted or replayed. */
export declare function legacyAutoReviewReadError(): RequestError;
//# sourceMappingURL=legacy-profile.d.ts.map