import SwiftUI
import UserNotifications

@main
struct ClutchApp: App {
    /// Light is the first-run default; System and Dark are available in Settings.
    @AppStorage("clutch_theme_preference") private var themePreference: String = "light"
    #if os(macOS)
    /// The commands the menu bar offers, shared with the window in front.
    ///
    /// The menu bar reaches the window through this, so a command works
    /// whether the thread rail is showing or hidden.
    @State private var commands = MacWorkspaceCommands()
    #endif

    #if os(macOS)
    /// Brings the app forward for a UI test run, and does nothing otherwise.
    @NSApplicationDelegateAdaptor(ClutchTestActivationDelegate.self) private var testActivation
    #endif

    init() {
        // Sentry links both native targets; without a DSN the start below
        // is a no-op, so local and CI builds without one behave as before.
        SentryTelemetry.start()
        #if os(iOS)
        MetricKitForwarder.shared.start()
        // A preview the app was killed with leaves its file behind, so the
        // next run clears the phone's own preview directory of what it
        // owns.  Files outside that directory are never touched.
        AttachmentPreview.sweepOpenedFiles()
        #endif
        // The delegate is what lets an action on a notification answer the
        // request, and it has to be in place before a notification arrives:
        // a notification can be what launched the app.
        UNUserNotificationCenter.current().delegate = ClutchNotificationDelegate.shared
        #if os(iOS)
        // The Live Activity and the Lock Screen count start watching what
        // the engines are doing as soon as the app does:  a surface that
        // shows without being opened cannot start late.
        ClutchActivityController.shared.start()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(colorScheme)
                #if os(macOS)
                .clutchTestWindow()
                .environment(commands)
                #endif
        }
        #if os(macOS)
        // The window opens at the size the rail, the transcript and the
        // inspector fit into.  macOS puts back the frame of a window it has
        // seen before, so this is only the size of a first run.
        .defaultSize(width: MacWindowPreferences.defaultSize.width, height: MacWindowPreferences.defaultSize.height)
        #endif
        #if os(macOS)
        WindowGroup("Thread", for: MacThreadWindowRequest.self) { $request in
            MacThreadWindow(request: $request)
                .preferredColorScheme(colorScheme)
                .environment(commands)
        }
        .defaultSize(width: MacWindowPreferences.defaultSize.width, height: MacWindowPreferences.defaultSize.height)
        .commands { macCommands }
        Settings {
            MacSettingsView()
        }
        #endif
    }

    #if os(macOS)
    /// The Mac menu bar's commands.
    ///
    /// The thread commands are here and not only on the rail, because the
    /// rail can be closed and a command that only exists on a closed rail
    /// is a command that does not exist.
    @CommandsBuilder
    private var macCommands: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Thread") {
                commands.newThread?()
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("Open Thread In New Window") {
                commands.newWindow?()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandMenu("Thread") {
            Button("Refresh Thread") {
                commands.refresh?()
            }
            .keyboardShortcut("r", modifiers: .command)
        }
    }
    #endif

    private var colorScheme: ColorScheme? {
        switch themePreference {
        case "dark": return .dark
        case "system": return nil
        default: return .light
        }
    }
}
