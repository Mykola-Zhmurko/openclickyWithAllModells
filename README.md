# Klick

Klick is a native macOS menu-bar AI assistant by [Mykola Zhmurko](https://github.com/Mykola-Zhmurko), built on [OpenClicky](https://github.com/jasonkneen/openclicky) by [Jason Kneen](https://github.com/jasonkneen) and inspired by the original [Clicky](https://github.com/farzaa/clicky) by Farza.

Press a key, ask out loud or type, and Klick helps right where you are: it sees your screen, explains what is on it, points at the right button, and can run longer tasks as an agent.

## What it does

- Push-to-talk voice help and dictated text
- Screen-aware answers: it looks at the screen you are using
- A second cursor that points at the element it means
- Image gallery results, reports, PDFs, DOCX and spreadsheets
- Agent work: files, shell, GitHub via MCP, frontend builds and previews
- Native computer use as a last-mile fallback

## Local or cloud, never mixed by accident

- **Local:** LLMs on Apple Silicon through MLX (`mlx_lm` for chat, `mlx_audio` for speech-to-text and text-to-speech). No API key, no internet, nothing leaves the Mac.
- **Cloud:** OpenAI, Anthropic, Gemini and Deepgram with your own API key.

Only one local model server runs at a time, so RAM stays at one model instead of two.

## Requirements

- macOS 14.2 or newer, Apple Silicon
- Xcode with the macOS SDK and a signing team
- Your own API keys, kept outside the repository

## Build and run

```sh
open cursor-buddy.xcodeproj
```

In Xcode: pick the `cursor-buddy` scheme, set your signing team, press `Cmd+R`, and grant Accessibility, Microphone and Screen Recording when macOS asks. Build from Xcode, not `xcodebuild` — macOS ties those permissions to the signed app, and command-line builds cause permission loops.

## Credits

Klick is maintained by [Mykola Zhmurko](https://github.com/Mykola-Zhmurko). It builds on [OpenClicky](https://github.com/jasonkneen/openclicky) by [Jason Kneen](https://github.com/jasonkneen), which builds on the original open-source Clicky work:

- Original project: [farzaa/clicky](https://github.com/farzaa/clicky) by Farza ([@farzaa](https://github.com/farzaa), [@FarzaTV](https://x.com/farzatv))
- Ideas and patterns also come from [@danpeg](https://github.com/danpeg)'s [danpeg/clicky](https://github.com/danpeg/clicky) and [@milind-soni](https://github.com/milind-soni)'s [milind-soni/tiptour-macos](https://github.com/milind-soni/tiptour-macos)

## License

MIT. Copyright 2026 Jason Kneen; modifications copyright 2026 Mykola Zhmurko. Portions are derived from or informed by the upstream MIT-licensed projects credited above.
