import CryptoKit
import SwiftUI
import AppKit
import Carbon.HIToolbox

/// «Буфер»: слежение за буфером обмена, пространства, горячая клавиша панели, вставка.
/// Пока модуль выключен, таймера и горячей клавиши нет, ничего не читается.
@MainActor
final class ClipboardController: ObservableObject {
    static let shared = ClipboardController()

    static let defaultKeyCode = ClipboardDefaults.keyCode
    static let defaultModifiers = ClipboardDefaults.modifiers

    private enum Key {
        static let keyCode = "Clipboard.HotKeyCode"
        static let modifiers = "Clipboard.HotKeyModifiers"
        static let excluded = "Clipboard.ExcludedApps"
        static let limit = "Clipboard.Limit"
    }
    /// «Спрашиваемые» папки, доступ к которым автор дал кнопкой «Показать превью»: имена `ClipAskFolder` одним набором.
    static let previewFoldersKey = "Clipboard.PreviewFolders"

    @Published private(set) var items: [ClipItem] = []
    @Published private(set) var spaces: [ClipSpace] = []
    @Published private(set) var keyCode: UInt32
    @Published private(set) var modifiers: UInt32
    @Published private(set) var excludedApps: [String]
    @Published private(set) var limit: Int
    @Published private(set) var hotKeyError: String?
    /// Не вышло получить ключ из Keychain: историю не ведём.
    @Published private(set) var storeError: String?
    /// История работает, но прежний индекс не открылся и отложен в файл.
    @Published private(set) var storeNotice: String?
    @Published private(set) var axTrusted = Kit.accessTrusted()

    /// Последовательная: снимки приходят в том порядке, в каком буфер менялся.
    private static let readQueue = DispatchQueue(label: "local.utilitumus.clipboard.read", qos: .userInitiated)
    /// Доделка миниатюр: по одной картинке, с низким приоритетом, открытию панели не мешает.
    private static let thumbnailQueue = DispatchQueue(label: "local.utilitumus.clipboard.thumbnails", qos: .utility)
    /// Чтение по кнопке «Показать превью»: своя очередь, не за доделкой. Окно macOS держит её поток, а не главный.
    private static let previewQueue = DispatchQueue(label: "local.utilitumus.clipboard.preview", qos: .userInitiated)
    /// Как читать файлы записей с данными флагами папок. Шов: проверка подставляет временный дом и счётчики.
    var fileAccess: (Set<ClipAskFolder>) -> ClipFileAccess = { .system(granted: $0) }

    private(set) var store: ClipboardStore?
    private(set) var isRunning = false
    /// Утилита открывает хранилище сама: ключ читается вне главного потока и по своему порядку.
    /// Встроенный модуль оставляет nil и берёт ключ из прежней записи.
    var storeOpener: (@MainActor () -> Void)?
    /// false — ни опроса буфера, ни горячей клавиши, ни доделки миниатюр в фоне: для стенда, которому чужой буфер
    /// и клавиши не нужны. Доделку стенд и проверка зовут сами (`fillThumbnails`).
    var observesSystem = true
    /// Идущая доделка миниатюр; nil — не идёт.
    private var thumbnails: ClipThumbnailBackfill?
    private var timer: Timer?
    private var lastChange = 0
    /// changeCount после нашей собственной записи (вставка из панели): такую запись не запоминаем.
    private var ownChange = -1
    private var frontHistory = ClipFrontHistory()
    private var activationObserver: NSObjectProtocol?

    private var handlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeySuspended = false
    nonisolated fileprivate static let signature: OSType = 0x434C4950  // 'CLIP'

    private init() {
        let d = Kit.defaults
        keyCode = d.object(forKey: Key.keyCode) as? UInt32 ?? Self.defaultKeyCode
        modifiers = d.object(forKey: Key.modifiers) as? UInt32 ?? Self.defaultModifiers
        excludedApps = d.stringArray(forKey: Key.excluded) ?? ClipboardPolicy.defaultExcludedApps
        let saved = d.integer(forKey: Key.limit)
        limit = saved > 0 ? saved : ClipboardPolicy.defaultLimit
    }

