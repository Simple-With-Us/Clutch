export declare const PROVIDER_EXTENSION = "muse/provider";
export declare const RECOMMENDATION_EXTENSION = "muse/configRecommendations";
export interface ClientProvider {
    providerId: "meta";
    baseUrl: string;
    apiKey: string;
}
/** An explicit endpoint is never reconstructed from a model name or credential. */
export declare function parseClientProvider(value: unknown): ClientProvider;
export declare const GATEWAY_URL_ENV = "MUSE_CODE_ACP_GATEWAY_URL";
export declare const GATEWAY_KEY_ENV = "MUSE_CODE_ACP_GATEWAY_KEY";
/**
 * The same explicit endpoint contract as `muse/provider`, for clients that
 * configure an agent's environment rather than negotiating an extension. Both
 * variables are required together: a URL without a credential would otherwise
 * fall back to the default gateway, which an explicit endpoint never does.
 */
export declare function gatewayFromEnv(env: Record<string, string | undefined>): ClientProvider | undefined;
export declare function providerBinding(provider: ClientProvider): string;
//# sourceMappingURL=client-provider.d.ts.map