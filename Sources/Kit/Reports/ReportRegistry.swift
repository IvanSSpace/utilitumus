import Foundation

/// Запись стабильного реестра направлений Utilitumus (HUB_INTEGRATION.md).
struct ReportTarget: Equatable, Hashable, Identifiable {
    /// Неизменяемый ключ (`app.store`, `utility.mixer`, ...).
    let targetId: String
    /// Отображаемое имя в редакторе и истории.
    let title: String
    /// Идентификатор утилиты (`mixer`, ...) или `nil` для встроенных направлений.
    let utilityId: String?
    /// Соответствующий bundle ID.
    let bundleID: String?
    /// Обычный пакет сборки (`hub`, `mixer`, ...).
    let defaultPackageId: String
    /// Прежние ключи для обратной совместимости (ключи не переиспользуются).
    let legacyKeys: [String]
    /// Признак снятия с поддержки.
    let deprecated: Bool
    /// Системный значок для списка выбора.
    let icon: String

    var id: String { targetId }
    var isUtility: Bool { utilityId != nil }
}

/// Контекст экрана, зафиксированный до открытия редактора.
struct ReportRouteContext: Equatable, Hashable {
    var targetId: String
    var route: String
    var surface: ReportSurface
    var launcherVersion: String?
    var utilityVersion: String?
}

/// Единый реестр направлений. Встроенные направления и утилиты `Module.allCases`.
enum ReportRegistry {
    static let builtInTargets: [ReportTarget] = [
        ReportTarget(targetId: "app.home", title: "Главная", utilityId: nil, bundleID: Kit.hubBundleID,
                     defaultPackageId: "hub", legacyKeys: ["dashboard"], deprecated: false, icon: "square.grid.2x2"),
        ReportTarget(targetId: "app.store", title: "Магазин", utilityId: nil, bundleID: Kit.hubBundleID,
                     defaultPackageId: "hub", legacyKeys: ["store"], deprecated: false, icon: "bag"),
        ReportTarget(targetId: "app.launcher", title: "Оболочка", utilityId: nil, bundleID: Kit.hubBundleID,
                     defaultPackageId: "hub", legacyKeys: ["shell", "navigation"], deprecated: false, icon: "sidebar.left"),
        ReportTarget(targetId: "app.about", title: "О проекте", utilityId: nil, bundleID: Kit.hubBundleID,
                     defaultPackageId: "hub", legacyKeys: ["about"], deprecated: false, icon: "info.circle"),
        ReportTarget(targetId: "app.settings", title: "Настройки", utilityId: nil, bundleID: Kit.hubBundleID,
                     defaultPackageId: "hub", legacyKeys: ["settings"], deprecated: false, icon: "gearshape"),
        ReportTarget(targetId: "app.updates", title: "Обновления", utilityId: nil, bundleID: Kit.hubBundleID,
                     defaultPackageId: "hub", legacyKeys: ["updates"], deprecated: false, icon: "arrow.down.circle"),
        ReportTarget(targetId: "app.ui", title: "Общие элементы", utilityId: nil, bundleID: Kit.hubBundleID,
                     defaultPackageId: "hub", legacyKeys: ["ui", "kit"], deprecated: false, icon: "paintpalette"),
        ReportTarget(targetId: "app.reports", title: "Репорты", utilityId: nil, bundleID: Kit.hubBundleID,
                     defaultPackageId: "hub", legacyKeys: ["feedback", "report-editor"], deprecated: false, icon: "exclamationmark.bubble")
    ]

    static let utilityTargets: [ReportTarget] = Module.allCases.map { module in
        ReportTarget(
            targetId: "utility.\(module.rawValue)",
            title: module.title,
            utilityId: module.rawValue,
            bundleID: KitLink.bundleID(module.rawValue),
            defaultPackageId: module.rawValue,
            legacyKeys: [],
            deprecated: false,
            icon: module.icon
        )
    }

    static let allTargets: [ReportTarget] = utilityTargets + builtInTargets

    static func target(id: String) -> ReportTarget? {
        if let direct = allTargets.first(where: { $0.targetId == id }) { return direct }
        return allTargets.first(where: { $0.legacyKeys.contains(id) })
    }

    static func target(module: Module) -> ReportTarget {
        target(id: "utility.\(module.rawValue)")!
    }

