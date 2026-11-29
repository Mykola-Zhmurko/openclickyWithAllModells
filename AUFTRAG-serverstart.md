Extend the local mlx-audio feature in this macOS app (project `cursor-buddy`, OpenClicky) so the audio server starts **by itself** as soon as the user selects the local provider and the models are already on disk — no terminal command needed.

Facts on the user's Mac:
- Python venv with mlx-audio 0.6.8: `~/clicky-audio/.venv/bin/python` (fallback `~/clicky-audio/venv/bin/python`).
- Start command that works: `<python> -m mlx_audio.server --host 127.0.0.1 --port 8010 --log-dir ~/Library/Logs/Clicky/audio` (a writable `--log-dir` and a writable working directory are required, otherwise the server dies with `Read-only file system: logs`).
- Models are already in `~/.cache/huggingface/hub`: `models--mlx-community--parakeet-tdt-0.6b-v3` (STT) and `models--mlx-community--Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit` (TTS).
- The server needs no API key; it loads a model lazily on the first request.

Requirements:
1. A `LocalMLXAudioServerController` that can start, stop and report the server state (`.stopped`, `.starting`, `.running`, `.failed(message)`), with the child process launched via `Process`, its stdout/stderr written to `~/Library/Logs/Clicky/audio/mlx-audio-<timestamp>.log`, a writable working directory (`~/Library/Application Support/<bundle id>/mlx-audio/`), and the full command line visible in the log.
2. **Auto-start on selection:** as soon as the local provider is selected (or the app starts with it already selected**), check `GET http://127.0.0.1:<port>/v1/models`; if nothing answers, start the server and poll every 0.5 s for up to 60 s until it answers. Then update the UI state.
3. **Keep it running/stoppable:** do not start a second instance when one is already listening; offer a "Stop" action; stop the child process when the provider switches away or the app terminates (terminate, then kill after a short grace period).
4. **Preflight checks with honest messages** (no silent failure): python binary missing, models not found in the Hugging Face cache (check the two `models--…` folders), port already used by something that is not mlx-audio, server exits within the first seconds (show the last ~20 log lines).
5. Settings: editable python path, host and port (defaults as above), a state row with "Start"/"Stop" and the resolved log path, and the two model IDs that already exist.
6. Nothing here may load models into the app process — the models belong to the server. No new dependencies. Simple readable code.

After the change: list added/edited files with one sentence each, and describe the exact sequence the user sees when he selects the local provider with the models already downloaded.
