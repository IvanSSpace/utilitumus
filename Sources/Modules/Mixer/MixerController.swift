import AppKit
import CoreAudio
import Foundation

/// Громкость и эквалайзер каждого приложения отдельно. Тап создаётся только для приложений,
/// у которых громкость не 100 %, включено «без звука» или эквалайзер включён и не ровный: пока микшером не
/// пользуются, звук идёт мимо него. Состояние живёт на main thread, а обход
/// процессов HAL (`MixerHAL.processes()`) считается в фоне; реалтайм-часть — в `ProcessTap`.
@MainActor
final class MixerController: MixerModel {
    static let shared = MixerController()

    /// Сколько приложение остаётся в списке после того, как замолчало: паузы
    /// между треками не должны дёргать строку и пересоздавать тап.
    private nonisolated static let lingerSeconds: TimeInterval = 3
    /// Сколько живёт тап после того, как приложение замолчало. Новый тап собирается доли секунды, и всё это время
    /// звук идёт без громкости и эквалайзера: паузы между видео и вкладками он должен пережить. Цена — перехват
    /// и устройство вывода работают это время вхолостую.
    private nonisolated static let tapHoldSeconds: TimeInterval = 60
    /// Тап без единого вызова IOProc за это время считается нерабочим.
    private static let healthSeconds: TimeInterval = 2
    private static let retrySeconds: TimeInterval = 30
    #if KIT_TEST_DEFAULTS
    /// Стенд звук не перехватывает: тап вызвал бы системный запрос разрешения на экране автора.
    private static let capturing = false
    #else
    private static let capturing = true
    #endif
    private static let volumesKey = "MixerVolumes"
    private static let mutedKey = "MixerMuted"

    /// Играют сейчас (или играли только что).
    @Published private(set) var apps: [MixerApp] = []
    /// Запущены, но молчат. Тапа у них нет: громкость только запоминается и
    /// применится в `apply`, когда приложение появится в `sessions`.
    @Published private(set) var idleApps: [MixerApp] = []
    /// Громкость или «без звука» заданы, а приложение не запущено.
    @Published private(set) var presetApps: [MixerApp] = []
    /// Запущены и молчат, но звука от них не ждём (Finder, редакторы): прячутся под «Остальные».
    @Published private(set) var otherApps: [MixerApp] = []
    /// Кто хоть раз звучал: таких показываем в «Молчат сейчас», даже если они не из списка медиа.
    private var heard: Set<String> = Set(Kit.defaults.stringArray(forKey: "MixerHeard") ?? [])
    /// Тап не получил данных или система отказала: почти всегда нет разрешения
    /// «Запись системного звука».
    @Published private(set) var permissionProblem = false
    @Published private(set) var lastError: String?
    /// Выставляет утилита при создании модуля: центр со своим встроенным микшером остаётся `false`.
    var runsInUtility = false

    private final class Session {
        var name: String
        var icon: NSImage
        var objectIDs: Set<AudioObjectID> = []
        var lastPlaying = Date()
        /// Играло в прошлом снимке: по переходу «играет → молчит» ставится метка `lastPlaying`.
        var playing = false
        var tap: ProcessTap?
        var failedAt: Date?
        init(name: String, icon: NSImage) { self.name = name; self.icon = icon }
    }

    private var sessions: [String: Session] = [:]
    private var volumes: [String: Double]
    private var muted: Set<String>
    /// Только настроенные: выключенный со значениями помнится, ненастроенный не хранится.
    private var equalizers: [String: MixerEqSetting]
    private var timer: Timer?
    /// Опрос раз в секунду, пока экран открыт; в фоне реже: новый процесс, смена
    /// устройства и включение звука у известного процесса приходят событиями.
    private static let visiblePollSeconds: TimeInterval = 1
    private static let hiddenPollSeconds: TimeInterval = 4
    /// Снимок HAL, посчитанный в фоне: процессы с владельцами и устройство вывода.
    private struct Row: Equatable {
        let objectID: AudioObjectID
        let pid: pid_t
        let bundleID: String?
        let isRunningOutput: Bool
        let owner: pid_t
        let exe: String
    }
    private struct Snapshot: Equatable {
        var rows: [Row]
        var outputUID: String?
    }
    private typealias Groups = [String: (name: String, icon: NSImage, ids: Set<AudioObjectID>, playing: Bool)]
    private nonisolated static let halQueue = DispatchQueue(label: "utilitumus.mixer.hal", qos: .utility)
    private var snapshot: Snapshot?
    /// Группы по приложениям считаются из снимка один раз, пока он не поменялся.
    private var groupsCache: Groups?
    private var fetching = false
    private var refetchRequested = false
    /// Слушатели «процесс начал/закончил вывод» — по одному на аудио-процесс.
    private var processListeners: [AudioObjectID: () -> Void] = [:]
    /// Имя и иконка незапущенных приложений: ищутся по bundle id один раз.
    private var presetMeta: [String: (name: String, icon: NSImage)] = [:]
    private var unlisten: [() -> Void] = []
    /// Экран «Микшер» открыт. Пока нет, молчащие приложения и пресеты не считаются:
    /// в фоне нужны только сессии и тапы.
    private var viewVisible = false
    /// Центр держит экран открытым (аренда экрана утилиты).
    private var leased = false
    private var screenVisible: Bool { viewVisible || leased }
    /// Отложенная запись громкостей в UserDefaults (слайдер шлёт десятки значений в секунду).
    private var persistTask: Task<Void, Never>?
    /// Приложения, у которых ползунок громкости прямо сейчас прошёл через 100 %:
    /// не сносим и не пересоздаём тап в движении, снимаем его только после отпускания.
    private var draggingTapIDs: Set<String> = []

