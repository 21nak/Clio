import AppKit
import ClipCapture
import ClipCore
import ClipUI
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var container: DependencyContainer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure accessory (menu bar) mode even when launched outside .app bundle
        NSApplication.shared.setActivationPolicy(.accessory)
        installStandardEditMenu()

        do {
            let container = try DependencyContainer()
            self.container = container
            container.startServices()
        } catch {
            if CommandLine.arguments.contains(AutomaticUpdater.updateLaunch) {
                NSApp.terminate(nil)
                return
            }
            let alert = NSAlert()
            alert.messageText = "Clio 启动失败"
            alert.informativeText = "初始化本地存储引擎时出错：\(error.localizedDescription)"
            alert.alertStyle = .critical
            alert.runModal()
            NSApplication.shared.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        container?.restarting == true ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        container?.stopServices()
    }

    /// Install a standard Edit menu so Cmd+A / Cmd+C / Cmd+V / Cmd+X / Cmd+Z work natively
    /// in NSSearchField and all Settings text inputs even in LSUIElement accessory mode.
    private func installStandardEditMenu() {
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)

        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApplication.shared.mainMenu = mainMenu
    }
}
