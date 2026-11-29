Fix a real bug in the local mlx-audio integration of this macOS app (project `cursor-buddy`, OpenClicky): the auto-started server keeps running after OpenClicky quits.

Observed: after selecting the local provider, `mlx_audio.server` runs as a child process; quitting OpenClicky (⌘Q, Xcode stop, window close) leaves the server and its loaded models alive.

Requirements:
1. Guarantee the child process dies with the app:
   - Start the server in its **own process group** (e.g. `Process` with a shell wrapper `exec setsid …` or posix_spawn attributes) so the whole tree can be signalled at once; store the process group id.
   - On `NSApplication.willTerminateNotification`/`applicationWillTerminate`, on explicit Stop, and when switching provider: send SIGTERM to the group, wait up to ~3 s, then SIGKILL the group.
   - Also handle the abrupt cases: register an `atexit`-style handler plus a `DispatchSourceSignal` for SIGINT/SIGTERM of the app itself, and a "orphan watchdog" — the launched shell wrapper must exit when the parent dies (e.g. wrapper loop that checks `kill -0 <app pid>` every second, or `exec` under a supervising shell that kills the child on SIGHUP).
2. Verify the kill also catches python grandchildren (`mlx_audio.server` may spawn workers) — kill the process group, not only PID.
3. Do not start a second server if one already listens on the port (existing behaviour stays).
4. Add a small "server PID / process group" line to the settings state row and log the terminate/kill sequence, so a future failure is visible.
5. No new dependencies; keep the code readable.

After the change: list edited files with one sentence each and state exactly which events now stop the server (quit via ⌘Q, Xcode stop, Stop button, provider switch, app crash/kill).
