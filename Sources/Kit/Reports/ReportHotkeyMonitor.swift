import AppKit
import Foundation

/// Чистый автомат локальных сочетаний `⌃↩` и `⌘↩` (по контракту HUB_INTEGRATION.md).
/// Отделён от NSEvent для точной модульной проверки удержания, автоповтора, отпускания и модальных диалогов.
struct ReportShortcutGate {
    enum Decision: Equatable {
        case passThrough
        case consumeIgnore
        case openEditor
        case submitReport
    }

    /// Return (36) и Enter цифрового блока (76).
    static let enterKeyCodes: Set<UInt16> = [36, 76]

    static func openingChord(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags? {
        guard enterKeyCodes.contains(keyCode) else { return nil }
        let chord = modifiers.intersection([.command, .control, .option, .shift])
        return chord == .command || chord == .control ? chord : nil
    }

    func handleKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isRepeat: Bool,
        editorOpen: Bool,
        isSubmitting: Bool,
        systemDialogActive: Bool
    ) -> Decision {
        guard !systemDialogActive else { return .passThrough }
        guard let chord = Self.openingChord(keyCode: keyCode, modifiers: modifiers) else { return .passThrough }

        // AppKit помечает удержание isARepeat даже после смены окна или модификаторов.
        // Новое физическое нажатие имеет isARepeat == false и не зависит от доставки keyUp.
        guard !isRepeat, !isSubmitting else { return .consumeIgnore }
        if !editorOpen { return .openEditor }
        return chord == .command ? .submitReport : .consumeIgnore
    }
}

/// Локальный монитор `NSEvent` (действует только внутри окон этого процесса, чужие приложения не затрагивает).
@MainActor
final class ReportHotkeyMonitor {
    private var keyDownMonitor: Any?
    private let gate = ReportShortcutGate()

    private let acceptsWindow: (NSWindow?) -> Bool
    private let isEditorOpen: () -> Bool
    private let isSubmitting: () -> Bool
    private let onOpenEditor: () -> Void
    private let onSubmitReport: () -> Void

    init(
        isEditorOpen: @escaping () -> Bool,
        isSubmitting: @escaping () -> Bool,
        acceptsWindow: @escaping (NSWindow?) -> Bool = { $0 != nil },
        onOpenEditor: @escaping () -> Void,
        onSubmitReport: @escaping () -> Void
    ) {
        self.acceptsWindow = acceptsWindow
        self.isEditorOpen = isEditorOpen
        self.isSubmitting = isSubmitting
        self.onOpenEditor = onOpenEditor
        self.onSubmitReport = onSubmitReport
    }

    func start() {
        guard keyDownMonitor == nil else { return }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
    }

    func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard ReportShortcutGate.openingChord(keyCode: event.keyCode, modifiers: event.modifierFlags) != nil,
              acceptsWindow(event.window ?? NSApp.keyWindow) else { return event }
        let decision = gate.handleKeyDown(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            isRepeat: event.isARepeat,
            editorOpen: isEditorOpen(),
            isSubmitting: isSubmitting(),
            systemDialogActive: Self.isSystemDialogActive()
        )
        switch decision {
        case .passThrough: return event
        case .consumeIgnore: return nil
        case .openEditor: onOpenEditor(); return nil
        case .submitReport: onSubmitReport(); return nil
        }
    }

    func stop() {
        if let monitor = keyDownMonitor { NSEvent.removeMonitor(monitor) }
        keyDownMonitor = nil
    }

    /// Проверяет, активен ли системный диалог (NSAlert / NSOpenPanel / NSSavePanel).
    private static func isSystemDialogActive() -> Bool {
        if NSApp.modalWindow != nil { return true }
        if let key = NSApp.keyWindow {
            if key is NSOpenPanel || key is NSSavePanel { return true }
            let name = NSStringFromClass(type(of: key))
            if name.contains("NSAlert") || name.contains("OpenPanel") || name.contains("SavePanel") {
                return true
            }
        }
        return false
    }

    deinit {
        if let m = keyDownMonitor { NSEvent.removeMonitor(m) }
    }
}
