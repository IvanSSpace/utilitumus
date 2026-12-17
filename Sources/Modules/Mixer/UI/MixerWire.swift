import AppKit

/// Строка списка на экране. Иконка по связи не ходит: экран находит её по `id`.
struct MixerAppState: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var volume: Double
    var muted: Bool
    /// Нет поля — на той стороне старый Микшер без эквалайзера: экран прячет кнопку.
    /// Старый лаунчер новое поле просто не читает: синтезированный разбор чужих ключей не видит.
    var eq: MixerEqSetting? = nil
}

/// То, что экран показывает.
struct MixerState: Codable, Equatable, Sendable {
    var apps: [MixerAppState]
    var idleApps: [MixerAppState]
    var presetApps: [MixerAppState]
    var otherApps: [MixerAppState]
    var permissionProblem: Bool
    var lastError: String?
}

/// Что экран может попросить. Больше модуль ничего не примет. Открыт ли экран, связь знает сама (аренда экрана).
enum MixerAction: Codable, Equatable, Sendable {
    case setVolume(id: String, value: Double)
    case setMuted(id: String, muted: Bool)
    case reset(id: String)
    case commitVolumes
    case setEqualizer(id: String, enabled: Bool, preset: String, bands: [Double])
    case setEffects(id: String, limiterEnabled: Bool, limiterThreshold: Double, limiterRelease: Double, pitch: Double, reverbMix: Double, reverbRoom: Double)
    case savePreset(id: String)
    case applySavedPreset(id: String)
    case resetEffects(id: String)

    init(from decoder: Decoder) throws {
        let wire = try LinkActionFields(from: decoder)
        switch wire.name {
        case "setVolume":
            try wire.fields("id", "value")
            self = .setVolume(id: try wire.field("id"), value: try wire.field("value"))
        case "setMuted":
            try wire.fields("id", "muted")
            self = .setMuted(id: try wire.field("id"), muted: try wire.field("muted"))
        case "reset":
            try wire.fields("id")
            self = .reset(id: try wire.field("id"))
        case "commitVolumes":
            try wire.none()
            self = .commitVolumes
        case "setEqualizer":
            try wire.fields("id", "enabled", "preset", "bands")
            self = .setEqualizer(id: try wire.field("id"), enabled: try wire.field("enabled"), preset: try wire.field("preset"), bands: try wire.field("bands"))
        case "setEffects":
            try wire.fields("id", "limiterEnabled", "limiterThreshold", "limiterRelease", "pitch", "reverbMix", "reverbRoom")
            self = .setEffects(id: try wire.field("id"), limiterEnabled: try wire.field("limiterEnabled"),
                               limiterThreshold: try wire.field("limiterThreshold"), limiterRelease: try wire.field("limiterRelease"),
                               pitch: try wire.field("pitch"), reverbMix: try wire.field("reverbMix"), reverbRoom: try wire.field("reverbRoom"))
        case "savePreset":
            try wire.fields("id")
            self = .savePreset(id: try wire.field("id"))
        case "applySavedPreset":
            try wire.fields("id")
            self = .applySavedPreset(id: try wire.field("id"))
        case "resetEffects":
            try wire.fields("id")
            self = .resetEffects(id: try wire.field("id"))
        default:
            throw wire.refuse()
        }
    }
}

/// Иконка приложения по `id` из состояния: у запущенного как в списках контроллера, у незапущенного
/// как в «Настроены заранее», у `exe:` и неизвестного общий значок.
@MainActor
enum MixerAppIcon {
    private static var found: [String: NSImage] = [:]

    static func icon(for id: String) -> NSImage {
        if let hit = found[id] { return hit }
        let generic = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil) ?? NSImage()
        guard !id.hasPrefix("exe:") else { return generic }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.icon
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
        guard let icon = running ?? installed else { return generic }
        found[id] = icon
        return icon
    }
}

/// Приложение в списке микшера.
struct MixerApp: Identifiable, Equatable {
    /// Bundle id приложения (или `exe:<имя>` у программ без бандла) — по нему
    /// запоминается громкость.
    let id: String
    let name: String
    let icon: NSImage
    var volume: Double
    var muted: Bool
    /// nil — эквалайзер недоступен, кнопки в строке нет.
    var eq: MixerEqSetting? = nil

    /// Иконка в сравнение не входит: она не меняется, а сравнивать картинки дорого.
    static func == (a: MixerApp, b: MixerApp) -> Bool {
        a.id == b.id && a.name == b.name && a.volume == b.volume && a.muted == b.muted && a.eq == b.eq
    }
}

extension MixerApp {
    /// Строка экрана из состояния, пришедшего по связи.
    @MainActor init(_ row: MixerAppState) {
        self.init(id: row.id, name: row.name, icon: MixerAppIcon.icon(for: row.id), volume: row.volume, muted: row.muted, eq: row.eq)
    }
}
