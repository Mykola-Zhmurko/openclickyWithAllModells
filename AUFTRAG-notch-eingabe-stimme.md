Fix two broken input paths in this macOS app (project `cursor-buddy`, OpenClicky). The user cannot use the notch window: typing a prompt and pressing Return / the send arrow does nothing, and the voice shortcut does not react although the local mlx-audio server is running. Work only on the input/focus/feedback paths described below; do not refactor anything else.

Hard rules:
- Do not add dependencies, do not rename public API, keep the existing architecture.
- Minimal, readable Swift (AppKit + SwiftUI as already used), one purpose per change, short functions.
- The build is verified in Xcode later; this machine has no Swift compiler, so be extra careful that every edit is syntactically valid and type-correct (no invented APIs, no new files unless really needed).
- Never change the ⌘Q / ⌥⌘Q behaviour that was just implemented.

Findings that must be fixed:

1. **The notch input never takes keyboard focus when it was opened by hover.**
   `OpenClickyNotchCaptureWindowManager.showExternalHoverInput(on:)` calls
   `dynamicNotchKitBridge.showTextInput(..., focusesInput: false)`, and that path only calls
   `notch.expand(on:)`. The window is a `DynamicNotchPanel` (third-party: styleMask
   `[.borderless, .nonactivatingPanel]`, `canBecomeKey == true`, level `.screenSaver`, shown with
   `orderFrontRegardless()`), so the app stays inactive and is never made key. Result: keystrokes go
   to the app behind the panel.
   Fix: when the user interacts with the input row of the expanded notch (click/tap into the text
   field, click the paperclip, click the send arrow, or any explicit focus request), the app must
   become active and the panel must become key before the field takes focus:
   `NSApp.unhide(nil)` (only when `NSApp.isHidden`), `NSApp.activate(ignoringOtherApps: true)`,
   `notch.windowController?.window?.makeKeyAndOrderFront(nil)`, then request focus.
   Put this in ONE small helper (e.g. `OpenClickyDynamicNotchKitBridge.focusNotchInput()` on the
   bridge, or a model closure `model.focusInput`) so the input row, the chips and the bridge reuse it.
   Hover alone must still NOT activate the app or steal focus — only an explicit interaction may.

2. **A hidden app leaves a visible but dead notch.**
   After the new ⌘Q handling the delegate calls `NSApp.hide(nil)`. Windows can be re-ordered front
   afterwards (hover probe → `showExpanded`), and a visible window of a hidden/inactive app takes no
   keyboard input.
   Fix: every path that presents an input surface for typing (`showTextInput` with
   `focusesInput == true`, the menu-bar quick input, the keyboard-shortcut input, and the start of a
   dictation session) must first call `NSApp.unhide(nil)` when `NSApp.isHidden`, then
   `NSApp.activate(ignoringOtherApps: true)`. Log it once per call as
   `[OpenClicky][Input] restored activation (hidden: <bool>)`.

3. **Sending must work with one click, even if the field was never focused.**
   In `OpenClickyDynamicNotchKitInputRow.submit()` and in the send `Button`, the action must
   activate + key the panel first (see 1), then send. If `model.submitText` is still the default
   no-op closure (never wired), do not swallow the prompt: log
   `[OpenClicky][Input] submit dropped: submitText not wired (chars: <n>)` and show a short inline
   message in the notch ("Input not connected"). If the trimmed text and the attachments are both
   empty, do nothing as today, but nothing else returns silently.

4. **Silent permission/busy guards hide every action.**
   `CompanionManager.showQuickTextInputFromMenuBar()`, `showMainOpenClickyPanelFromShortcut()`,
   `showTextModeInputAtCursor(activationPoint:)` and `showNotchTextInput(...)` start with
   `guard allPermissionsGranted else { return }` and
   `guard !buddyDictationManager.isKeyboardShortcutSessionActiveOrFinalizing else { return }`, so a
   missing permission or a stuck dictation state makes the menu item and the shortcut do nothing at
   all, with no message.
   Fix: replace each silent return with a single logged, user-visible reaction:
   - log `[OpenClicky][Input] blocked: missing permissions <list>` (or `blocked: dictation busy`)
   - show the existing permission/setup surface (the same one the settings step uses) when
     permissions are missing, otherwise show the notch with a one-line message
     ("Microphone permission missing – open Setup" / "Voice session still finishing, try again").
   Use one small private helper `reportInputBlocked(reason:)` instead of duplicating the code.

5. **Voice start failures and a stuck dictation state.**
   `BuddyDictationManager.startPushToTalk(...)` returns early (permission denied, provider not
   configured, start superseded) without any user-visible feedback, and
   `isKeyboardShortcutSessionActiveOrFinalizing` / `isDictationInProgress` are only cleared in
   `resetSessionState()`. If one path skips that, every later voice start is silently ignored.
   Fix:
   - Surface the existing `lastErrorMessage` / `currentPermissionProblem` in the notch status text
     (the bridge already receives voice phase updates) and log the reason for every early return.
   - Add a watchdog: if `isKeyboardShortcutSessionActiveOrFinalizing` is true while
     `isActivelyRecordingAudio == false` and `isFinalizingTranscript == false` for more than 20 s
     without a start request, reset the flags via the existing reset path and log
     `[OpenClicky][Voice] watchdog cleared stale shortcut session`.

6. Diagnostics (needed to verify from the log):
   - `[OpenClicky][Input] notch submit (chars: <n>, method: <ask|agent|screen|skills>)`
   - `[OpenClicky][Input] focus requested (source: <hover|menu|shortcut|click>)`
   - `[OpenClicky][Voice] start (source: <...>, provider: <displayName>, result: <started|blocked:reason>)`

After the change, list every edited file with one sentence, and state exactly what the user should
see now: (a) typing into the notch, (b) pressing Return and the send arrow, (c) the voice shortcut
when it cannot start.
