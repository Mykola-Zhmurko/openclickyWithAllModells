Make the app work with a custom OpenAI-compatible endpoint (DeepSeek) for normal text AND voice answers. Project `cursor-buddy` (OpenClicky).

Diagnosis from the user's live log (these are the facts, do not re-derive them):
- Text turns and voice answers run `OpenAIRealtimeSpeechClient` / `OpenAIAPI`, which POST to hardcoded `https://api.openai.com/v1/responses` and `wss://api.openai.com/v1/realtime`. The custom base URL (`https://api.deepseek.com/v1`) and the custom model id (`deepseek-flash`) are ignored on this path, so OpenAI answers `401 Incorrect API key` because the key belongs to DeepSeek.
- The Codex path (“codex_voice_session”) fails with “OpenClicky could not find its bundled Codex executable.” and falls back to the path above.
- DeepSeek offers chat/completions + responses, but **no Realtime API** and no OpenAI key.

Requirements:
1. **One endpoint resolver**, e.g. `OpenAIEndpointResolver` / a method on the settings object: return the effective base URL (custom base URL when the user configured one, else `https://api.openai.com/v1`) and the effective model id (`customProviderModelID` when set). Use it in `OpenAIAPI` (the `/responses` call), every streaming/SSE call site that currently hardcodes `api.openai.com`, and `OpenClickyExternalControlBridge` where it prints/uses the base.
2. **No Realtime for custom endpoints.** When a custom base URL is configured, skip `OpenAIRealtimeSpeechClient` entirely for the answer turn (it cannot work without an OpenAI key) and answer over the normal chat-completions/responses path instead. Speech output then goes through the app's existing system-voice TTS (`AVSpeechSynthesizer` in `CompanionManager`) — no new TTS provider.
3. **Microphone input** for that path: use the existing local/system speech transcription (Apple Speech or the already present transcription providers) instead of OpenAI transcription; if none is configured, surface a short, honest message (“Spracheingabe braucht einen lokalen STT-Anbieter; Text funktioniert.”) instead of a silent failure.
4. Keep the OpenAI behaviour unchanged when no custom base URL is set (defaults must stay exactly as today).
5. Failures must be visible: the existing log lines should show the resolved URL and model so a wrong endpoint is obvious.
6. Do not add dependencies. Keep the change as small as possible and readable.

After the change list edited files with one sentence each, name the call sites switched to the resolver, and state in one sentence what the user should now see: a text question with a DeepSeek key goes to `https://api.deepseek.com/v1` with model `deepseek-flash`.
