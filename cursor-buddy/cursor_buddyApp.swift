//
//  cursor_buddyApp.swift
//  cursor-buddy
//
//  Menu bar-only companion app. No dock icon, no main window — just an
//  always-available status item in the macOS menu bar. Clicking the icon
//  opens a floating panel with companion voice controls.
//

import AppKit
import Carbon
import ServiceManagement
import SwiftUI
import Sparkle
import OCBrowser

@main
struct cursor_buddyApp: App {
    @NSApplicationDelegateAdaptor(CompanionAppDelegate.self) var appDelegate

    var body: some Scene {
        // The app lives entirely in the menu bar panel managed by the AppDelegate.
        // This empty Settings scene satisfies SwiftUI's requirement for at least
        // one scene, while the app menu command below routes to OpenClicky's full
        // custom settings dialog instead of showing this placeholder scene.
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.showSettingsWindowFromApplicationMenu()
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            CommandGroup(replacing: .appTermination) {
                Button("Fenster schließen") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)

                Button("OpenClicky beenden") {
                    appDelegate.quitApplication(reason: "app_menu_option_cmd_q")
                }
                .keyboardShortcut("q", modifiers: [.command, .option])
            }

            CommandMenu("Tools") {
                Button("Visual Intelligence…") {
                    appDelegate.showVisualIntelligenceWorkspaceFromApplicationMenu()
                }
                .keyboardShortcut("v", modifiers: [.command, .option])

                Button("Meeting Notes…") {
                    appDelegate.showVisualIntelligenceWorkspaceFromApplicationMenu()
                }
                .keyboardShortcut("m", modifiers: [.command, .option])

                Divider()

                Button("Browser Workspace…") {
                    appDelegate.showBrowserWorkspaceFromApplicationMenu()
                }
                .keyboardShortcut("b", modifiers: [.command, .option])

                Divider()

                Button("Memory Browser…") {
                    appDelegate.showMemoryWindowFromApplicationMenu()
                }

                Button("Open Memory File") {
                    appDelegate.openMemoryFileFromApplicationMenu()
                }

                Button("Open Skills Folder") {
                    appDelegate.openSkillsFolderFromApplicationMenu()
                }

                Button("Log Viewer…") {
                    appDelegate.showLogViewerFromApplicationMenu()
                }

                Divider()

                Button("Settings…") {
                    appDelegate.showSettingsWindowFromApplicationMenu()
                }
            }
        }
    }
}

