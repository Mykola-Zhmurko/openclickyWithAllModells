Add a **local mlx-audio server** as TTS and STT provider in this macOS app (project `cursor-buddy`, OpenClicky), matching the previous Clicky version (Qwen for TTS, Parakeet for STT). The server runs on the user's Mac, needs no API key and speaks an OpenAI-compatible API.

Server facts (verified against the mlx-audio docs — use exactly these):
- Text-to-speech: `POST <base>/v1/audio/speech`, JSON body `{"model": "<tts model id>", "input": "<text>", "voice": "<optional voice>", "speed": 1.0}` → response body is **WAV audio bytes**.
- Speech-to-text: `POST <base>/v1/audio/transcriptions`, `multipart/form-data` with `file` (audio file, WAV) and `model` (stt model id) → JSON `{"text": "..."}`.
- `GET <base>/v1/models` lists loaded models.
- Base URL default `http://127.0.0.1:8010`.

Models already on the Mac (Hugging Face cache, must be usable as defaults):
- TTS: `mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit`
- STT: `mlx-community/parakeet-tdt-0.6b-v3`

Requirements:
1. Settings (persisted): local audio base URL, TTS model id, optional voice, STT model id, plus a "Test" action per direction that reports success or the server error text.
2. Implement a TTS client that POSTs `/v1/audio/speech` and plays the returned WAV (`AVAudioPlayer`), with cancel/stop and an error path that surfaces the server's message.
3. Implement an STT provider that takes the existing microphone capture, writes 16 kHz mono WAV to a temp file, POSTs `/v1/audio/transcriptions` and returns `text` to the normal transcription pipeline (same interface as the existing providers, no duplicated recording code).
4. Register both as selectable providers ("Lokal (mlx-audio)") in the existing provider enumerations/factories so they appear in Settings next to OpenAI/Apple/Parakeet.
5. When a **custom LLM base URL** is configured (e.g. DeepSeek), prefer these local providers automatically for TTS and STT so no OpenAI key is needed; the user's explicit choice still wins.
6. Nothing may require an OpenAI key on this path; log the resolved server URL, model ids and HTTP status.
7. **Remove the built-in providers from the choice entirely.** After this change the only usable TTS and STT are the local mlx-audio ones: OpenAI realtime/transcription, Apple Speech and the FluidAudio/Parakeet provider must no longer appear in the Settings pickers and must never be selected automatically. Keep their code compiling, but unreachable — no OpenAI key prompt, no Apple speech authorisation request, no FluidAudio model download or load.
8. **Nothing built-in may load into memory.** Ensure no eager initialisation at app start: no `AVSpeechSynthesizer` instance created, no FluidAudio `ModelManager`/Parakeet download or load, no OpenAI realtime warm-up when the local audio provider is the configured one. Startup with the local provider must not touch keyboard/camera/speech models — verify every `init()`/`start()` path that previously loaded them.
9. Simple, readable code, no new dependencies, do not touch the OpenAI/Realtime code paths beyond provider selection.

After the change: list edited/added files with one sentence each, and state what the user does in Settings (server start, model ids, test).
