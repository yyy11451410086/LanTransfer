import SwiftUI
import AppKit
import Foundation

// MARK: - 入口

@main
struct LANTransferApp {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--selftest") {
            CLI.runSelfTest(args)
            return
        }
        if args.contains("--resume-test") {
            CLI.runResumeTest()
            return
        }
        if args.contains("--receive") || args.contains("--send") {
            CLI.run(args)
            return
        }
        LANTransferAppReal.main()
    }
}

/// SwiftUI 应用本体。用 NSApplicationDelegateAdaptor 保证激活为前台 App。
struct LANTransferAppReal: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup("局域网互传") {
            RootView()
                .onAppear { NSApp.activate(ignoringOtherApps: true) }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
