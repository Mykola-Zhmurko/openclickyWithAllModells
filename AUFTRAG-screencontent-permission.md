# Task: "Screen Content" must reflect the real ScreenCaptureKit capability

## Problem
In the Permissions panel the row "Screen Content" shows "Needs permission" even
though Screen Recording is granted in System Settings and screen captures work.
Cause: `hasScreenContentPermission` is derived only from the stored UserDefaults
flag `hasScreenContentPermission` (`CompanionManager.refreshAllPermissions()`,
line ~3830). That flag is written only by `requestScreenContentPermission()`,
so a grant made in System Settings never reaches it.

## Changes

### 1. cursor-buddy/CompanionManager.swift

a) Next to `@Published private(set) var isRequestingScreenContent = false`
   (just above `func requestScreenContentPermission()`), add:

```swift
@Published private(set) var isProbingScreenContent = false
private var didProbeScreenContentThisLaunch = false

/// Screen Content is a ScreenCaptureKit capability, not a stored choice, so the
/// only truthful answer comes from a real call. macOS couples it to Screen
/// Recording, therefore the probe only runs once that permission is granted.
func probeScreenContentPermissionIfNeeded() {
    guard hasScreenRecordingPermission else { return }
    guard !isProbingScreenContent, !didProbeScreenContentThisLaunch else { return }
    didProbeScreenContentThisLaunch = true
    isProbingScreenContent = true
    Task {
        var granted = false
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            granted = !content.displays.isEmpty
        } catch {
            granted = false
        }
        await MainActor.run {
            isProbingScreenContent = false
            hasScreenContentPermission = granted
            UserDefaults.standard.set(granted, forKey: "hasScreenContentPermission")
            print("Screen content probe — granted: \(granted)")
        }
    }
}
```

b) In `refreshAllPermissions()` replace exactly these two lines

```swift
        let persistedScreenContentPermission = UserDefaults.standard.bool(forKey: "hasScreenContentPermission")
        hasScreenContentPermission = hasScreenRecordingPermission && persistedScreenContentPermission
```

with

```swift
        // The stored flag only avoids asking macOS again. A grant made in System
        // Settings never touches it, so the probe below is the source of truth.
        let persistedScreenContentPermission = UserDefaults.standard.bool(forKey: "hasScreenContentPermission")
        if hasScreenRecordingPermission != previouslyHadScreenRecording {
            didProbeScreenContentThisLaunch = false
        }
        hasScreenContentPermission = hasScreenRecordingPermission
            && (persistedScreenContentPermission || hasScreenContentPermission)
        if hasScreenRecordingPermission && !persistedScreenContentPermission {
            probeScreenContentPermissionIfNeeded()
        }
```

Also extend the existing debug print in `refreshAllPermissions()` so the
`screenContent` value is logged when it changes: add
`|| previouslyHadScreenContentContent`-style comparison only as follows — declare
`let previouslyHadScreenContent = hasScreenContentPermission` next to the other
`previouslyHad…` locals and add `|| previouslyHadScreenContent != hasScreenContentPermission`
to the `if` that guards the print. Do not change anything else in that function.

### 2. cursor-buddy/OpenClickySettingsWindowManager.swift

The Screen Content row currently offers "Open Settings", which opens the Screen
Recording pane where nothing is missing. Give it its own action.

Replace the existing `permissionRow(title:statusText:isGranted:settingsURL:)`
(line ~2806) with the same body plus two extra defaulted parameters, and render
the button accordingly:

```swift
    private func permissionRow(
        title: String,
        statusText: String,
        isGranted: Bool,
        settingsURL: URL? = nil,
        actionTitle: String = "Open Settings",
        action: (() -> Void)? = nil
    ) -> some View {
```

In the button part:

```swift
            Button(actionTitle) {
                if let action {
                    action()
                } else if let settingsURL {
                    NSWorkspace.shared.open(settingsURL)
                }
            }
            .controlSize(.small)
```

Then in `permissionsPanel` pass for Screen Content:

```swift
                permissionRow(
                    title: "Screen Content",
                    isGranted: companionManager.hasScreenContentPermission,
                    actionTitle: "Grant",
                    action: { companionManager.requestScreenContentPermission() }
                )
```

Leave every other row untouched (they keep `settingsURL:`).

## Do not
- Do not touch any other file, formatting, ordering or existing comments.
- Do not add new .swift files (none may be added to the Xcode target).

## Report
Changed files with one sentence each, and in two lines what the user will see
instead of "Screen Content: Needs permission".
