Review-only-then-fix pass on uncommitted changes in this Swift project (`cursor-buddy`, OpenClicky). There is NO Swift compiler on this machine, so you must find compile errors by reading the code carefully.

The following files were just edited by a previous agent (input focus / activation / voice feedback work):
- `cursor-buddy/OpenClickyDynamicNotchKitBridge.swift`
- `cursor-buddy/OpenClickyNotchCaptureWindowManager.swift`
- `cursor-buddy/CompanionManager.swift`
- `cursor-buddy/BuddyDictationManager.swift`

Task:
1. Read the edited regions and every caller of the changed signatures:
   - `OpenClickyDynamicNotchKitBridge.showTextInput/showCollapsed/showVoice` (`submitText` is now `((String) -> Void)?`, new `focusSource` parameter)
   - `OpenClickyNotchCaptureWindowManager.showTextInput(accentTheme:focusSource:submitText:)`, `presentNotchInput`, `showInputStatusMessage`, `persistentSubmitText`
   - `CompanionManager.showNotchTextInput(focusSource:submitText:)`, `isTypedInputBlocked()`, `reportInputBlocked(reason:)`, `InputBlockReason`
   - `BuddyDictationManager` watchdog (`shortcutSessionWatchdogTimer`, `staleShortcutSessionSince`, `lastStartRequestedAt`, `logVoiceStart`)
   - `OpenClickyInputActivation.restore()` (new enum in the bridge file) and all call sites
2. Report and fix ONLY genuine compile problems: missing/renamed parameters at call sites, optional/non-optional mismatches, missing declarations, duplicate declarations, actor-isolation misuse (@MainActor calls from non-isolated code), wrong label names, `guard let` on non-optionals, unused-but-required bindings, SwiftUI `.simultaneousGesture` misuse that cannot compile.
3. Do not redesign anything, do not change behaviour that already compiles, do not touch unrelated code, no new dependencies, no new files.
4. Keep every change minimal and readable.

Output: a short list of the problems found (file + line + what was wrong), the exact fixes you applied, and a final statement whether the changes are now consistent (or which problem you could not fix).
