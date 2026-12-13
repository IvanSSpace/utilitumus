import AppKit

/// «Utilitumus Links» — браузер по умолчанию для macOS: принимает ссылки и показывает панель выбора.
/// Без окна и значка в Dock (LSUIElement), поэтому, когда macOS активирует его ради ссылки,
/// на экране появляется только панель. Настройки — общие с Utilitumus (`BrowserHelper.defaults`).
final class LinksDelegate: NSObject, NSApplicationDelegate {
    private var reportHotkeys: ReportHotkeyMonitor?
    /// «will»: ссылка, которой помощник запустили с нуля, приходит сразу после запуска.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        MainActor.assumeIsolated {
            // Отмена и выбор — прячемся: фокус возвращается туда, где кликнули по ссылке.
            BrowserPicker.shared.onDismiss = { NSApp.hide(nil) }
            let monitor = ReportHotkeyMonitor(
                isEditorOpen: { false }, isSubmitting: { false },
                acceptsWindow: { $0 != nil && BrowserPicker.shared.isShown },
                onOpenEditor: { [weak self] in self?.handOffReport() }, onSubmitReport: {}
            )
            monitor.start()
            reportHotkeys = monitor
        }
    }

    @MainActor
    private func handOffReport() {
        let capture = ReportCapture.captureWindow(NSApp.keyWindow)
        let workspace = NSWorkspace.shared
        let bundledCenter = Bundle.main.bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        guard let center = Bundle(url: bundledCenter)?.bundleIdentifier == "local.utilitumus"
            ? bundledCenter : workspace.urlForApplication(withBundleIdentifier: "local.utilitumus") else { return }
        do {
            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
                .appendingPathComponent("Utilitumus/Reports", isDirectory: true)
            try ReportHandoffPayload.publish(capture: capture, base: base)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Не удалось сохранить снимок для репорта"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        BrowserPicker.shared.close()
        workspace.openApplication(at: center, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            DistributedNotificationCenter.default().postNotificationName(.reportHandoffReady, object: nil, deliverImmediately: true)
        }
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        MainActor.assumeIsolated {
            guard let link = BrowserLinkEvent.parse(event) else { return }
            let router = BrowserRouter.shared
            router.handle(link.url, from: router.sourceApplication(pid: link.senderPID))
        }
    }

    /// Файлы .html из Finder.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls where BrowserRouter.isAllowed(url) {
                BrowserRouter.shared.handle(url, from: nil)
            }
        }
    }
}

let app = NSApplication.shared
let delegate = LinksDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
