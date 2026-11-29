# Task — Settings window: reduce to 4 tabs and remove cloud-only controls

Target app: OpenClicky (SwiftUI macOS app). Repo root: the directory this file lives in.

Touch exactly ONE file: `cursor-buddy/OpenClickySettingsWindowManager.swift`.
Do NOT touch `cursor-buddy.xcodeproj/project.pbxproj`, do NOT add new files, do NOT reformat
or reorder unrelated lines, do NOT rename symbols other than the ones named below.

Context: the user has no cloud API keys (no OpenAI, no Anthropic, no ElevenLabs/Deepgram/Cartesia).
Cloud provider credentials, cloud model grids and hosted-endpoint fields are therefore dead UI.
The window currently has 8 tabs; it must have 4: **Basic, Models, Agents, System**.

---

## 1. Reduce the section enum (currently near line 172)

Replace the whole `private enum OpenClickySettingsSection` declaration with:

```swift
private enum OpenClickySettingsSection: String, CaseIterable, Identifiable {
    case basic
    case models
    case agents
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .basic: return "Basic"
        case .models: return "Models"
        case .agents: return "Agents"
        case .system: return "System"
        }
    }

    var systemImageName: String {
        switch self {
        case .basic: return "gearshape"
        case .models: return "cpu"
        case .agents: return "person.2"
        case .system: return "server.rack"
        }
    }
}
```

## 2. `sectionSubtitle` (near line 497)

Replace the whole switch with exactly these cases:

```swift
        switch selectedSection {
        case .basic:
            return "Everyday voice controls, appearance, and in-app computer use."
        case .models:
            return "Offline models: what is installed, what the runtime starts, and which model answers."
        case .agents:
            return "Specialist agents, scheduled prompts, and Agent Mode defaults."
        case .system:
            return "macOS access permissions, Google Workspace, logs, and utilities."
        }
```

## 3. `.onChange(of: selectedSection)` (near line 419)

The old cases `.connections` and `.permissions` no longer exist. Replace the body with:

```swift
        .onChange(of: selectedSection) { _, newSection in
            if newSection == .system {
                if !gogCLIStatus.isInstalled, !isRefreshingGogCLIStatus {
                    refreshGogCLIStatus()
                }
                refreshNotificationAuthorizationStatus()
            }
        }
```

## 4. `selectedPanel` (near line 564)

Replace the whole switch with:

```swift
        switch selectedSection {
        case .basic:
            basicPanel
        case .models:
            modelsPanel
        case .agents:
            agentsPanel
        case .system:
            systemPanel
        }
```

## 5. Basic tab

In `basicPanel` (near line 586):

- Delete the `settingsGroup("Permission status") { … }` block (the three rows Accessibility,
  Screen Recording, Microphone) — those rows now live in the System tab.
- Append `computerUsePanel` as the LAST element of the panel's `VStack`, after the
  `settingsGroup("Cursor appearance") { … }` group.

In `computerUsePanel` (near line 1966):

- Delete the `settingsGroup("Screen pointing model") { … }` block (the cloud Claude/GPT grid).
- Keep everything else in that panel unchanged: "Computer use backend", "Native CUA Swift",
  "Actions", "Automation access".

## 6. Models tab — rename `superAdvancedPanel`

- Rename the computed property `superAdvancedPanel` to `modelsPanel`.
- Inside it, BEFORE the existing `settingsGroup("Local inference runtime")`, prepend this group:

```swift
            settingsGroup("Voice response model") {
                valueRow(
                    title: "Apple On-Device",
                    subtitle: isAppleVoiceModelActive
                        ? "Active. Listening, thinking, and speech run on this Mac."
                        : "Cloud voice models are removed from this build. Choose Apple On-Device to keep replies on-device.",
                    systemImageName: isAppleVoiceModelActive ? "checkmark.circle" : "exclamationmark.triangle"
                )

                if !isAppleVoiceModelActive {
                    actionRow(title: "Use Apple On-Device", systemImageName: "cpu") {
                        companionManager.setSelectedModel(OpenClickyModelCatalog.appleFoundationModelID)
                    }
                }
            }
```

- Add this helper next to the panel (a new `private var`, placed directly above `modelsPanel`):

```swift
    private var isAppleVoiceModelActive: Bool {
        OpenClickyModelCatalog.voiceResponseModel(withID: companionManager.selectedModel).id
            == OpenClickyModelCatalog.appleFoundationModelID
    }
```