/// Manages the companion lifecycle: creates the menu bar panel and starts
/// the companion voice pipeline on launch.
@MainActor
final class CompanionAppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private static let sparkleFeedOverrideDefaultsKey = "OpenClickySparkleFeedURLOverride"
    private var menuBarPanelManager: MenuBarPanelManager?
    private let companionManager = CompanionManager()
    private var sparkleUpdaterController: SPUStandardUpdaterController?
    private let activationPolicyController = AppActivationPolicyController()
    private var allowRealTermination = false
    private var realQuitReason: String?
    private var isShuttingDown = false

    /// Triggers a full application termination (including stopping child
    /// processes such as the local mlx-audio server). Standard `NSApp.terminate`
    /// and ⌘Q are intercepted in `applicationShouldTerminate(_:)` to close
    /// windows only.
    static func requestRealQuit(reason: String) {
        if let delegate = NSApp.delegate as? CompanionAppDelegate {
            delegate.quitApplication(reason: reason)
        } else {
            print("[OpenClicky][Quit] Real quit requested without CompanionAppDelegate (reason: \(reason)); calling NSApp.terminate.")
            NSApp.terminate(nil)
        }
    }

    func quitApplication(reason: String) {
        allowRealTermination = true
        realQuitReason = reason
        print("[OpenClicky][Quit] Explicit real quit requested (reason: \(reason)); initiating full shutdown (app + local mlx-audio server).")
        // AppKit's terminate reply can be dropped while the status-item menu is
        // still tracking, so the real quit stops the companion itself and exits
        // the process directly.
        shutdownAndExit()
    }

    private func stopCompanionOnce() {
        guard !isShuttingDown else { return }
        isShuttingDown = true

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 4) {
            print("[OpenClicky][Quit] Shutdown took too long; forcing exit.")
            exit(EXIT_SUCCESS)
        }

        menuBarPanelManager?.hidePanel()
        companionManager.stop()
    }

    private func shutdownAndExit() {
        stopCompanionOnce()
        print("[OpenClicky][Quit] Shutdown sequence finished; exiting process.")
        exit(EXIT_SUCCESS)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("OpenClicky: Starting...")
        print("OpenClicky: Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")")

        // Run as a menu-bar accessory app until a real titled app window is visible.
        activationPolicyController.start()

        // Terminate any duplicate running instances of OpenClicky to prevent port (error 48) and permission conflicts
        let currentApp = NSRunningApplication.current
        let runningApps = NSWorkspace.shared.runningApplications
        if let bundleID = currentApp.bundleIdentifier {
            let duplicateApps = runningApps.filter { app in
                app.bundleIdentifier == bundleID && app.processIdentifier != currentApp.processIdentifier
            }
            for app in duplicateApps {
                print("OpenClicky: Terminating duplicate running instance (PID: \(app.processIdentifier)) to free resources/ports.")
                app.terminate()
            }
            if !duplicateApps.isEmpty {
                // Give the system a brief moment to release TCP sockets and file handles
                Thread.sleep(forTimeInterval: 0.3)
            }
        }

        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 0])
        AppBundleConfiguration.registerDefaults()

        // H15: prune old voice-transcript message logs on launch so the plaintext
        // PII on disk doesn't grow unbounded.
        OpenClickyMessageLogStore.shared.pruneOldMessageLogs()

        ClickyAnalytics.configure()
        ClickyAnalytics.trackAppOpened()
        OpenClickyDesktopNotificationCenter.shared.configure()

        menuBarPanelManager = MenuBarPanelManager(companionManager: companionManager)
        companionManager.start()
        companionManager.scheduleWidgetSnapshotPublish()
        registerAsLoginItemIfNeeded()
        startSparkleUpdater()
        activationPolicyController.scheduleRecompute(reason: "launch")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if allowRealTermination {
            let reason = realQuitReason ?? "explicit_quit"
            print("[OpenClicky][Quit] Real quit confirmed in applicationShouldTerminate (reason: \(reason)); returning .terminateNow so app and child processes (mlx-audio server) shut down.")
            return .terminateNow
        }

        if Self.isSystemShutdownOrLogoutAppleEvent() {
            print("[OpenClicky][Quit] System logout/shutdown detected in applicationShouldTerminate; returning .terminateNow so app and child processes (mlx-audio server) shut down.")
            return .terminateNow
        }

        let closedWindowCount = closeAndHideVisibleWindows()
        sender.hide(nil)
        activationPolicyController.scheduleRecompute(reason: "⌘Q, no window left")
        print("[OpenClicky][Quit] Window-close only (⌘Q / standard terminate intercepted in applicationShouldTerminate): closed/hid \(closedWindowCount) visible window(s) and hid app; returning .terminateCancel (OpenClicky, menu-bar item, hotkeys, and local mlx-audio server remain running).")
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        print("[OpenClicky][Quit] Real quit executing applicationWillTerminate: stopping companion manager and local mlx-audio server.")
        stopCompanionOnce()
    }

    @discardableResult
    private func closeAndHideVisibleWindows() -> Int {
        let count = NSApp.windows.filter { $0.isVisible && !Self.isSystemChromeWindow($0) }.count

        menuBarPanelManager?.hidePanel()
        companionManager.closeAndHideVisibleWindows()
        OpenClickyBrowserWorkspaceWindowManager.shared.close()
        MiniChatPanelManager.shared.destroyAll()

        for window in NSApp.windows where window.isVisible && !Self.isSystemChromeWindow(window) {
            if window is NSPanel || window.isReleasedWhenClosed {
                window.orderOut(nil)
            } else {
                window.close()
            }
        }

        return count
    }

    fileprivate static func isSystemChromeWindow(_ window: NSWindow) -> Bool {
        let className = NSStringFromClass(type(of: window))
        return className.contains("StatusBar")
            || className.contains("MenuWindow")
            || className.contains("ToolTip")
    }

    private static func isSystemShutdownOrLogoutAppleEvent() -> Bool {
        // kAEQuitReason ('why?') attribute values sent by macOS on logout/restart/shutdown:
        // 'logo' (kAELogOut), 'rlgo' (kAEReallyLogOut), 'rrst' (kAEShowRestartDialog),
        // 'rsdn' (kAEShowShutdownDialog), 'rest' (kAERestart), 'shut' (kAEShutDown).
        let quitReasonKeyword: AEKeyword = 0x7768793F
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let descriptor = event.attributeDescriptor(forKeyword: quitReasonKeyword) else {
            return false
        }
        let reason = descriptor.enumCodeValue
        let systemQuitReasons: Set<OSType> = [
            0x6C6F676F, // 'logo'
            0x726C676F, // 'rlgo'
            0x72727374, // 'rrst'
            0x7273646E, // 'rsdn'
            0x72657374, // 'rest'
            0x73687574  // 'shut'
        ]
        return systemQuitReasons.contains(reason)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach { companionManager.handleApplicationOpenURL($0) }
    }

    func showSettingsWindowFromApplicationMenu() {
        companionManager.showSettingsWindow()
    }

    func showBrowserWorkspaceFromApplicationMenu() {
        OpenClickyBrowserWorkspaceWindowManager.shared.show(delegate: companionManager)
    }

    func showVisualIntelligenceWorkspaceFromApplicationMenu() {
        companionManager.showVisualIntelligenceWorkspace()
    }

    func showMemoryWindowFromApplicationMenu() {
        companionManager.showMemoryWindow()
    }

    func openMemoryFileFromApplicationMenu() {
        companionManager.openOpenClickyDocument(companionManager.codexHomeManager.persistentMemoryFile)
    }

    func openSkillsFolderFromApplicationMenu() {
        NSWorkspace.shared.open(companionManager.codexHomeManager.learnedSkillsDirectory)
    }

    func showLogViewerFromApplicationMenu() {
        companionManager.showLogViewerWindow()
    }

    /// Registers the app as a login item so it launches automatically on
    /// startup. Uses SMAppService which shows the app in System Settings >
    /// General > Login Items, letting the user toggle it off if they want.
    private func registerAsLoginItemIfNeeded() {
        let loginItemService = SMAppService.mainApp
        if loginItemService.status != .enabled {
            do {
                try loginItemService.register()
                print("OpenClicky: Registered as login item")
            } catch {
                print("OpenClicky: Failed to register as login item: \(error)")
            }
        }
    }

    private func startSparkleUpdater() {
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        self.sparkleUpdaterController = updaterController

        if Self.sparkleFeedOverrideURLString() != nil {
            DispatchQueue.main.async {
                updaterController.updater.checkForUpdatesInBackground()
            }
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        guard let override = Self.sparkleFeedOverrideURLString() else { return nil }
        print("OpenClicky: Using Sparkle feed override: \(override)")
        return override
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        allowRealTermination = true
        realQuitReason = "sparkle_update_relaunch"
        print("[OpenClicky][Quit] Allowing real quit for Sparkle update relaunch.")
    }

    var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        true
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard handleShowingUpdate, !state.userInitiated else { return }
        NSApp.activate(ignoringOtherApps: true)
        menuBarPanelManager?.showPanelOnLaunch()
    }

    private static func sparkleFeedOverrideURLString() -> String? {
        let override = UserDefaults.standard.string(forKey: sparkleFeedOverrideDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let override, !override.isEmpty else { return nil }
        guard let url = URL(string: override),
              ["https", "http", "file"].contains(url.scheme?.lowercased() ?? "") else {
            print("OpenClicky: Ignoring invalid Sparkle feed override: \(override)")
            return nil
        }

        if url.scheme?.lowercased() == "http" {
            let host = url.host?.lowercased() ?? ""
            guard host == "localhost" || host == "127.0.0.1" || host == "::1" else {
                print("OpenClicky: Ignoring non-local HTTP Sparkle feed override: \(override)")
                return nil
            }
        }

        return override
    }
}