    static func target(utilityId: String) -> ReportTarget? {
        allTargets.first(where: { $0.utilityId == utilityId })
    }

    static func target(bundleID: String) -> ReportTarget? {
        if let utility = utilityTargets.first(where: { $0.bundleID == bundleID }) { return utility }
        if bundleID == Kit.hubBundleID { return target(id: "app.launcher") }
        return nil
    }

    static func search(_ query: String) -> [ReportTarget] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return allTargets }
        return allTargets.filter { item in
            item.title.lowercased().contains(q)
                || item.targetId.lowercased().contains(q)
                || (item.utilityId?.lowercased().contains(q) ?? false)
                || item.legacyKeys.contains(where: { $0.lowercased().contains(q) })
        }
    }

    /// Приоритет определения: активный модальный экран -> текущая страница -> оболочка.
    enum ModalScreen: Equatable {
        case settings
        case updates
        case whatsNew
        case moduleInfo(Module)
        case reportsHistory
    }

    enum PageScreen: Equatable {
        case home
        case store
        case settings
        case about
        case reports
        case module(Module)
        case empty
    }

    static func resolveLauncherContext(
        modal: ModalScreen?,
        page: PageScreen,
        launcherVersion: String?,
        installedUtilityVersion: (Module) -> String?
    ) -> ReportRouteContext {
        if let modal {
            switch modal {
            case .settings:
                return ReportRouteContext(targetId: "app.settings", route: "settings", surface: .launcher,
                                          launcherVersion: launcherVersion, utilityVersion: nil)
            case .updates:
                return ReportRouteContext(targetId: "app.updates", route: "updates", surface: .launcher,
                                          launcherVersion: launcherVersion, utilityVersion: nil)
            case .whatsNew:
                return ReportRouteContext(targetId: "app.updates", route: "updates/whats-new", surface: .launcher,
                                          launcherVersion: launcherVersion, utilityVersion: nil)
            case .moduleInfo(let module):
                return ReportRouteContext(targetId: "utility.\(module.rawValue)", route: "\(module.rawValue)/info",
                                          surface: .launcher, launcherVersion: launcherVersion,
                                          utilityVersion: installedUtilityVersion(module))
            case .reportsHistory:
                return ReportRouteContext(targetId: "app.reports", route: "reports", surface: .launcher,
                                          launcherVersion: launcherVersion, utilityVersion: nil)
            }
        }
        switch page {
        case .home:
            return ReportRouteContext(targetId: "app.home", route: "home", surface: .launcher,
                                      launcherVersion: launcherVersion, utilityVersion: nil)
        case .store:
            return ReportRouteContext(targetId: "app.store", route: "store", surface: .launcher,
                                      launcherVersion: launcherVersion, utilityVersion: nil)
        case .settings:
            return ReportRouteContext(targetId: "app.settings", route: "settings", surface: .launcher,
                                      launcherVersion: launcherVersion, utilityVersion: nil)
        case .about:
            return ReportRouteContext(targetId: "app.about", route: "about", surface: .launcher,
                                      launcherVersion: launcherVersion, utilityVersion: nil)
        case .reports:
            return ReportRouteContext(targetId: "app.reports", route: "reports", surface: .launcher,
                                      launcherVersion: launcherVersion, utilityVersion: nil)
        case .module(let module):
            return ReportRouteContext(targetId: "utility.\(module.rawValue)", route: module.rawValue,
                                      surface: .launcher, launcherVersion: launcherVersion,
                                      utilityVersion: installedUtilityVersion(module))
        case .empty:
            return ReportRouteContext(targetId: "app.launcher", route: "launcher", surface: .launcher,
                                      launcherVersion: launcherVersion, utilityVersion: nil)
        }
    }

    static func resolveStandaloneContext(
        module: Module,
        utilityVersion: String?,
        installedLauncherVersion: String?
    ) -> ReportRouteContext {
        ReportRouteContext(
            targetId: "utility.\(module.rawValue)",
            route: "\(module.rawValue)/standalone",
            surface: .standalone,
            launcherVersion: installedLauncherVersion,
            utilityVersion: utilityVersion
        )
    }

    /// Читает версию установленного центра с диска (для отдельного окна утилиты).
    static func installedLauncherVersionOnDisk() -> String? {
        SatelliteHub.version
    }
}
