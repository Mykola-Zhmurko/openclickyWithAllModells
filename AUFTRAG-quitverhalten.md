Change the quit behaviour of this menu-bar app (project `cursor-buddy`, OpenClicky) — the user wants ⌘Q to close the windows only, while the app and the local mlx-audio server keep running.

Requirements:
1. **⌘Q (Command-Q) must not terminate the app.** It closes/hides the visible windows (settings window, panel, overlays) and leaves the app, the menu-bar item, the hotkeys and the running mlx-audio server alive. Implement with `applicationShouldTerminate(_:)` returning `.terminateCancel` after closing the windows (and hiding the app via `NSApp.hide(nil)` so focus returns to the previous app). Make it work for both the app menu item and any programmatic `NSApp.terminate` that comes from the standard menu.
2. **A real quit must still exist** and must stop everything: add/keep an explicit menu entry "OpenClicky beenden" (title style of the existing German/localised UI) with the key equivalent ⌥⌘Q. That path terminates the app and runs the existing shutdown sequence (stop child processes: mlx-audio server with its process group, SIGTERM → 3 s → SIGKILL, plus the existing atexit/signal handlers).
3. Keep the already working shutdown paths for **Xcode Stop / crash / SIGKILL**: the orphan watchdog must still clean up the server when the process really dies.
4. Do not change the Stop button or provider-switch behaviour.
5. Log both cases distinctly (window close vs real quit) so the behaviour is verifiable in the log.
6. Simple, readable code, no new dependencies.

After the change list the edited files with one sentence each and state exactly what ⌘Q does now and what ⌥⌘Q does.
