import Cocoa

// Process entry always runs on the main thread; assumeIsolated makes that
// visible to the compiler so the @MainActor app delegates can be created here.
MainActor.assumeIsolated {
    let mode = AppLaunchMode(environment: ProcessInfo.processInfo.environment, arguments: CommandLine.arguments)
    #if DEBUG
    if mode == .xctest { UnitTestApplication.start() }
    #endif
    let app = NSApplication.shared
    let delegate: any NSApplicationDelegate
    switch mode {
    case .production: delegate = AppDelegate()
    case .xctest: delegate = PassiveAppDelegate()
    case .settingsPreview: delegate = SettingsPreviewAppDelegate()
    #if DEBUG
    case .xcodePreview: delegate = PassiveAppDelegate()
    #endif
    }
    app.delegate = delegate
    // NSApplication holds its delegate weakly; without this, Swift can release it before run() returns.
    withExtendedLifetime(delegate) { app.run() }
}
