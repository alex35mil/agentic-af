// Lists the models a new session in a workspace can use, and the model and thinking level pi would start it with,
// through pi's own SDK: the user's extensions load as pi would load them in the workspace (settings, packages, project
// trust), with no session, so nothing reaches `session_start` and no MCP server connects. Run by the daemon where the
// workspace's sessions run (inside the launch's sandbox for a sandboxed project): it runs the user's extension code.
//
// Run as `node --input-type=module -e <this script> -- <pi package folder> <workspace> <approve|no-approve>` (under
// `-e`, the arguments start at `process.argv[1]`). Prints one JSON object on its own line after the marker line
// `__PITON_MODELS__` (extensions may print while they load):
//   { "models": [{ "provider", "id", "name", "thinking": [level, ...] }],
//     "default": { "model": { "provider", "id" } | null, "thinking": level } }
//
// `models` is pi's available list: providers with credentials (a login in `auth.json`, a key in the environment, or
// what an extension provider's own check accepts). `default` follows pi's own start (`findInitialModel`, not exported,
// so read from its module): the settings' default model when usable, else a known provider's default, else the first
// available; the thinking level from the per-model setting, else the default one, clamped to what the model supports.
//
// The registration fields read here (`pendingProviderRegistrations`, `pendingNativeProviderRegistrations`) aren't
// documented API: docs/pi-findings.md records them as verified, with `providers.mjs` and this script as the probes.
import { findPackageJSON } from "node:module"
import { pathToFileURL } from "node:url"

const [pkg, workspace, approve] = process.argv.slice(1)
const sdk = await import(pathToFileURL(`${pkg}/dist/index.js`).href)
const resolver = await import(pathToFileURL(`${pkg}/dist/core/model-resolver.js`).href)
const piAi = findPackageJSON("@earendil-works/pi-ai", pathToFileURL(`${pkg}/dist/index.js`)).replace(/package\.json$/, "")
const ai = await import(pathToFileURL(`${piAi}dist/index.js`).href)

const projectTrusted = approve === "approve"
const agentDir = sdk.getAgentDir()
const settings = sdk.SettingsManager.create(workspace, agentDir, { projectTrusted })
const loader = new sdk.DefaultResourceLoader({ cwd: workspace, agentDir, settingsManager: settings })
await loader.reload({ resolveProjectTrust: async () => projectTrusted })
const runtime = loader.getExtensions().runtime

const models = await sdk.ModelRuntime.create({ allowModelNetwork: false })
const registered = []
for (const { name, config } of runtime.pendingProviderRegistrations ?? []) {
    models.registerProvider(name, config)
    registered.push(name)
}
for (const { provider } of runtime.pendingNativeProviderRegistrations ?? []) {
    models.registerNativeProvider(provider)
    registered.push(provider.id)
}
// The extensions' providers join the catalog and get their credentials checked, as at pi's start. Each registration
// starts an availability pass of its own without waiting (`void this.refresh()`), and only the latest pass may write
// the snapshot: `getAvailable()` runs a new pass and waits for it, so the answer never comes from a stale one.
await models.refresh({ allowNetwork: false })
const available = [...(await models.getAvailable())]
const initial = await resolver.findInitialModel({
    scopedModels: [],
    isContinuing: false,
    defaultProvider: settings.getDefaultProvider(),
    defaultModelId: settings.getDefaultModel(),
    defaultThinkingLevel: settings.getDefaultThinkingLevel(),
    modelThinkingLevels: settings.getAllModelThinkingLevels(),
    modelRuntime: models,
})
const thinking = initial.model ? ai.clampThinkingLevel(initial.model, initial.thinkingLevel) : "off"

const answer = {
    models: available.map((model) => ({
        provider: model.provider,
        id: model.id,
        name: model.name ?? model.id,
        thinking: ai.getSupportedThinkingLevels(model),
    })),
    default: {
        model: initial.model ? { provider: initial.model.provider, id: initial.model.id } : null,
        thinking,
    },
}
process.stdout.write(`\n__PITON_MODELS__\n${JSON.stringify(answer)}\n`)
process.exit(0)