    private init() {
        volumes = Kit.defaults.dictionary(forKey: Self.volumesKey) as? [String: Double] ?? [:]
        muted = Set(Kit.defaults.stringArray(forKey: Self.mutedKey) ?? [])
        equalizers = MixerEqSettings.read(from: Kit.defaults)
    }

    func start() {
        guard timer == nil else { return }
        // Опрос — страховка к событиям (слушатели процессов ставятся по снимку);
        // нужен и для таймеров «молчит дольше 3 с» и «тап без данных».
        schedulePoll()
        // Новый процесс и смена устройства вывода реагируют сразу, без ожидания опроса.
        for selector in [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDefaultOutputDevice] {
            unlisten.append(MixerHAL.listen(selector) {
                Task { @MainActor in MixerController.shared.refresh() }
            })
        }
        refresh()
    }

    private func schedulePoll() {
        timer?.invalidate()
        let interval = screenVisible ? Self.visiblePollSeconds : Self.hiddenPollSeconds
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { MixerController.shared.refresh() }
        }
        t.tolerance = interval * 0.3
        timer = t
    }

    func volume(for id: String) -> Double { volumes[id] ?? 1 }
    func isMuted(_ id: String) -> Bool { muted.contains(id) }
    func equalizer(for id: String) -> MixerEqSetting { equalizers[id] ?? .off }

    /// Экран показан или скрыт (`onAppear` / `onDisappear`). При показе сразу
    /// досчитываем списки молчащих.
    func setScreenVisible(_ value: Bool) { changeScreen { viewVisible = value } }

    /// Аренда экрана у утилиты: экран может быть открыт в центре, а не в этом процессе.
    func setScreenLease(_ value: Bool) { changeScreen { leased = value } }

    private func changeScreen(_ change: () -> Void) {
        let before = screenVisible
        change()
        guard screenVisible != before else { return }
        if timer != nil { schedulePoll() }
        if screenVisible { processSnapshot(); refresh() }
    }

    /// Шаг слайдера: громкость и gain тапа меняются сразу, без обхода HAL. Полный
    /// `refresh` нужен, только когда тап надо создать или убрать.
    func setVolume(_ value: Double, for id: String) {
        let clamped = min(max(value, 0), MixerEq.maxVolume)
        let before = wantsTap(id)
        if clamped == 1 { volumes[id] = nil } else { volumes[id] = clamped }
        let keepTap = clamped == 1 && sessions[id]?.tap != nil
        if keepTap { draggingTapIDs.insert(id) } else { draggingTapIDs.remove(id) }
        applyChange(id, wantsTapBefore: before, keepExistingTap: keepTap)
        schedulePersist()
    }

    func setMuted(_ value: Bool, for id: String) {
        let before = wantsTap(id)
        draggingTapIDs.remove(id)
        if value { muted.insert(id) } else { muted.remove(id) }
        applyChange(id, wantsTapBefore: before)
        publishValues()
        persist()
    }

    /// Шаг регулятора: как у ползунка громкости, звук меняется сразу, а списки и диск позже (`commitVolumes`).
    func setEqualizer(_ setting: MixerEqSetting, for id: String) {
        guard setting.isValid else { return }
        let before = wantsTap(id)
        equalizers[id] = setting == .off ? nil : setting
        applyChange(id, wantsTapBefore: before)
        schedulePersist()
    }

    /// Шаг регуляторов эффектов (лимитер, высота тона, реверберация).
    func setEffects(_ effects: MixerEffects, for id: String) {
        guard effects.isValid else { return }
        let next = equalizer(for: id).withEffects(effects)
        setEqualizer(next, for: id)
    }

    /// Сохранить текущие полосы и эффекты как пресет для приложения.
    func savePreset(for id: String) {
        let next = equalizer(for: id).savingPreset()
        guard next.isValid else { return }
        equalizers[id] = next
        publishValues()
        persist()
    }

    /// Применить ранее сохранённый пресет приложения.
    func applySavedPreset(for id: String) {
        let current = equalizer(for: id)
        guard current.saved != nil else { return }
        let before = wantsTap(id)
        let next = current.applyingSavedPreset()
        equalizers[id] = next == .off ? nil : next
        applyChange(id, wantsTapBefore: before)
        publishValues()
        persist()
    }

    /// Сбросить полосы и эффекты к ровному виду, не трогая громкость и сохранённый пресет.
    func resetEffects(for id: String) {
        let before = wantsTap(id)
        let next = equalizer(for: id).resettingEffects()
        equalizers[id] = next == .off ? nil : next
        applyChange(id, wantsTapBefore: before)
        publishValues()
        persist()
    }

    /// Вернуть приложению 100 %, звук и ровный эквалайзер (кнопка в «Настроены заранее»).
    func reset(_ id: String) {
        let before = wantsTap(id)
        draggingTapIDs.remove(id)
        volumes[id] = nil
        muted.remove(id)
        equalizers[id] = nil
        applyChange(id, wantsTapBefore: before)
        publishValues()
        persist()
    }

    /// Слайдер отпущен: публикуем итоговые значения и пишем на диск сразу.
    func commitVolumes() {
        releaseDraggingTaps()
        publishValues()
        persist()
    }

    private func releaseDraggingTaps() {
        guard !draggingTapIDs.isEmpty else { return }
        let ids = draggingTapIDs
        draggingTapIDs.removeAll()
        if ids.contains(where: { sessions[$0]?.tap != nil && !wantsTap($0) }) {
            processSnapshot()
        }
    }

    private func wantsTap(_ id: String) -> Bool { volume(for: id) != 1 || muted.contains(id) || equalizer(for: id).isActive }

    private func applyChange(_ id: String, wantsTapBefore: Bool, keepExistingTap: Bool = false) {
        let wants = wantsTap(id)
        guard let session = sessions[id] else {
            // Приложения нет в сессиях: тапа нет, громкость применится, когда оно зазвучит.
            // Но строки в «Настроены заранее» и «Молчат» могли поменять состав.
            if wants != wantsTapBefore { processSnapshot() }
            return
        }
        if wants != wantsTapBefore { session.failedAt = nil }
        if let tap = session.tap, wants || keepExistingTap {
            tap.setGain(muted.contains(id) ? 0 : Float(volume(for: id)))
            let eq = equalizer(for: id)
            tap.setEqualizer(eq.soundingBands, effects: eq.soundingEffects)
        } else if (session.tap != nil) != wants, wants != wantsTapBefore || session.failedAt == nil {
            // Тап нужно создать или убрать: это уже работа для полного прохода по снимку.
            processSnapshot()
        }
    }

    /// Точечно обновить громкость и «без звука» в уже опубликованных списках,
    /// не пересобирая их.
    private func publishValues() {
        func synced(_ list: [MixerApp]) -> [MixerApp]? {
            var result = list
            var changed = false
            for i in result.indices {
                let v = volume(for: result[i].id), m = muted.contains(result[i].id), e = equalizer(for: result[i].id)
                if result[i].volume != v || result[i].muted != m || (result[i].eq != nil && result[i].eq != e) {
                    result[i].volume = v
                    result[i].muted = m
                    if result[i].eq != nil { result[i].eq = e }
                    changed = true
                }
            }
            return changed ? result : nil
        }
        if let l = synced(apps) { apps = l }
        if let l = synced(idleApps) { idleApps = l }
        if let l = synced(otherApps) { otherApps = l }
        if let l = synced(presetApps) { presetApps = l }
    }

    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.releaseDraggingTaps()
            self?.publishValues()
            self?.persist()
        }
    }

    private func persist() {
        persistTask?.cancel()
        persistTask = nil
        Kit.defaults.set(volumes, forKey: Self.volumesKey)
        Kit.defaults.set(Array(muted), forKey: Self.mutedKey)
        MixerEqSettings.write(equalizers, to: Kit.defaults)
    }

    /// Выключение модуля или выход: снести все тапы и агрегаты, чтобы звук
    /// приложений вернулся как был.
    func stop() {
        if persistTask != nil { persist() }
        draggingTapIDs.removeAll()
        timer?.invalidate()
        timer = nil
        unlisten.forEach { $0() }
        unlisten = []
        processListeners.values.forEach { $0() }
        processListeners = [:]
        snapshot = nil
        groupsCache = nil
        fetching = false
        refetchRequested = false
        for session in sessions.values {
            session.tap?.destroy()
            session.tap = nil
        }
        sessions = [:]
        apps = []
        idleApps = []
        presetApps = []
        otherApps = []
        permissionProblem = false
        lastError = nil
    }

    #if KIT_TEST_DEFAULTS
    /// Стенд: готовые списки вместо снимка HAL. `start()` стенд не зовёт, поэтому тапов нет.
    func testPin(apps: [MixerApp] = [], idle: [MixerApp] = [], preset: [MixerApp] = [], other: [MixerApp] = [],
                 permissionProblem: Bool = false, lastError: String? = nil) {
        self.apps = apps
        idleApps = idle
        presetApps = preset
        otherApps = other
        self.permissionProblem = permissionProblem
        self.lastError = lastError
        let all = apps + idle + preset + other
        volumes = [:]
        for app in all where app.volume != 1 { volumes[app.id] = app.volume }
        muted = Set(all.filter(\.muted).map(\.id))
        equalizers = [:]
        for app in all { if let eq = app.eq, eq != .off { equalizers[app.id] = eq } }
    }
    #endif

    // MARK: - Обновление

    /// Запросить свежий снимок HAL: обход процессов идёт в фоне, на main приходит
    /// результат. Запросы во время обхода склеиваются в один повторный.
    private func refresh() {
        // Уже поставленный в очередь вызов после stop() не должен снова создать тапы.
        guard timer != nil else { return }
        if fetching { refetchRequested = true; return }
        fetching = true
        let me = ProcessInfo.processInfo.processIdentifier
        Self.halQueue.async {
            let snap = Self.fetchSnapshot(me: me)
            Task { @MainActor in MixerController.shared.finishFetch(snap) }
        }
    }

    private nonisolated static func fetchSnapshot(me: pid_t) -> Snapshot {
        let rows: [Row] = MixerHAL.processes().compactMap { process in
            guard process.pid != me else { return nil }
            let owner = MixerHAL.responsiblePID(for: process.pid)
            guard owner != me else { return nil }
            return Row(objectID: process.objectID, pid: process.pid, bundleID: process.bundleID,
                       isRunningOutput: process.isRunningOutput, owner: owner,
                       exe: executableName(of: process.pid))
        }
        return Snapshot(rows: rows, outputUID: MixerHAL.defaultOutputUID())
    }

    private func finishFetch(_ snap: Snapshot) {
        fetching = false
        guard timer != nil else { return }
        // Публикуем и пересчитываем только при изменении.
        if snap != snapshot {
            if snap.rows != snapshot?.rows { groupsCache = nil; syncProcessListeners(snap.rows) }
            snapshot = snap
        }
        processSnapshot()
        if refetchRequested { refetchRequested = false; refresh() }
    }

    /// Включение вывода у уже известного процесса событием приходит только по его
    /// объекту: слушаем каждый, чтобы громкость применялась сразу, а не по опросу.
    private func syncProcessListeners(_ rows: [Row]) {
        let ids = Set(rows.map(\.objectID))
        for (id, off) in processListeners where !ids.contains(id) { off(); processListeners[id] = nil }
        for id in ids where processListeners[id] == nil {
            processListeners[id] = MixerHAL.listen(kAudioProcessPropertyIsRunningOutput, on: id) {
                Task { @MainActor in MixerController.shared.refresh() }
            }
        }
    }

    private func buildGroups(_ rows: [Row]) -> Groups {
        var groups: Groups = [:]
        for row in rows {
            let app = NSRunningApplication(processIdentifier: row.owner)
            let key = app?.bundleIdentifier ?? row.bundleID ?? "exe:\(row.exe)"
            var group = groups[key] ?? (
                app?.localizedName ?? row.exe,
                app?.icon ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: nil) ?? NSImage(),
                [], false)
            group.ids.insert(row.objectID)
            group.playing = group.playing || row.isRunningOutput
            groups[key] = group
        }
        return groups
    }

    /// Применить последний снимок: сессии, тапы, опубликованные списки.
    private func processSnapshot() {
        guard timer != nil, let snapshot else { return }
        let now = Date()
        let me = ProcessInfo.processInfo.processIdentifier
        let groups = groupsCache ?? buildGroups(snapshot.rows)
        groupsCache = groups

        for (key, group) in groups {
            // В список попадают только те, кто играет (или играл только что).
            guard group.playing || sessions[key] != nil else { continue }
            let session = sessions[key] ?? Session(name: group.name, icon: group.icon)
            sessions[key] = session
            session.objectIDs = group.ids
            if group.playing, !key.hasPrefix("exe:"), heard.insert(key).inserted {
                Kit.defaults.set(Array(heard).sorted(), forKey: "MixerHeard")
            }
            session.lastPlaying = Self.lastHeard(session.lastPlaying, wasPlaying: session.playing, playing: group.playing, now: now)
            session.playing = group.playing
        }

        // Процесс закрылся или давно молчит: строку и тап убираем, звук возвращается.
        for (key, session) in sessions where groups[key] == nil || Self.expired(lastHeard: session.lastPlaying, now: now, tapped: session.tap != nil) {
            session.tap?.destroy()
            sessions[key] = nil
        }

        let outputUID = snapshot.outputUID
        for (key, session) in sessions { apply(key, session, outputUID: outputUID, now: now) }
        clearPermissionProblemIfWorking()

        // Строка уходит из «Играют» через 3 с, а тап может жить дольше: такие приложения уже в «Молчат».
        let shown = sessions.filter { !Self.expired(lastHeard: $0.value.lastPlaying, now: now, tapped: false) }
        let list = shown.map { key, session in
            MixerApp(id: key, name: session.name, icon: session.icon,
                     volume: volume(for: key), muted: muted.contains(key), eq: equalizer(for: key))
        }.sorted(by: Self.byName)
        // Публикуем только изменения, иначе SwiftUI перерисовывает экран раз в секунду зря.
        if list != apps { apps = list }

        // Молчащие и пресеты нужны только открытому экрану.
        guard screenVisible else { return }
        let (quiet, preset) = quietApps(excluding: Set(shown.keys), me: me)
        let configured = configuredIDs
        let likely = quiet.filter { heard.contains($0.id) || configured.contains($0.id) || Self.isMediaApp($0.id) }
        let likelyIDs = Set(likely.map(\.id))
        let other = quiet.filter { !likelyIDs.contains($0.id) }
        if likely != idleApps { idleApps = likely }
        if other != otherApps { otherApps = other }
        if preset != presetApps { presetApps = preset }
    }

    /// Когда приложение звучало последний раз. Снимок с закрытым экраном приходит раз в 4 с, а событие
    /// «вывод остановился» — сразу: первый «молчит» после «играет» значит, что звук оборвался только что,
    /// а не во время прошлого снимка. Иначе пауза между треками сносила тап, и новый звук шёл без громкости.
    nonisolated static func lastHeard(_ previous: Date, wasPlaying: Bool, playing: Bool, now: Date) -> Date {
        playing || wasPlaying ? now : previous
    }

    /// Молчит дольше срока: строку без тапа снимаем через `lingerSeconds`, с тапом — через `tapHoldSeconds`.
    nonisolated static func expired(lastHeard: Date, now: Date, tapped: Bool) -> Bool {
        now.timeIntervalSince(lastHeard) > (tapped ? tapHoldSeconds : lingerSeconds)
    }

    private var configuredIDs: Set<String> { Set(volumes.keys).union(muted).union(equalizers.filter(\.value.isActive).keys) }

    private static func byName(_ a: MixerApp, _ b: MixerApp) -> Bool {
        (a.name.localizedLowercase, a.id) < (b.name.localizedLowercase, b.id)
    }

    /// Молчащие приложения: запущенные обычные (idle) и те, для кого что-то
    /// настроено, а среди запущенных обычных их нет (preset). Тапы им не нужны:
    /// громкость лежит в `volumes`, и `apply` возьмёт её, когда появится звук.
    private func quietApps(excluding active: Set<String>, me: pid_t) -> (idle: [MixerApp], preset: [MixerApp]) {
        var idle: [MixerApp] = []
        var seen: Set<String> = []
        var running: Set<String> = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != me {
            guard let id = app.bundleIdentifier else { continue }
            running.insert(id)
            guard !active.contains(id), seen.insert(id).inserted else { continue }
            idle.append(MixerApp(id: id, name: app.localizedName ?? id,
                                 icon: app.icon ?? Self.genericIcon,
                                 volume: volume(for: id), muted: muted.contains(id), eq: equalizer(for: id)))
        }

        let configured = configuredIDs
        let preset = configured.subtracting(active).subtracting(running).map { id in
            let meta = presetMeta[id] ?? Self.lookupMeta(id)
            presetMeta[id] = meta
            return MixerApp(id: id, name: meta.name, icon: meta.icon,
                            volume: volume(for: id), muted: muted.contains(id), eq: equalizer(for: id))
        }
        return (idle.sorted(by: Self.byName), preset.sorted(by: Self.byName))
    }

    /// Приложения, от которых обычно ждут звука: браузеры, мессенджеры, созвоны, плееры.
    private static let mediaPrefixes = [
        "com.google.Chrome", "company.thebrowser.", "com.apple.Safari", "org.mozilla.", "com.microsoft.edgemac",
        "com.brave.", "com.operasoftware.", "ru.yandex.", "com.vivaldi.", "org.chromium.",
        "ru.keepcoder.Telegram", "com.tdesktop.", "com.hnc.Discord", "com.tinyspeck.slackmacgap", "us.zoom.",
        "com.microsoft.teams", "com.skype.", "net.whatsapp.", "desktop.WhatsApp", "com.apple.FaceTime",
        "com.spotify.", "com.apple.Music", "com.apple.podcasts", "com.apple.TV", "org.videolan.", "com.colliderli.iina",
        "com.apple.QuickTimePlayerX", "com.apple.iWork.Keynote", "tv.twitch.", "com.valvesoftware.",
    ]

    private static func isMediaApp(_ id: String) -> Bool {
        mediaPrefixes.contains { id.hasPrefix($0) }
    }

    private static var genericIcon: NSImage {
        NSImage(systemSymbolName: "waveform", accessibilityDescription: nil) ?? NSImage()
    }

    private static func lookupMeta(_ id: String) -> (name: String, icon: NSImage) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            let name = FileManager.default.displayName(atPath: url.path)
            return (name.hasSuffix(".app") ? String(name.dropLast(4)) : name, NSWorkspace.shared.icon(forFile: url.path))
        }
        return (id.hasPrefix("exe:") ? String(id.dropFirst(4)) : id, genericIcon)
    }

    private func apply(_ key: String, _ session: Session, outputUID: String?, now: Date) {
        let wanted = wantsTap(key) || (session.tap != nil && draggingTapIDs.contains(key))
        let gain = muted.contains(key) ? 0 : Float(volume(for: key))
        let eq = equalizer(for: key)

        // Тап прибит к набору процессов и к устройству вывода: изменились — пересобираем.
        if let tap = session.tap,
           !wanted || tap.processObjectIDs != session.objectIDs || tap.outputUID != outputUID {
            tap.destroy()
            session.tap = nil
        }

        if let tap = session.tap {
            // Тап без данных держит приложение заглушенным — снимаем, пока не поздно.
            if tap.callbackCount == 0, now.timeIntervalSince(tap.createdAt) > Self.healthSeconds {
                tap.destroy()
                session.tap = nil
                session.failedAt = now
                permissionProblem = true
                lastError = "Тап не получает звук"
            } else {
                tap.setGain(gain)
                tap.setEqualizer(eq.soundingBands, effects: eq.soundingEffects)
            }
            return
        }

        guard Self.capturing, wanted, let outputUID, !session.objectIDs.isEmpty else { return }
        if let failedAt = session.failedAt, now.timeIntervalSince(failedAt) < Self.retrySeconds { return }
        do {
            session.tap = try ProcessTap(processObjectIDs: session.objectIDs, outputUID: outputUID, gain: gain,
                                         equalizer: eq.soundingBands, effects: eq.soundingEffects)
            session.failedAt = nil
        } catch {
            session.failedAt = now
            lastError = error.localizedDescription
            if (error as? ProcessTapError)?.isPermissionDenied == true { permissionProblem = true }
        }
    }

    /// Все живые тапы работают — разрешение точно есть, предупреждение снимаем.
    private func clearPermissionProblemIfWorking() {
        if permissionProblem, sessions.values.contains(where: { ($0.tap?.callbackCount ?? 0) > 0 }) {
            permissionProblem = false
            lastError = nil
        }
    }

    private nonisolated static func executableName(of pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : "pid \(pid)"
    }
}
