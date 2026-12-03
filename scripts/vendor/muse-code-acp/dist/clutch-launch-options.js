// Vendored Clutch patch (see VENDORING.md): native Muse ACP launch options.
// index.js parses --contributor-mode/--disable-sandbox/--trust-workspace from
// the adapter argv into these env vars; every muse spawn forwards them so
// Contributor Mode and YOLO behave exactly as on native Muse ACP.
export function museLaunchOptionArgs(env) {
    const e = env ?? process.env;
    const args = [];
    const contributorMode = e.MUSE_CODE_ACP_LAUNCH_CONTRIBUTOR_MODE;
    if (contributorMode === "on" || contributorMode === "off")
        args.push("--contributor-mode", contributorMode);
    if (e.MUSE_CODE_ACP_LAUNCH_DISABLE_SANDBOX === "1")
        args.push("--disable-sandbox");
    if (e.MUSE_CODE_ACP_LAUNCH_TRUST_WORKSPACE === "1")
        args.push("--trust-workspace");
    return args;
}