/// Switches the app's activation policy between `.accessory` (menu-bar only,
/// absent from Dock and ⌘-Tab) and `.regular` (Dock icon, ⌘-Tab entry, and app
/// menu bar) depending on whether any real titled app window is visible.
@MainActor
private final class AppActivationPolicyController: NSObject {
    private var isStarted = false
    private var isRecomputeScheduled = false
    private weak var pendingTriggerWindow: NSWindow?
    private var pendingReason: String?

    func start() {
        guard !isStarted else { return }
        isStarted = true

        if NSApp.activationPolicy() != .accessory,
           NSApp.setActivationPolicy(.accessory) {
            print("[OpenClicky][Activation] policy -> .accessory (launch)")
        }

        let center = NotificationCenter.default
        // AppKit does not provide `NSWindow.didBecomeVisibleNotification` (UIKit-only);
        // key/main and occlusion-state notifications cover showing and hiding windows
        // alongside close and miniaturize/deminiaturize lifecycle notifications.
        let windowNotifications: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ]
        for name in windowNotifications {
            center.addObserver(
                self,
                selector: #selector(handleWindowLifecycleNotification(_:)),
                name: name,
                object: nil
            )
        }

        center.addObserver(
            self,
            selector: #selector(handleApplicationVisibilityNotification(_:)),
            name: NSApplication.didHideNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleApplicationVisibilityNotification(_:)),
            name: NSApplication.didUnhideNotification,
            object: nil
        )
    }

    func scheduleRecompute(triggerWindow: NSWindow? = nil, reason: String? = nil) {
        if let reason {
            pendingReason = reason
            pendingTriggerWindow = triggerWindow
        } else if pendingReason == nil, let triggerWindow {
            pendingTriggerWindow = triggerWindow
        }

        guard !isRecomputeScheduled else { return }
        isRecomputeScheduled = true

        DispatchQueue.main.async { [weak self] in
            self?.performRecompute()
        }
    }

    @objc private func handleWindowLifecycleNotification(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              Self.isManagedAppWindow(window) else {
            return
        }
        scheduleRecompute(triggerWindow: window)
    }

    @objc private func handleApplicationVisibilityNotification(_ notification: Notification) {
        scheduleRecompute()
    }

    private func performRecompute() {
        isRecomputeScheduled = false
        let triggerWindow = pendingTriggerWindow
        let reason = pendingReason
        pendingTriggerWindow = nil
        pendingReason = nil

        let visibleWindows = NSApp.windows.filter(Self.isVisibleManagedAppWindow)
        let targetPolicy: NSApplication.ActivationPolicy = visibleWindows.isEmpty ? .accessory : .regular
        guard NSApp.activationPolicy() != targetPolicy else { return }
        guard NSApp.setActivationPolicy(targetPolicy) else { return }

        switch targetPolicy {
        case .regular:
            let causeWindow = triggerWindow.flatMap { Self.isVisibleManagedAppWindow($0) ? $0 : nil }
                ?? visibleWindows.first
            print("[OpenClicky][Activation] policy -> .regular (window: \(Self.windowDescription(causeWindow)))")
            NSApp.activate(ignoringOtherApps: true)
        case .accessory:
            if let reason {
                print("[OpenClicky][Activation] policy -> .accessory (\(reason))")
            } else if let triggerWindow {
                print("[OpenClicky][Activation] policy -> .accessory (window: \(Self.windowDescription(triggerWindow)))")
            } else {
                print("[OpenClicky][Activation] policy -> .accessory (no window left)")
            }
        case .prohibited:
            print("[OpenClicky][Activation] policy -> .prohibited")
        @unknown default:
            print("[OpenClicky][Activation] policy -> unknown (\(targetPolicy.rawValue))")
        }
    }

    private static func isManagedAppWindow(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled)
            && !window.styleMask.contains(.nonactivatingPanel)
            && !window.styleMask.contains(.utilityWindow)
            && !CompanionAppDelegate.isSystemChromeWindow(window)
    }

    private static func isVisibleManagedAppWindow(_ window: NSWindow) -> Bool {
        // A minimized window counts as present: without .regular the Dock icon
        // disappears and a minimized window could never be restored.
        (window.isVisible || window.isMiniaturized) && isManagedAppWindow(window)
    }

    private static func windowDescription(_ window: NSWindow?) -> String {
        guard let window else { return "none" }
        let trimmedTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            return trimmedTitle
        }
        if let identifier = window.identifier?.rawValue, !identifier.isEmpty {
            return identifier
        }
        return NSStringFromClass(type(of: window))
    }
}
