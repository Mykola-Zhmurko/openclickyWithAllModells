Add a free-text model ID for custom OpenAI-compatible providers in this macOS app (project `cursor-buddy`, product OpenClicky).

Problem: the "Agent Mode Model" picker only offers fixed GPT ids (`gpt-5.6-sol` …). When the user points the hosted/custom endpoint at another provider (e.g. `https://api.deepseek.com/v1`), that GPT id is sent to the other provider and every request fails with "model not found" — even a plain text question. The official DeepSeek id is `deepseek-flash` (model DeepSeek-V4.1-Flash, supports text and image input), plus `deepseek-v4-pro`.

Requirements:
1. New persisted setting `customProviderModelID` (UserDefaults), default empty string.
2. In the Settings UI, on the provider/advanced-provider page that already holds the custom base URL and the API key, add a text field "Custom model ID" with a placeholder like `deepseek-flash` and a short subtitle: it is used whenever a custom base URL is set; empty keeps the model picked above.
3. Resolution rule, applied in ONE place (a small helper, e.g. on the settings/session object) and used everywhere a model id is chosen for requests:
   - if `customProviderModelID` is not empty AND a custom base URL is configured → use the custom id,
   - otherwise keep the current behaviour (picked GPT model / local model id).
   Apply it to the normal text/voice answer pipeline and to Agent Mode / Codex calls (`OpenAIAPI`, `CompanionManager+AIResponsePipeline`, `CodexPointDetector.testCodexExecArguments` and any other place that hardcodes or forwards the model id) — the trace must show the resolved id.
4. Show the resolved model id in the UI where the current model is displayed, so the user can see what is actually sent.
5. Do not change the DeepSeek/base-URL handling itself and do not add provider-specific code — the field stays generic.
6. Simple, readable code, no new dependencies.

After the change list the edited files with one sentence each and name every call site where the resolution helper is now used.
