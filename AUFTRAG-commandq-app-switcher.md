OpenClicky (this repo, app target `cursor-buddy`) is a MENU-BAR app. The window-close behaviour of ⌘Q is already correct and must stay: ⌘Q closes/hides the windows, hides the app, and leaves the app, the menu-bar item, the hotkeys and the local mlx-audio server running (`applicationShouldTerminate` returns `.terminateCancel`). ⚨⌘Q does the real quit.

Remaining defect reported by the user: after ⌘Q the app can still be picked in the ⌘-Tab app switcher (and it keeps a Dock icon) although no window is open. That must not happen — a menu-bar app has no place in the app switcher while nothing is open.

Implement exactly this:

1. At launch the app runs as an accessory app: activation policy `.accessory` (no Dock icon, no ⌘-Tab entry).
2. As soon as a real app window is visible (settings window, log viewer, memory window, browser workspace, visual-intelligence workspace, markdown viewer, onboarding), switch to `.regular` so the window can take focus and the app menu with its ⌘Q / ⚨⌘Q / Settings entries works. When the last such window closes, minimises or is hidden, switch back to `.accessory` (and `NSApp.hide(nil)` in the ⌘Q path as today).
3. A window only counts when `isVisible` is true, its `styleMask` contains `.titled`, and it is not system chrome — reuse the existing `isSystemChromeWindow(_:)` helper. The borderless, non-activating panels (menu-bar panel, notch panel, overlays, mini chat, agent dock, HUD) must NEVER flip the policy, otherwise the Dock icon flickers whenever the user clicks the menu-bar icon.
4. Recompute the policy from window lifecycle notifications: `NSWindow.didBecomeVisibleNotification`, `NSWindow.willCloseNotification`, `NSWindow.didMiniaturizeNotification`, `NSWindow.didDeminiaturizeNotification`, plus once at the end of `applicationDidFinishLaunching` and once at the end of the ⌘Q close path in `applicationShouldTerminate`.
5. Debounce in a single `DispatchQueue.main.async` hop, so a close-then-open sequence does not flicker between the two policies.
6. Log every change with the prefix `[OpenClicky][Activation]` and name the new policy plus the window that caused it, e.g. `[OpenClicky][Activation] policy -> .regular (window: OpenClicky Settings)`. In the ⌘Q path log `[OpenClicky][Activation] policy -> .accessory (⌘Q, no window left)`.

Constraints:

- Put the new code in the EXISTING file `cursor-buddy/cursor_buddyApp.swift` (a small `AppActivationPolicyController` / methods on `CompanionAppDelegate`, wired in `applicationDidFinishLaunching`). Do NOT create a new file and do NOT touch `cursor-buddy.xcodeproj/project.pbxproj` — a new file that is not added to the target silently does not compile.
- Keep it small and readable, no new dependencies, no new abstractions beyond the one controller.
- Do not change: the ⌘Q / ⚨⌘Q split, `closeAndHideVisibleWindows()`, the server management, hotkeys, window layout, or any UI text.
- German UI labels stay as they are.

After the change: list every edited file with one sentence each, and state in two lines what ⌘Q does now, what ⚨⌘Q does, and what the user sees in ⌘-Tab with no window open and with the settings window open.
