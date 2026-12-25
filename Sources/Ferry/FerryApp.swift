import SwiftUI

@MainActor @Observable
final class AppModel {
    enum Section: Hashable { case usb, wifi }

    let transfers: TransferList
    let phone: PhoneModel
    let web: WebModel
    var section = Section.usb
    private(set) var saveFolder: URL

    init() {
        let transfers = TransferList()
        self.transfers = transfers
        phone = PhoneModel(transfers: transfers)
        web = WebModel(transfers: transfers)
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        saveFolder = UserDefaults.standard.string(forKey: "saveFolder").map { URL(fileURLWithPath: $0) } ?? downloads
    }

    func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = saveFolder
        panel.prompt = "Save Here"
        panel.message = "Choose where files from your phone are saved."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saveFolder = url
        UserDefaults.standard.set(url.path, forKey: "saveFolder")
        web.setSaveFolder(url)
    }

    static func chooseFiles(message: String) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = message
        return panel.runModal() == .OK ? panel.urls : []
    }
}

@main
struct FerryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Ferry", id: "main") {
            ContentView(model: delegate.model)
                .frame(minWidth: 760, minHeight: 480)
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .toolbar) {
                Button("Refresh") { delegate.model.phone.reload() }.keyboardShortcut("r")
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    #if DEBUG
    /// `--demo --demo-files <path>` copies the path to the simulated phone and offers it over Wi-Fi.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        guard arguments.contains("--demo"), let flag = arguments.firstIndex(of: "--demo-files"), flag + 1 < arguments.count else { return }
        let folder = URL(fileURLWithPath: arguments[flag + 1])
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        Task {
            while model.phone.status != .ready { try? await Task.sleep(for: .milliseconds(50)) }
            model.phone.copyToPhone(files)
            model.web.start(saveFolder: model.saveFolder)
            while model.web.status != .on { try? await Task.sleep(for: .milliseconds(50)) }
            model.web.share(files)
        }
    }
    #endif

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.transfers.hasActive {
            let alert = NSAlert()
            alert.messageText = "Files are still being copied"
            alert.informativeText = "If you quit now, unfinished files won’t be saved."
            alert.addButton(withTitle: "Keep Copying")
            alert.addButton(withTitle: "Quit Anyway")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        model.web.stop()
        Task {
            // Don't let a phone that stopped answering keep the app from quitting.
            let closing = Task { await model.phone.shutDown() }
            let limit = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                sender.reply(toApplicationShouldTerminate: true)
            }
            await closing.value
            limit.cancel()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