    var hotKeyLabel: String { VoiceHotKey.label(keyCode: keyCode, modifiers: modifiers) }

    // MARK: Запуск и остановка

    func start() {
        guard !isRunning else { return }
        isRunning = true
        openStore()
        guard observesSystem else { return }
        lastChange = Kit.pasteboard.changeCount  // что лежало до включения — не берём
        frontHistory = ClipFrontHistory(current: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let id = app?.bundleIdentifier
            MainActor.assumeIsolated { ClipboardController.shared.frontHistory.activated(id) }
        }
        // Опрос changeCount — одно целое число; чтение содержимого только когда оно поменялось.
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { ClipboardController.shared.poll() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        installHandler()
        registerHotKey()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        cancelThumbnails()
        timer?.invalidate()
        timer = nil
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        unregisterHotKey()
        if let handlerRef { RemoveEventHandler(handlerRef) }
        handlerRef = nil
        ClipboardPanelHost.shared.hide()
    }

    private func openStore() {
        guard store == nil else { return }
        if let storeOpener {
            storeOpener()
            return
        }
        let key: SymmetricKey
        do {
            key = try ClipboardKeychain.system(directory: ClipboardStore.defaultDirectory).key()
        } catch {
            storeError = (error as? ClipboardKeychainError)?.indexWithoutKey == true
                ? "История есть, а её ключ у утилиты «Буфер» — история не ведётся, файл не тронут. Установи утилиту снова"
                : "Не удалось получить ключ из Связки ключей — история не ведётся, старая не тронута"
            return
        }
        let opened = ClipboardStore(directory: ClipboardStore.defaultDirectory, key: key, limit: limit)
        guard opened.isAvailable else {
            storeError = "Не удалось открыть файл истории — история не ведётся, файл не тронут"
            return
        }
        storeError = nil
        storeNotice = opened.setAsideIndex.map { "Старая история не расшифровалась и отложена в файл \($0.lastPathComponent)" }
        attach(opened)
        if observesSystem {
            fillThumbnails()
            preparePanel()
        }
    }

    /// Открытое утилитой хранилище; уведомление об отложенном индексе — как у встроенного.
    func attachOpened(_ opened: ClipboardStore) {
        guard opened.isAvailable else {
            storeUnavailable("Не удалось открыть файл истории — история не ведётся, файл не тронут")
            return
        }
        storeError = nil
        storeNotice = opened.setAsideIndex.map { "Старая история не расшифровалась и отложена в файл \($0.lastPathComponent)" }
        attach(opened)
        if observesSystem {
            fillThumbnails()
            preparePanel()
        }
    }

    /// Пауза перед прогревом панели: запуск утилиты и связь с центром успевают закончиться.
    static let panelPrepareDelay = 1.0

    /// Прогреть панель один раз, когда хранилище открыто: первое открытие в процессе не платит за создание окна
    /// и первую раскладку. Один отложенный вызов, без повторов; к его сроку утилиту могли остановить, а панель — уже
    /// показать, тогда он ничего не делает. Утилита зовёт сама, стенд — явно.
    func preparePanel() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.panelPrepareDelay) {
            MainActor.assumeIsolated {
                let controller = ClipboardController.shared
                guard controller.isRunning, controller.store?.isAvailable == true else { return }
                ClipboardPanelHost.shared.prewarm(controller: controller)
            }
        }
    }

    /// Хранилища не будет: история не ведётся, причина видна на экране.
    func storeUnavailable(_ message: String) {
        cancelThumbnails()
        store = nil
        sync()
        storeError = message
        ClipboardPanelHost.shared.forgetItems()
    }

    /// Отпустить хранилище: остановленная или пассивная утилита не держит историю в памяти,
    /// иначе она перезаписала бы файл, которым за это время занялся другой владелец. Копию у панели тоже.
    func detachStore() {
        cancelThumbnails()
        store = nil
        storeError = nil
        storeNotice = nil
        sync()
        ClipboardPanelHost.shared.forgetItems()
    }

    /// Подключить хранилище. Отдельно от `openStore`, чтобы стенд мог подставить своё, не трогая Keychain и диск.
    func attach(_ store: ClipboardStore) {
        if store !== self.store { cancelThumbnails() }
        self.store = store
        sync()
    }

    // MARK: Миниатюры

    /// Доделать миниатюры картинкам, сохранённым до них. Утилита зовёт сама после открытия хранилища, проверка — явно.
    /// Картинки по одной на своей очереди; на главный поток приходит только результат, индекс пишется пачками.
    func fillThumbnails() {
        guard thumbnails == nil, let store, store.isAvailable else { return }
        // Файлы-картинки тоже, если читаются без нажатия: вне защищённых папок и в разрешённых кнопкой.
        let files = fileAccess(grantedFolders)
        let run = ClipThumbnailBackfill(store: store, files: files)
        thumbnails = run
        let pending = store.itemsWithoutThumbnail(files: files)
        Self.thumbnailQueue.async {
            run.run(pending) { id, outcome in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { ClipboardController.shared.applyThumbnail(outcome, to: id, from: run) }
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { ClipboardController.shared.finishThumbnails(run) }
            }
        }
    }

    /// Идёт ли доделка: для проверки.
    var isFillingThumbnails: Bool { thumbnails != nil }

    /// Результат остановленной доделки не применяется: хранилище могли отпустить. Файл миниатюры тогда остаётся
    /// без записи в индексе: картинка в очереди и при следующем запуске, а без картинки его убирает уборка сирот.
    private func applyThumbnail(_ outcome: ClipThumbnailOutcome, to id: UUID, from run: ClipThumbnailBackfill) {
        guard run === thumbnails else { return }
        if case .denied(let folder) = outcome { revokeFolder(folder) }
        store?.applyThumbnail(outcome, to: id)
    }

    private func finishThumbnails(_ run: ClipThumbnailBackfill) {
        guard run === thumbnails else { return }
        thumbnails = nil
        store?.saveThumbnails()
    }

    /// Остановить доделку между картинками и записать в индекс то, что уже доделано.
    private func cancelThumbnails() {
        thumbnails?.cancel()
        thumbnails = nil
        store?.saveThumbnails()
    }

    private func sync() {
        items = store?.items ?? []
        spaces = store?.spaces ?? []
    }

    // MARK: Превью файлов из «спрашиваемых» папок

    /// Папки, доступ к которым дан кнопкой. Нет значения или оно не читается — ни одной: без нажатия ничего не читаем.
    var grantedFolders: Set<ClipAskFolder> {
        Set((Kit.defaults.stringArray(forKey: Self.previewFoldersKey) ?? []).compactMap(ClipAskFolder.init(rawValue:)))
    }

    private func setGranted(_ folders: Set<ClipAskFolder>) {
        Kit.defaults.set(folders.map(\.rawValue).sorted(), forKey: Self.previewFoldersKey)
    }

    /// Флаг ставится только после того, как миниатюра сделана и записана: доступ macOS дала.
    func grantFolder(_ folder: ClipAskFolder) { setGranted(grantedFolders.union([folder])) }

    /// macOS отказала в доступе к разрешённой раньше папке (его сняли в Настройках): флаг снимается, чтобы не пробовать
    /// снова при каждом копировании и доделке. На карточках этой папки снова кнопка; macOS после отказа окна не покажет,
    /// и нажатие закончится подсказкой про Настройки.
    func revokeFolder(_ folder: ClipAskFolder) {
        guard grantedFolders.contains(folder) else { return }
        setGranted(grantedFolders.subtracting([folder]))
    }

    /// Нажата «Показать превью»: прочитать ровно этот файл с доступом к его папке только на этот вызов. Окно macOS держит
    /// вызывающий поток, поэтому не главный. Панель за это время может уйти: чтение не отменяется, результат записывается,
    /// при следующем показе миниатюра на месте. `done` — на главном потоке, если хранилище то же.
    func requestFilePreview(_ item: ClipItem, folder: ClipAskFolder, done: @escaping @MainActor (ClipFileResult) -> Void) {
        // Хранилища нет: читать некуда, на карточке снова кнопка.
        guard let store, store.isAvailable else { return done(.needsAccess(folder)) }
        let files = fileAccess(grantedFolders)
        nonisolated(unsafe) let handoff = store
        Self.previewQueue.async {
            let outcome = autoreleasepool { handoff.makeThumbnail(for: item, files: files, asking: folder) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ClipboardController.shared.finishPreview(outcome, for: item.id, folder: folder, store: handoff, done: done)
                }
            }
        }
    }

    private func finishPreview(_ outcome: ClipThumbnailOutcome, for id: UUID, folder: ClipAskFolder, store from: ClipboardStore,
                               done: @MainActor (ClipFileResult) -> Void) {
        // Хранилище отпустили или сменили, пока шло чтение: записанный файл уберёт уборка при следующем открытии,
        // на карточке снова кнопка.
        guard let store, store === from else { return done(.needsAccess(folder)) }
        switch outcome {
        case .made:
            store.applyThumbnail(outcome, to: id)
            store.saveThumbnails()
            grantFolder(folder)
            sync()
            done(.made(Data()))
            // Записи этой папки, скопированные раньше, доделываются в фоне.
            if observesSystem {
                cancelThumbnails()
                fillThumbnails()
            }
        case .denied(let denied):
            done(.denied(denied))
        case .broken, .notWritten:
            // Не «нет доступа»: файла нет, не картинка, больше предела, только в iCloud. Пометка не пишется:
            // причина может пройти, а кнопка вернётся со следующим запуском.
            done(.unavailable)
        }
    }

    // MARK: Слежение

    func poll() {
        let pasteboard = Kit.pasteboard
        let count = pasteboard.changeCount
        guard count != lastChange else { return }
        lastChange = count
        guard count != ownChange, store != nil else { return }
        let front = NSWorkspace.shared.frontmostApplication
        // Из программ-исключений не берём, даже если запись пришла без скрытого типа и программа уже ушла с переднего плана.
        let sources = frontHistory.sources() + [front?.bundleIdentifier].compactMap { $0 }
        if sources.contains(where: excludedApps.contains) { return }
        let sourceID = front?.bundleIdentifier
        let sourceName = front?.localizedName
        // Файл из «спрашиваемой» папки читается при копировании, только если доступ к ней уже дан кнопкой.
        let files = fileAccess(grantedFolders)
        // Большое содержимое не должно останавливать главный поток: на нём живёт перехват прокрутки «Мыши».
        Self.readQueue.async {
            let denied: (ClipAskFolder) -> Void = { folder in
                DispatchQueue.main.async { MainActor.assumeIsolated { ClipboardController.shared.revokeFolder(folder) } }
            }
            guard var snap = ClipboardPasteboard.snapshot(of: Kit.pasteboard, change: count, files: files, denied: denied) else { return }
            snap.sourceBundleID = sourceID
            snap.sourceName = sourceName
            // Миниатюра карточки здесь же, при копировании: панель потом не разжимает полный снимок при каждом открытии.
            // У файла-картинки её уже сделал снимок из самого файла (`ClipFileThumbnail`), если файл можно читать.
            snap.imageThumbnail = snap.imagePNG.flatMap { ClipThumbnail.make(from: $0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { ClipboardController.shared.finishRead(snap) }
            }
        }
    }

    private func finishRead(_ snap: ClipSnapshot) {
        guard isRunning, let store else { return }
        if store.ingest(snap) { sync() }
    }

    // MARK: Горячая клавиша

    func setHotKey(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        Kit.defaults.set(keyCode, forKey: Key.keyCode)
        Kit.defaults.set(modifiers, forKey: Key.modifiers)
        if isRunning && !hotKeySuspended { registerHotKey() }
    }

    func resetHotKey() { setHotKey(keyCode: Self.defaultKeyCode, modifiers: Self.defaultModifiers) }

    /// На время записи сочетания: иначе текущее сработает вместо записи.
    func suspendHotKey() {
        hotKeySuspended = true
        unregisterHotKey()
    }

    func resumeHotKey() {
        hotKeySuspended = false
        if isRunning { registerHotKey() }
    }

    private func installHandler() {
        guard handlerRef == nil else { return }
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))]
        InstallEventHandler(GetApplicationEventTarget(), clipboardHotKeyCallback, 1, &types, nil, &handlerRef)
    }

    private func registerHotKey() {
        unregisterHotKey()
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        let status = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        hotKeyError = status == noErr ? nil : "Это сочетание занято, выбери другое"
        if status != noErr { hotKeyRef = nil }
    }

    private func unregisterHotKey() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
    }

    fileprivate func hotKeyPressed() {
        guard isRunning else { return }
        togglePanel()
    }

    func togglePanel() {
        if store == nil { openStore() }
        ClipboardPanelHost.shared.toggle(controller: self)
    }

    // MARK: Исключения

    func addExcluded(_ bundleID: String) {
        guard !Kit.isOurs(bundleID), !excludedApps.contains(bundleID) else { return }
        excludedApps.append(bundleID)
        Kit.defaults.set(excludedApps, forKey: Key.excluded)
    }

    func removeExcluded(_ bundleID: String) {
        excludedApps.removeAll { $0 == bundleID }
        Kit.defaults.set(excludedApps, forKey: Key.excluded)
    }

    // MARK: История и пространства

    func setLimit(_ value: Int) {
        limit = value
        Kit.defaults.set(value, forKey: Key.limit)
        store?.setLimit(value)
        sync()
    }

    /// Панель не видна на снимках и записи экрана. Значение в Kit.defaults, окно панели меняется сразу (`ClipboardPanelHost`).
    var hidesPanelFromCapture: Bool? { ClipboardPanelHost.hidesFromCapture }

    func setHidesPanelFromCapture(_ on: Bool) {
        objectWillChange.send()
        Kit.defaults.set(on, forKey: ClipboardPanelHost.hideFromCaptureKey)
    }

    /// Панель поверх всех окон (оверлей). Значение в Kit.defaults, окно панели меняется сразу (`ClipboardPanelHost`).
    var panelOverlay: Bool? { ClipboardPanelHost.isOverlayMode }

    func setPanelOverlay(_ on: Bool) {
        objectWillChange.send()
        Kit.defaults.set(on, forKey: ClipboardPanelHost.overlayModeKey)
    }

    func clearHistory() { store?.clearHistory(); sync() }
    func delete(_ id: UUID) { store?.delete(id); sync() }
    func pin(_ id: UUID, to space: UUID?) { store?.pin(id, to: space); sync() }

    func setTitle(_ id: UUID, _ title: String?) { store?.setTitle(id, title); sync() }
    func moveRecord(_ id: UUID, to position: Int) { store?.moveRecord(id, to: position); sync() }

    func addSpace(name: String, colorID: String) { addSpace(name: name, colorID: colorID, hidesContent: false) }
    func addSpace(name: String, colorID: String, hidesContent: Bool) {
        store?.addSpace(name: name, colorID: colorID, hidesContent: hidesContent)
        sync()
    }
    func setSpaceHidden(_ id: UUID, _ hidden: Bool) { store?.setSpaceHidden(id, hidden); sync() }
    func moveSpace(_ id: UUID, to position: Int) { store?.moveSpace(id, to: position); sync() }
    func renameSpace(_ id: UUID, to name: String) { store?.renameSpace(id, to: name); sync() }
    func setColor(_ id: UUID, _ colorID: String) { store?.setColor(id, colorID); sync() }
    func moveSpace(_ id: UUID, by offset: Int) { store?.moveSpace(id, by: offset); sync() }
    func deleteSpace(_ id: UUID) { store?.deleteSpace(id); sync() }

    func imageData(_ item: ClipItem) -> Data? { store?.imageData(item) }
    func cardImageData(_ item: ClipItem) -> Data? { store?.cardImageData(item) }

    var historyCount: Int { items.filter { $0.spaceID == nil }.count }

    func refreshPermissions() { axTrusted = Kit.accessTrusted() }

    func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            if !Kit.standRefuses("системные настройки") { NSWorkspace.shared.open(url) }
        }
    }

    // MARK: Вставка

    /// Кладёт запись в буфер и шлёт ⌘V в программу, которая была впереди (панель её не активирует).
    func paste(_ item: ClipItem) {
        guard store != nil else { return }
        writeOwn(item)
        refreshPermissions()
        guard axTrusted else {
            ClipboardPanelHost.shared.hide()
            VoiceHUD.shared.showMessage("Скопировано — вставь ⌘V")
            return
        }
        Self.pasteAfterLeaving(ClipboardPanelHost.shared, send: Self.sendPaste)
    }

    /// В буфер своей записью: опрос её не примет за новую. Для каждой записи очереди отдельно: номер меняется при каждой.
    private func writeOwn(_ item: ClipItem) {
        guard let store else { return }
        ownChange = ClipboardPasteboard.write(item, imageData: store.imageData(item), to: Kit.pasteboard)
        lastChange = ownChange
        store.touch(item.id)
        sync()
    }

    /// Предел одной очереди: при 20 записях она идёт 5 с, а отменить её нечем, кроме нового открытия панели.
    static let maxPasteMany = 20
    /// Пауза после ⌘V до следующей записи: программа читает буфер, когда дойдёт до клавиши, и новая запись не должна её опередить.
    static let pasteGap = 0.25

    /// Несколько записей слева направо. Панель уходит один раз, затем запись в буфер и ⌘V для каждой; Enter не шлётся, в чат ничего не уходит.
    /// Без Универсального доступа ⌘V слать нельзя: в буфере первая запись и честное сообщение.
    func pasteMany(_ items: [ClipItem], host: ClipboardPanelHost = .shared, send: @escaping @MainActor () -> Void = ClipboardController.sendPaste) {
        guard store != nil, let first = items.first else { return }
        refreshPermissions()
        guard axTrusted else {
            writeOwn(first)
            host.hide()
            VoiceHUD.shared.showMessage("В буфере только первая из \(items.count): вставка нескольких требует Универсального доступа")
            return
        }
        let queue = Array(items.prefix(Self.maxPasteMany))
        Self.pasteSequence(host, count: queue.count, write: { [weak self] in self?.writeOwn(queue[$0]) }, send: send) {
            if items.count > queue.count { VoiceHUD.shared.showMessage("Вставлено \(queue.count) из \(items.count): за раз не больше \(Self.maxPasteMany)") }
        }
    }

    /// Очередь после ухода панели. Панель открыли снова — следующие записи не идут: ⌘V попал бы в неё саму.
    static func pasteSequence(_ host: ClipboardPanelHost, count: Int, write: @escaping @MainActor (Int) -> Void,
                              send: @escaping @MainActor () -> Void, finished: @escaping @MainActor () -> Void = {}) {
        host.hide {
            let presentation = host.presentation
            @MainActor func step(_ index: Int) {
                guard host.presentation == presentation else { return }
                guard index < count else {
                    finished()
                    return
                }
                write(index)
                send()
                DispatchQueue.main.asyncAfter(deadline: .now() + pasteGap) {
                    MainActor.assumeIsolated { step(index + 1) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + focusPause) {
                MainActor.assumeIsolated { step(0) }
            }
        }
    }

    /// Пауза между `orderOut` и ⌘V. Ключевым окно снова становится через оконный сервер, и сигнала об этом у нас нет.
    /// 0,12 с — ровно столько проходило от `orderOut` до ⌘V в выпуске 1.3.0, где вставка работает. Меньше никто не проверял.
    static let focusPause = 0.12

    /// ⌘V только после полного ухода панели: иначе клавиши попали бы в её поле поиска. Открыли панель снова за это время — ⌘V не уходит.
    static func pasteAfterLeaving(_ host: ClipboardPanelHost, send: @escaping @MainActor () -> Void) {
        host.hide {
            let presentation = host.presentation
            DispatchQueue.main.asyncAfter(deadline: .now() + focusPause) {
                MainActor.assumeIsolated {
                    if host.presentation == presentation { send() }
                }
            }
        }
    }

    static func sendPaste() {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }
}

/// Обработчик Carbon: вызывается на главном потоке.
private func clipboardHotKeyCallback(_ next: EventHandlerCallRef?, _ event: EventRef?,
                                     _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
    guard status == noErr, hotKeyID.signature == ClipboardController.signature else {
        return OSStatus(eventNotHandledErr)
    }
    DispatchQueue.main.async {
        MainActor.assumeIsolated { ClipboardController.shared.hotKeyPressed() }
    }
    return noErr
}
