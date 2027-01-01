import SwiftUI
import DiskLensCore

@main
struct DiskLensApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("DiskLens", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 1100, minHeight: 720)
                .task { model.onLaunch() }
        }
        .defaultSize(width: 1400, height: 900)
        .commands { AppCommands(model: model) }

        Settings {
            SettingsView().environment(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (swift run).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) { PhonePreviews.removeAll() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Check for Changes") { model.checkForChanges() }
                .keyboardShortcut("r")
            Button("Full Rescan") { model.startScan() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Scan Folder…") { model.chooseFolderAndScan() }
                .keyboardShortcut("o")
            Button("Scan Home Folder") { model.open(NSHomeDirectory()) }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Stop Scan") { model.cancelScan() }
                .keyboardShortcut(".")
                .disabled(!model.isScanning)
            Divider()
            Button("Export Current List as CSV…") { model.exportCurrentList() }
                .keyboardShortcut("e")
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button(model.isPhone ? "Delete Selection from Phone…" : "Move Selection to Trash…") { model.requestTrash(model.currentSelection) }
                .keyboardShortcut(.delete, modifiers: .command)
            if model.isPhone {
                Button("Copy Selection to Mac…") { model.copyFromPhone(model.currentSelection) }
                if !model.isIPhone { Button("Rename Selection…") { if let n = model.currentSelection.first { model.askForName(.rename, at: n) } } }
            }
            Button("Undo Last Move to Trash") { model.undoTrash() }
                .keyboardShortcut("z", modifiers: [.command, .option])
            Button("Quick Look Selection") { model.quickLook(model.currentSelection.first) }
                .keyboardShortcut("y")
        }
        CommandMenu("Go") {
            Button("Back") { model.goBack() }.keyboardShortcut("[")
            Button("Forward") { model.goForward() }.keyboardShortcut("]")
            Button("Enclosing Folder") { model.goUp() }.keyboardShortcut(.upArrow)
            Divider()
            Button("Overview") { model.sidebar = .overview }.keyboardShortcut("1")
            Button("Explore") { model.sidebar = .explore }.keyboardShortcut("2")
            Button("Largest Files") { model.sidebar = .largestFiles }.keyboardShortcut("3")
            Button("Cleanup Suggestions") { model.sidebar = .cleanup }.keyboardShortcut("4")
            Button("Duplicates") { model.sidebar = .duplicates }.keyboardShortcut("5").disabled(model.isIPhone)
            Divider()
            Picker("Explore As", selection: Binding(get: { model.exploreMode }, set: { model.exploreMode = $0 })) {
                ForEach(ExploreMode.allCases) { Text($0.rawValue).tag($0) }
            }
        }
    }
}