## 7. Agents tab — agents + automations + Agent Mode defaults

Replace the existing `agentsPanel` (near line 2281) and delete the now-unneeded
`automationsPanel` property. New body:

```swift
    private var agentsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroup("Agent Mode") {
                valueRow(
                    title: "Active model",
                    subtitle: session.resolvedModel,
                    systemImageName: "cpu"
                )

                valueRow(
                    title: "Endpoint",
                    subtitle: codexAgentEndpointSummary,
                    systemImageName: "network"
                )

                textFieldRow(
                    title: "Working directory",
                    subtitle: "Default folder used by new agent turns.",
                    systemImageName: "folder",
                    placeholder: FileManager.default.homeDirectoryForCurrentUser.path,
                    text: Binding(
                        get: { session.workingDirectoryPath },
                        set: { newValue in
                            session.workingDirectoryPath = newValue
                            UserDefaults.standard.set(newValue, forKey: "clickyCodexWorkingDirectory")
                        }
                    ),
                    openPath: { session.workingDirectoryPath }
                )

                actionRow(title: "Warm up Agent Mode", systemImageName: "bolt") {
                    companionManager.warmUpCodexAgentMode()
                }
            }

            settingsGroup("Agent dock position") {
                AgentParkingPositionPicker(
                    selection: Binding(
                        get: { companionManager.agentParkingPosition },
                        set: { companionManager.setAgentParkingPosition($0) }
                    ),
                    calibrationChanged: { position, offset in
                        companionManager.setAgentParkingCalibrationOffset(offset, for: position)
                    }
                )
                .padding(.horizontal, 4)
                .padding(.vertical, 10)
            }

            OpenClickyAgentsSettingsSection(companion: companionManager)

            OpenClickyAutomationsSettingsSection(companion: companionManager)
        }
    }
```

If the parameter labels of `textFieldRow` or `AgentParkingPositionPicker` differ from the code
above, copy them verbatim from the deleted `advancedProvidersPanel` block instead of guessing.

## 8. System tab — permissions + connections

Add a new computed property next to `permissionsPanel`:

```swift
    private var systemPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            permissionsPanel
            connectionsPanel
        }
    }
```

## 9. Remove the cloud panels

Delete these two computed properties completely, INCLUDING their bodies:

- `advancedProvidersPanel` (near line 1448) — provider keys, hosted endpoint, custom model ID,
  listening/playback provider pickers, cloud "Agent Mode Model" grid.
- `advancedVoiceProviderPanel` (near line 1309) — cloud "Response voice model" grid and the
  provider pickers.

Keep every other helper, `@State` and `@AppStorage` property as it is, even if it becomes
unreferenced (`loadConfiguredSecretsForEditing()`, `shouldShow…` flags, `customProviderModelID`,
`codexConfigSyncMessage`, `syncCodexProviderSettings()`, `commitCodexAgentBaseURLDraft()` …).
Do NOT delete `localMLXAudioSettingsGroup`, `voiceRouteOverview`, `permissionsPanel`,
`connectionsPanel`, `computerUsePanel`, `superAdvancedPanel`-renamed-`modelsPanel`,
`localModelInstallsGroup`.

## 10. Checks to run before reporting

1. `grep -n "advancedProviders\|advancedVoiceProviderPanel" cursor-buddy/OpenClickySettingsWindowManager.swift`
   → only permitted leftovers are the two deleted definitions; there must be no call site.
2. `grep -n "case \.\(advancedProviders\|computerUse\|permissions\|automations\|connections\)" cursor-buddy/OpenClickySettingsWindowManager.swift`
   → must return nothing.
3. `grep -c "private var .*Panel" cursor-buddy/OpenClickySettingsWindowManager.swift`
   → report the number.
4. `grep -c "permissionRow(" cursor-buddy/OpenClickySettingsWindowManager.swift` → report the number.
5. Confirm the enum has exactly 4 cases.

Do NOT try to build (no Swift toolchain on this machine).

## 11. Report back

- Changed files, one sentence each.
- The four tab titles as they now appear.
- Where each old tab's content went (one line per old tab: advancedProviders, computerUse,
  permissions, automations, connections, models, agents, basic).
- The output of the four grep checks.
- Two lines describing the observable behaviour in the window (sidebar entries, what appears
  under each entry).
