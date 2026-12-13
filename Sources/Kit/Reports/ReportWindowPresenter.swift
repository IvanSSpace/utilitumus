import AppKit
import Combine
import SwiftUI

/// Отдельные окна AppKit для редактора репортов и истории.
/// Решает конфликты с открытыми SwiftUI-листами (Настройки, Обновления, Инфо) и позволяет
/// открывать редактор из вспомогательных панелей утилит (Буфер, окно выбора браузера),
/// даже когда главное окно утилиты закрыто.
@MainActor
final class ReportWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = ReportWindowPresenter()

    private var editorWindow: NSWindow?
    private var historyWindow: NSWindow?
    private weak var lastSourceWindow: NSWindow?
    private var onNewReportFromHistory: (() -> Void)?
    private var cancellables: Set<AnyCancellable> = []
    private weak var service: ReportService?

    /// Привязывается к `ReportService.shared`, чтобы любые изменения флагов показа
    /// открывали/закрывали окна синхронно.
    func bind(service: ReportService, onNewReport: @escaping () -> Void) {
        self.onNewReportFromHistory = onNewReport
        guard self.service !== service else { return }
        self.service = service
        cancellables.removeAll()

        service.$isEditorPresented
            .removeDuplicates()
            .sink { [weak self, weak service] presented in
                guard let service else { return }
                if presented {
                    self?.showEditor(service: service)
                } else {
                    self?.closeEditorWindow()
                }
            }
            .store(in: &cancellables)

        service.$isHistoryPresented
            .removeDuplicates()
            .sink { [weak self, weak service] presented in
                guard let service else { return }
                if presented {
                    self?.showHistory(service: service)
                } else {
                    self?.closeHistoryWindow()
                }
            }
            .store(in: &cancellables)
    }

    /// Запоминает окно-источник до открытия редактора (для кнопки «Повторить снимок»).
    func noteSourceWindow(_ window: NSWindow?) {
        guard let window, window !== editorWindow, window !== historyWindow else { return }
        lastSourceWindow = window
    }

    /// Возвращает активное окно приложения, исключая окна самого редактора/истории.
    func activeCapturableWindow(fallback: NSWindow? = nil) -> NSWindow? {
        [NSApp.keyWindow, NSApp.mainWindow, fallback, lastSourceWindow].compactMap { $0 }
            .first { $0 !== editorWindow && $0.isVisible }
    }

    func acceptsShortcut(in window: NSWindow?, editorOpen: Bool) -> Bool {
        guard let window else { return false }
        return editorOpen ? window === editorWindow : window !== editorWindow
    }

    private func showEditor(service: ReportService) {
        guard let draft = service.activeDraft else { return }
        let root = ReportEditorView(
            service: service,
            draft: draft,
            onRecapture: { [weak self] in
                guard let self else { return nil }
                return ReportCapture.captureWindow(self.lastSourceWindow ?? self.activeCapturableWindow())
            },
            onClose: {
                service.isEditorPresented = false
            }
        )
        .dsThemed()

        let window: NSWindow
        if let existing = editorWindow {
            existing.contentView = NSHostingView(rootView: root)
            window = existing
        } else {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1080, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.title = "Репорт"
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.isReleasedWhenClosed = false
            win.minSize = NSSize(width: 940, height: 620)
            win.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.06, blue: 0.08, alpha: 1)
            win.appearance = NSAppearance(named: .darkAqua)
            win.delegate = self
            win.contentView = NSHostingView(rootView: root)
            win.center()
            editorWindow = win
            window = win
        }

        #if KIT_TEST_DEFAULTS
        if Kit.standWindowHidden {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.setFrameOrigin(NSPoint(x: -10000, y: 0))
            window.orderBack(nil)
            return
        }
        #endif
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func showHistory(service: ReportService) {
        let root = ReportsHistoryView(
            service: service,
            onNewReport: { [weak self] in
                service.isHistoryPresented = false
                DispatchQueue.main.async { self?.onNewReportFromHistory?() }
            },
            onClose: {
                service.isHistoryPresented = false
            }
        )
        .dsThemed()

        let window: NSWindow
        if let existing = historyWindow {
            existing.contentView = NSHostingView(rootView: root)
            window = existing
        } else {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.title = "Репорты"
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.isReleasedWhenClosed = false
            win.minSize = NSSize(width: 680, height: 460)
            win.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.11, alpha: 1)
            win.appearance = NSAppearance(named: .darkAqua)
            win.delegate = self
            win.contentView = NSHostingView(rootView: root)
            win.center()
            historyWindow = win
            window = win
        }

        #if KIT_TEST_DEFAULTS
        if Kit.standWindowHidden {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.setFrameOrigin(NSPoint(x: -10000, y: 0))
            window.orderBack(nil)
            return
        }
        #endif
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func closeEditorWindow() {
        guard let editorWindow, editorWindow.isVisible else { return }
        editorWindow.orderOut(nil)
        editorWindow.contentView = nil
    }

    private func closeHistoryWindow() {
        guard let historyWindow, historyWindow.isVisible else { return }
        historyWindow.orderOut(nil)
        historyWindow.contentView = nil
    }

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated {
            sender !== editorWindow || service?.flushPendingDraft() != false
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard let win = notification.object as? NSWindow else { return }
            if win === editorWindow {
                service?.isEditorPresented = false
            } else if win === historyWindow {
                service?.isHistoryPresented = false
            }
        }
    }
}
