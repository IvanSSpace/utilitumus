import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Инструмент холста редактора. По умолчанию активна «Точка».
enum ReportEditorTool: Hashable, Identifiable {
    case annotation(ReportAnnotationType)
    case redact
    case pan

    var id: String {
        switch self {
        case .annotation(let t): return t.rawValue
        case .redact: return "redact"
        case .pan: return "pan"
        }
    }

    var title: String {
        switch self {
        case .annotation(let t): return t.title
        case .redact: return "Скрыть"
        case .pan: return "Рука"
        }
    }

    var icon: String {
        switch self {
        case .annotation(let t): return t.icon
        case .redact: return "eye.slash"
        case .pan: return "hand.raised"
        }
    }
}

/// Единый снимок состояния редактора для Undo/Redo (пометки, скрытия, миниатюры и тексты).
struct ReportEditorSnapshot: Equatable {
    var screenshots: [ReportScreenshot]
    var extraFiles: [ReportExtraFile]
    var annotations: [ReportAnnotation]
    var redactions: [ReportRedaction]
    var nextAnnotationNumber: Int
    var title: String
    var description: String

    init(from draft: ReportDraft) {
        self.screenshots = draft.screenshots
        self.extraFiles = draft.extraFiles
        self.annotations = draft.annotations
        self.redactions = draft.redactions
        self.nextAnnotationNumber = draft.nextAnnotationNumber
        self.title = draft.title
        self.description = draft.description
    }

    func apply(to draft: inout ReportDraft) {
        draft.screenshots = screenshots
        draft.extraFiles = extraFiles
        draft.annotations = annotations
        draft.redactions = redactions
        draft.nextAnnotationNumber = nextAnnotationNumber
        draft.title = title
        draft.description = description
    }
}

/// Стек отмены/повтора единой модели редактора.
struct ReportUndoStack {
    private(set) var undoStack: [ReportEditorSnapshot] = []
    private(set) var redoStack: [ReportEditorSnapshot] = []
    let maxDepth: Int
    private var textGroup: (field: String, lastChange: TimeInterval)?

    init(maxDepth: Int = 60) {
        self.maxDepth = maxDepth
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    mutating func recordText(_ current: ReportEditorSnapshot, field: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if textGroup?.field != field || now - (textGroup?.lastChange ?? 0) >= 1 {
            record(current)
        }
        textGroup = (field, now)
    }

    mutating func record(_ current: ReportEditorSnapshot) {
        textGroup = nil
        redoStack.removeAll()
        if undoStack.last == current { return }
        undoStack.append(current)
        if undoStack.count > maxDepth {
            undoStack.removeFirst(undoStack.count - maxDepth)
        }
    }

    mutating func undo(current: ReportEditorSnapshot) -> ReportEditorSnapshot? {
        textGroup = nil
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(current)
        return previous
    }

    mutating func redo(current: ReportEditorSnapshot) -> ReportEditorSnapshot? {
        textGroup = nil
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(current)
        return next
    }
}

// MARK: - Главный вид редактора репорта (по референсу)

struct ReportEditorView: View {
    @ObservedObject var service: ReportService
    var onRecapture: (() -> ReportCapturedImage?)?
    var onClose: () -> Void

    @State private var draft: ReportDraft
    @State private var selectedScreenshotId: String?
    @State private var selectedAnnotationId: String?
    @State private var activeTool: ReportEditorTool = .annotation(.point)
    @State private var zoom: CGFloat = 1.0
    @State private var zoomBase: CGFloat?
    @State private var pan: CGSize = .zero
    @State private var canvasViewportSize: CGSize = CGSize(width: 600, height: 500)
    @State private var undoStack = ReportUndoStack()

    @State private var showDestinationPicker = false
    @State private var destinationQuery = ""
    @State private var showPackageDetails = false
    @State private var localMessage: String?

    @FocusState private var focusedAnnotationId: String?

    // Состояние рисования/перетаскивания/изменения размера на холсте
    @State private var gestureDidDrag = false
    @State private var drawingStart: [Double]?
    @State private var drawingCurrent: [Double]?
    @State private var freehandPoints: [[Double]] = []
    @State private var draggingAnnotationId: String?
    @State private var resizingHandle: (annotationId: String, pointIndex: Int)?
    @State private var dragStartNormalized: [Double]?
    @State private var dragOriginalPoints: [[Double]]?
    @State private var panStartOffset: CGSize?

    private let accentBlue = Color(red: 0.34, green: 0.42, blue: 0.95)
    private let markerOrange = Color(red: 0.96, green: 0.62, blue: 0.07)

    init(
        service: ReportService,
        draft: ReportDraft,
        onRecapture: (() -> ReportCapturedImage?)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.service = service
        self.onRecapture = onRecapture
        self.onClose = onClose
        self._draft = State(initialValue: draft)
        self._selectedScreenshotId = State(initialValue: draft.screenshots.first?.id)
    }

    private var activeScreenshot: ReportScreenshot? {
        if let id = selectedScreenshotId, let found = draft.screenshots.first(where: { $0.id == id }) {
            return found
        }
        return draft.screenshots.first
    }

    private var activeTarget: ReportTarget {
        ReportRegistry.target(id: draft.targetId) ?? ReportRegistry.target(id: "app.launcher")!
    }

    var body: some View {
        HStack(spacing: 0) {
            canvasPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            rightPanel
                .frame(width: 344)
        }
        .background(Color(red: 0.06, green: 0.06, blue: 0.08))
        .frame(minWidth: 940, minHeight: 620)
        .onChange(of: service.activeDraft?.draftId) { _, _ in
            if let latest = service.activeDraft, latest.draftId != draft.draftId {
                draft = latest
                selectedScreenshotId = latest.screenshots.first?.id
                selectedAnnotationId = nil
                undoStack = ReportUndoStack()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .submitActiveReport)) { _ in
            submitNow()
        }
    }

    // MARK: - Левая область: холст и плавающая панель инструментов

    private var canvasPane: some View {
        ZStack(alignment: .top) {
            Color(red: 0.055, green: 0.055, blue: 0.075)
                .ignoresSafeArea()

            if let shot = activeScreenshot, let nsImage = service.screenshotImage(for: shot) {
                GeometryReader { geo in
                    let imageSize = CGSize(width: shot.widthPx, height: shot.heightPx)
                    let rect = ReportGeometry.displayedRect(
                        imageSize: imageSize,
                        viewportSize: geo.size,
                        zoom: zoom,
                        pan: pan,
                        padding: 40
                    )
                    ZStack {
                        // Сам снимок
                        Image(nsImage: nsImage)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: rect.width, height: rect.height)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(.white.opacity(0.12), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(0.55), radius: 22, y: 10)
                            .position(x: rect.midX, y: rect.midY)

                        // Слой скрытых областей и пометок
                        annotationsLayer(for: shot, imageSize: imageSize, viewportSize: geo.size)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .onAppear { canvasViewportSize = geo.size }
                    .onChange(of: geo.size) { _, newSize in canvasViewportSize = newSize }
                    .gesture(canvasDragGesture(shot: shot, imageSize: imageSize, viewportSize: geo.size))
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                let base = zoomBase ?? zoom
                                zoomBase = base
                                zoom = min(max(base * value, 0.35), 4.0)
                            }
                            .onEnded { _ in
                                zoomBase = nil
                            }
                    )
                }
            } else {
                emptyCanvasPlaceholder
            }

            // Плавающая панель инструментов сверху по центру
            floatingToolbar
                .padding(.top, 14)

            // Нижний индикатор масштаба
            VStack {
                Spacer()
                HStack(spacing: 8) {
                    if let notice = service.lastError ?? localMessage {
                        Text(notice)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Capsule().fill(.black.opacity(0.65)))
                    }
                    Spacer()
                    zoomPill
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
    }

    private var emptyCanvasPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 36))
                .foregroundStyle(.white.opacity(0.35))
            Text("Снимок не получен")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            Text("Можно повторить захват окна или импортировать PNG/JPEG.")
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            HStack(spacing: 10) {
                if onRecapture != nil {
                    DSButton("Повторить снимок", icon: "camera", style: .primary, small: true) {
                        recaptureWindow()
                    }
                }
                DSButton("Импортировать файл…", icon: "photo.badge.plus", style: .secondary, small: true) {
                    importImageFile()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var floatingToolbar: some View {
        HStack(spacing: 4) {
            ForEach(ReportAnnotationType.allCases) { type in
                toolButton(.annotation(type))
            }
            toolButton(.redact)
            toolButton(.pan)

            Divider()
                .frame(height: 18)
                .overlay(.white.opacity(0.16))
                .padding(.horizontal, 4)

            iconActionButton(icon: "arrow.uturn.backward", help: "Отменить", disabled: !undoStack.canUndo) {
                performUndo()
            }
            iconActionButton(icon: "arrow.uturn.forward", help: "Повторить", disabled: !undoStack.canRedo) {
                performRedo()
            }
            iconActionButton(icon: "viewfinder", help: "Вписать снимок в окно", disabled: false) {
                zoom = 1.0
                pan = .zero
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(Color(red: 0.13, green: 0.13, blue: 0.17).opacity(0.95))
        )
        .overlay(
            Capsule()
                .stroke(.white.opacity(0.12), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }

    private func toolButton(_ tool: ReportEditorTool) -> some View {
        let selected = activeTool == tool
        return Button {
            activeTool = tool
        } label: {
            HStack(spacing: 5) {
                Image(systemName: tool.icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(tool.title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(selected ? .white : .white.opacity(0.75))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(selected ? accentBlue.opacity(0.85) : .clear)
            )
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func iconActionButton(icon: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(disabled ? 0.28 : 0.82))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(disabled)
        .help(help)
    }

    private var zoomPill: some View {
        HStack(spacing: 6) {
            Button { zoom = max(0.35, zoom - 0.25) } label: {
                Image(systemName: "minus").font(.system(size: 10.5, weight: .bold))
            }
            .buttonStyle(.plain).focusable(false)
            Text("\(Int(round(zoom * 100)))%")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .frame(minWidth: 38)
            Button { zoom = min(4.0, zoom + 0.25) } label: {
                Image(systemName: "plus").font(.system(size: 10.5, weight: .bold))
            }
            .buttonStyle(.plain).focusable(false)
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color(red: 0.13, green: 0.13, blue: 0.17).opacity(0.9)))
        .overlay(Capsule().stroke(.white.opacity(0.1), lineWidth: 0.7))
    }

    // MARK: - Отрисовка пометок и скрытий поверх снимка

    private func annotationsLayer(for shot: ReportScreenshot, imageSize: CGSize, viewportSize: CGSize) -> some View {
        let shotRedactions = draft.redactions.filter { $0.attachmentId == shot.id }
        let shotAnnotations = draft.annotations.filter { $0.attachmentId == shot.id }

        return ZStack {
            // Скрытые личные области
            ForEach(shotRedactions) { mask in
                let p0 = ReportGeometry.normalizedToView(normalized: [mask.minX, mask.minY], imageSize: imageSize,
                                                         viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40)
                let p1 = ReportGeometry.normalizedToView(normalized: [mask.maxX, mask.maxY], imageSize: imageSize,
                                                         viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40)
                let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                               width: max(abs(p1.x - p0.x), 4), height: max(abs(p1.y - p0.y), 4))
                Rectangle()
                    .fill(Color(red: 0.08, green: 0.08, blue: 0.10))
                    .overlay(Rectangle().stroke(.white.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .overlay(Text("Скрыто").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.55)))
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
            }

            // Фигуры пометок
            ForEach(shotAnnotations) { ann in
                let isSelected = ann.id == selectedAnnotationId
                annotationShapeView(ann, isSelected: isSelected, imageSize: imageSize, viewportSize: viewportSize)
            }

            // Живое предпросмотровое рисование
            if let start = drawingStart, let current = drawingCurrent {
                liveDrawingPreview(start: start, current: current, imageSize: imageSize, viewportSize: viewportSize)
            }
        }
    }

    @ViewBuilder
    private func annotationShapeView(
        _ ann: ReportAnnotation,
        isSelected: Bool,
        imageSize: CGSize,
        viewportSize: CGSize
    ) -> some View {
        let pts = ann.points.map {
            ReportGeometry.normalizedToView(normalized: $0, imageSize: imageSize,
                                            viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40)
        }
        let anchor = ReportGeometry.normalizedToView(
            normalized: ReportGeometry.badgeAnchor(for: ann),
            imageSize: imageSize,
            viewportSize: viewportSize,
            zoom: zoom,
            pan: pan,
            padding: 40
        )

        ZStack {
            switch ann.type {
            case .point:
                EmptyView()
            case .rect:
                if pts.count == 2 {
                    let r = CGRect(x: min(pts[0].x, pts[1].x), y: min(pts[0].y, pts[1].y),
                                   width: max(abs(pts[1].x - pts[0].x), 2), height: max(abs(pts[1].y - pts[0].y), 2))
                    Rectangle()
                        .fill(markerOrange.opacity(isSelected ? 0.20 : 0.10))
                        .overlay(Rectangle().stroke(isSelected ? .white : markerOrange, lineWidth: isSelected ? 2.8 : 2.2))
                        .frame(width: r.width, height: r.height)
                        .position(x: r.midX, y: r.midY)
                    if isSelected {
                        ForEach(0..<2, id: \.self) { idx in
                            Circle()
                                .fill(.white)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().stroke(accentBlue, lineWidth: 2))
                                .position(pts[idx])
                        }
                    }
                }
            case .arrow:
                if pts.count == 2 {
                    ArrowShape(start: pts[0], end: pts[1])
                        .stroke(isSelected ? .white : markerOrange, style: StrokeStyle(lineWidth: isSelected ? 3.2 : 2.5, lineCap: .round, lineJoin: .round))
                    if isSelected {
                        ForEach(0..<2, id: \.self) { idx in
                            Circle()
                                .fill(.white)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().stroke(accentBlue, lineWidth: 2))
                                .position(pts[idx])
                        }
                    }
                }
            case .freehand:
                if pts.count >= 2 {
                    Path { path in
                        path.move(to: pts[0])
                        for p in pts.dropFirst() { path.addLine(to: p) }
                    }
                    .stroke(isSelected ? .white : markerOrange, style: StrokeStyle(lineWidth: isSelected ? 3.2 : 2.5, lineCap: .round, lineJoin: .round))
                }
            }

            // Оранжевый номерной маркер с контрастной обводкой
            ZStack {
                Circle()
                    .fill(markerOrange)
                    .frame(width: isSelected ? 28 : 24, height: isSelected ? 28 : 24)
                    .overlay(Circle().stroke(isSelected ? accentBlue : .white, lineWidth: isSelected ? 2.5 : 2))
                    .shadow(color: .black.opacity(0.45), radius: 4, y: 2)
                Text("\(ann.number)")
                    .font(.system(size: isSelected ? 13 : 12, weight: .bold))
                    .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.10))
            }
            .position(anchor)
        }
    }

    @ViewBuilder
    private func liveDrawingPreview(
        start: [Double],
        current: [Double],
        imageSize: CGSize,
        viewportSize: CGSize
    ) -> some View {
        let p0 = ReportGeometry.normalizedToView(normalized: start, imageSize: imageSize,
                                                 viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40)
        let p1 = ReportGeometry.normalizedToView(normalized: current, imageSize: imageSize,
                                                 viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40)
        switch activeTool {
        case .annotation(.rect):
            let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                           width: max(abs(p1.x - p0.x), 2), height: max(abs(p1.y - p0.y), 2))
            Rectangle()
                .fill(markerOrange.opacity(0.14))
                .overlay(Rectangle().stroke(markerOrange, style: StrokeStyle(lineWidth: 2, dash: [5, 3])))
                .frame(width: r.width, height: r.height)
                .position(x: r.midX, y: r.midY)
        case .annotation(.arrow):
            ArrowShape(start: p0, end: p1)
                .stroke(markerOrange, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
        case .annotation(.freehand):
            let pts = freehandPoints.map {
                ReportGeometry.normalizedToView(normalized: $0, imageSize: imageSize,
                                                viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40)
            }
            if pts.count >= 2 {
                Path { path in
                    path.move(to: pts[0])
                    for p in pts.dropFirst() { path.addLine(to: p) }
                }
                .stroke(markerOrange, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }
        case .redact:
            let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                           width: max(abs(p1.x - p0.x), 2), height: max(abs(p1.y - p0.y), 2))
            Rectangle()
                .fill(Color.black.opacity(0.75))
                .overlay(Rectangle().stroke(.white.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
                .frame(width: r.width, height: r.height)
                .position(x: r.midX, y: r.midY)
        default:
            EmptyView()
        }
    }

    // MARK: - Жесты холста (точка, рамка, стрелка, перо, скрытие, перемещение и панорамирование)

    private func canvasDragGesture(shot: ReportScreenshot, imageSize: CGSize, viewportSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard gestureDidDrag || ReportGeometry.isCanvasDrag(value.translation) else { return }
                gestureDidDrag = true
                if activeTool == .pan {
                    if panStartOffset == nil { panStartOffset = pan }
                    let base = panStartOffset ?? .zero
                    pan = CGSize(width: base.width + value.translation.width,
                                 height: base.height + value.translation.height)
                    return
                }

                let normStart = ReportGeometry.viewToNormalized(
                    viewPoint: value.startLocation, imageSize: imageSize,
                    viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40
                )
                let normCurrent = ReportGeometry.viewToNormalized(
                    viewPoint: value.location, imageSize: imageSize,
                    viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40
                )

                // Проверяем маркеры изменения размера у выбранной рамки или стрелки
                if drawingStart == nil && draggingAnnotationId == nil && resizingHandle == nil {
                    let shotAnns = draft.annotations.filter { $0.attachmentId == shot.id }
                    if let selId = selectedAnnotationId,
                       let selAnn = shotAnns.first(where: { $0.id == selId }),
                       (selAnn.type == .rect || selAnn.type == .arrow),
                       selAnn.points.count == 2 {
                        for idx in 0..<2 {
                            let handlePt = ReportGeometry.normalizedToView(
                                normalized: selAnn.points[idx], imageSize: imageSize,
                                viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40
                            )
                            if hypot(value.startLocation.x - handlePt.x, value.startLocation.y - handlePt.y) <= 14 {
                                resizingHandle = (selAnn.id, idx)
                                dragOriginalPoints = selAnn.points
                                pushUndoSnapshot()
                                return
                            }
                        }
                    }

                    // Если начали на существующей пометке в режиме Точка — выбираем и перетаскиваем её
                    if activeTool == .annotation(.point),
                       let hit = ReportGeometry.hitTest(
                           viewPoint: value.startLocation,
                           annotations: shotAnns,
                           imageSize: imageSize,
                           viewportSize: viewportSize,
                           zoom: zoom,
                           pan: pan,
                           padding: 40
                       ) {
                        selectedAnnotationId = hit.id
                        focusedAnnotationId = hit.id
                        draggingAnnotationId = hit.id
                        dragStartNormalized = normStart
                        dragOriginalPoints = hit.points
                        pushUndoSnapshot()
                        return
                    }
                    let rect = ReportGeometry.displayedRect(imageSize: imageSize, viewportSize: viewportSize,
                                                             zoom: zoom, pan: pan, padding: 40)
                    guard rect.contains(value.startLocation) else { return }
                    drawingStart = normStart
                    if activeTool == .annotation(.freehand) {
                        freehandPoints = [normStart]
                    }
                }

                if let handle = resizingHandle,
                   let origPts = dragOriginalPoints,
                   origPts.count == 2,
                   let idx = draft.annotations.firstIndex(where: { $0.id == handle.annotationId }) {
                    let other = origPts[handle.pointIndex == 0 ? 1 : 0]
                    if draft.annotations[idx].type == .rect {
                        draft.annotations[idx].points = ReportGeometry.normalizedRectCorners(other, normCurrent)
                    } else if draft.annotations[idx].type == .arrow {
                        var updated = origPts
                        updated[handle.pointIndex] = normCurrent
                        draft.annotations[idx].points = updated
                    }
                    return
                }

                if let dragId = draggingAnnotationId,
                   let startPt = dragStartNormalized,
                   let origPts = dragOriginalPoints,
                   let idx = draft.annotations.firstIndex(where: { $0.id == dragId }) {
                    let dx = normCurrent[0] - startPt[0]
                    let dy = normCurrent[1] - startPt[1]
                    draft.annotations[idx].points = ReportGeometry.translated(points: origPts, dx: dx, dy: dy)
                    return
                }

                drawingCurrent = normCurrent
                if activeTool == .annotation(.freehand) {
                    if let last = freehandPoints.last {
                        let dist = hypot(normCurrent[0] - last[0], normCurrent[1] - last[1])
                        if dist > 0.004 { freehandPoints.append(normCurrent) }
                    } else {
                        freehandPoints.append(normCurrent)
                    }
                }
            }
            .onEnded { value in
                defer {
                    gestureDidDrag = false
                    drawingStart = nil
                    drawingCurrent = nil
                    freehandPoints = []
                    draggingAnnotationId = nil
                    resizingHandle = nil
                    dragStartNormalized = nil
                    dragOriginalPoints = nil
                    panStartOffset = nil
                }

                if !gestureDidDrag {
                    let points = draft.annotations.filter { $0.attachmentId == shot.id }
                    if let hit = ReportGeometry.hitTest(viewPoint: value.location, annotations: points,
                                                        imageSize: imageSize, viewportSize: viewportSize,
                                                        zoom: zoom, pan: pan, padding: 40) {
                        selectedAnnotationId = hit.id
                        focusedAnnotationId = hit.id
                    } else if activeTool == .annotation(.point),
                              ReportGeometry.displayedRect(imageSize: imageSize, viewportSize: viewportSize,
                                                           zoom: zoom, pan: pan, padding: 40).contains(value.location) {
                        let point = ReportGeometry.viewToNormalized(
                            viewPoint: value.location, imageSize: imageSize,
                            viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40)
                        addAnnotation(type: .point, attachmentId: shot.id, points: [point])
                    }
                    return
                }
                if activeTool == .pan { return }

                if draggingAnnotationId != nil || resizingHandle != nil {
                    persistDraft()
                    return
                }

                guard let normStart = drawingStart else { return }
                let normEnd = ReportGeometry.viewToNormalized(
                    viewPoint: value.location, imageSize: imageSize,
                    viewportSize: viewportSize, zoom: zoom, pan: pan, padding: 40
                )

                switch activeTool {
                case .annotation(.point):
                    addAnnotation(type: .point, attachmentId: shot.id, points: [normEnd])
                case .annotation(.rect):
                    let corners = ReportGeometry.normalizedRectCorners(normStart, normEnd)
                    if abs(corners[1][0] - corners[0][0]) > 0.005 && abs(corners[1][1] - corners[0][1]) > 0.005 {
                        addAnnotation(type: .rect, attachmentId: shot.id, points: corners)
                    }
                case .annotation(.arrow):
                    if hypot(normEnd[0] - normStart[0], normEnd[1] - normStart[1]) > 0.008 {
                        addAnnotation(type: .arrow, attachmentId: shot.id, points: [normStart, normEnd])
                    }
                case .annotation(.freehand):
                    var pts = freehandPoints
                    if pts.last != normEnd { pts.append(normEnd) }
                    if pts.count >= 2 {
                        addAnnotation(type: .freehand, attachmentId: shot.id, points: pts)
                    }
                case .redact:
                    let corners = ReportGeometry.normalizedRectCorners(normStart, normEnd)
                    if abs(corners[1][0] - corners[0][0]) > 0.005 && abs(corners[1][1] - corners[0][1]) > 0.005 {
                        pushUndoSnapshot()
                        draft.redactions.append(ReportRedaction(
                            id: "red-\(UUID().uuidString.prefix(8).lowercased())",
                            attachmentId: shot.id,
                            minX: corners[0][0],
                            minY: corners[0][1],
                            maxX: corners[1][0],
                            maxY: corners[1][1]
                        ))
                        persistDraft()
                    }
                case .pan:
                    break
                }
            }
    }

    // MARK: - Правая панель «Репорт»

    private var rightPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader
            Divider().overlay(.white.opacity(0.08))

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        destinationSection
                        screenshotsSection
                        annotationsSection
                        descriptionSection
                        packageSummarySection
                    }
                    .padding(16)
                }
                .onChange(of: selectedAnnotationId) { _, newId in
                    if let newId {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            scrollProxy.scrollTo(newId, anchor: .center)
                        }
                    }
                }
            }

            Divider().overlay(.white.opacity(0.08))
            panelFooter
        }
        .background(Color(red: 0.10, green: 0.10, blue: 0.13))
        .overlay(alignment: .leading) {
            Rectangle().fill(.white.opacity(0.08)).frame(width: 1)
        }
    }

    private var panelHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Репорт")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(draft.route.isEmpty ? draft.sourceTargetId : draft.route)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.45))
                }
                Spacer()
                Button {
                    if persistDraft() { onClose() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Закрыть (черновик сохранится)")
            }

            HStack(spacing: 6) {
                DSChip("Тестовая доставка · локально", color: .orange, icon: "hammer.fill")
                if let parent = draft.parentReportId {
                    DSChip("Доработка · \(parent.prefix(6))", color: .blue)
                }
                Spacer()
                Button("О редакторе") {
                    service.switchToReportAboutEditor(draft: &draft)
                    localMessage = "Получатель: Репорты"
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
                .help("Сообщить об ошибке самого редактора (без рекурсивного открытия)")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("КУДА")
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(.white.opacity(0.45))

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(activeTarget.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(activeTarget.targetId)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(accentBlue.opacity(0.22))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(accentBlue.opacity(0.85), lineWidth: 1.2)
                )

                Button {
                    showDestinationPicker.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11.5))
                        Text("Другое…")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(.white.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(.white.opacity(0.1), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .popover(isPresented: $showDestinationPicker, arrowEdge: .bottom) {
                    destinationPickerPopover
                }
            }
        }
    }

    private var destinationPickerPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Поиск направления…", text: $destinationQuery)
                .textFieldStyle(.roundedBorder)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(ReportRegistry.search(destinationQuery)) { item in
                        Button {
                            service.reassignDestination(draft: &draft, to: item)
                            showDestinationPicker = false
                            destinationQuery = ""
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: item.icon)
                                    .frame(width: 18)
                                    .foregroundStyle(.white.opacity(0.75))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title).font(.system(size: 12.5, weight: .medium))
                                    Text(item.targetId).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if item.targetId == draft.targetId {
                                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 240)
        }
        .padding(12)
        .frame(width: 260)
    }

    private var screenshotsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("СНИМКИ · \(draft.screenshots.count)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
                Button("добавить") { importImageFile() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(accentBlue)
                if !draft.screenshots.isEmpty {
                    Text("·").foregroundStyle(.white.opacity(0.25))
                    Button("начать заново") { resetAnnotationsAndShots() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(draft.screenshots.enumerated()), id: \.element.id) { idx, shot in
                        let isSelected = shot.id == activeScreenshot?.id
                        ZStack(alignment: .topTrailing) {
                            ZStack(alignment: .bottomLeading) {
                                if let img = service.screenshotImage(for: shot) {
                                    Image(nsImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 82, height: 52)
                                        .clipped()
                                } else {
                                    Rectangle()
                                        .fill(.white.opacity(0.08))
                                        .frame(width: 82, height: 52)
                                }
                                Text("\(idx + 1)")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.75)))
                                    .padding(4)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(isSelected ? accentBlue : .white.opacity(0.14), lineWidth: isSelected ? 2 : 1)
                            )
                            .onTapGesture {
                                selectedScreenshotId = shot.id
                                zoom = 1.0
                                pan = .zero
                            }

                            Button {
                                removeScreenshot(shot)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 16, height: 16)
                                    .background(Circle().fill(.black.opacity(0.8)))
                            }
                            .buttonStyle(.plain)
                            .offset(x: 4, y: -4)
                            .help("Удалить снимок вместе с пометками (можно отменить)")
                        }
                        .padding(.top, 4)
                        .padding(.trailing, 4)
                    }
                }
            }
        }
    }

    private var annotationsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ПОМЕТКИ · \(draft.annotations.count)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
                Text("КЛИК ПО СНИМКУ")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.white.opacity(0.35))
            }

            if draft.annotations.isEmpty {
                Text("Кликните по снимку, чтобы поставить номерную точку, или протяните рамку/стрелку.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.04)))
            } else {
                VStack(spacing: 6) {
                    ForEach($draft.annotations) { $ann in
                        let isSelected = ann.id == selectedAnnotationId
                        HStack(alignment: .top, spacing: 10) {
                            ZStack {
                                Circle().fill(markerOrange).frame(width: 22, height: 22)
                                Text("\(ann.number)")
                                    .font(.system(size: 11.5, weight: .bold))
                                    .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.10))
                            }
                            .padding(.top, 2)

                            multilineInput(
                                text: Binding(get: { ann.comment }, set: { recordCommentEdit(id: ann.id, newValue: $0) }),
                                placeholder: "Комментарий к пометке…", height: 36
                            )
                            .focused($focusedAnnotationId, equals: ann.id)

                            Button {
                                removeAnnotation(ann)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.45))
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? .white.opacity(0.11) : .white.opacity(0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(isSelected ? accentBlue.opacity(0.8) : .white.opacity(0.07), lineWidth: 1)
                        )
                        .id(ann.id)
                        .onTapGesture {
                            selectedAnnotationId = ann.id
                            if selectedScreenshotId != ann.attachmentId {
                                selectedScreenshotId = ann.attachmentId
                                zoom = 1.0
                                pan = .zero
                            } else if zoom > 1.01, let shot = activeScreenshot {
                                centerCanvas(on: ann, shot: shot)
                            }
                            focusedAnnotationId = ann.id
                        }
                    }
                }
            }
        }
    }

    private func multilineInput(text: Binding<String>, placeholder: String, height: CGFloat) -> some View {
        TextEditor(text: text)
            .font(.system(size: 12.5))
            .foregroundStyle(.white.opacity(0.95))
            .scrollContentBackground(.hidden)
            .frame(height: height)
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 5)
                        .padding(.top, 3)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(placeholder)
    }

    private var descriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ЧТО НЕ ТАК")
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(.white.opacity(0.45))

            VStack(alignment: .leading, spacing: 6) {
                multilineInput(text: Binding(get: { draft.description }, set: { newValue in
                    guard draft.description != newValue else { return }
                    undoStack.recordText(ReportEditorSnapshot(from: draft), field: "description")
                    draft.description = newValue
                    service.scheduleDraftSave(draft)
                }), placeholder: "Опишите проблему или идею…", height: 65)

                HStack {
                    Button {
                        attachExtraFile()
                    } label: {
                        Image(systemName: "paperclip")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("Прикрепить PNG или текстовый файл")

                    Spacer()

                    Button {
                        NSApp.sendAction(Selector(("startDictation:")), to: nil, from: nil)
                    } label: {
                        Image(systemName: "mic")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("Системная диктовка macOS")
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 1))

            if !draft.extraFiles.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(draft.extraFiles) { file in
                        HStack(spacing: 6) {
                            Image(systemName: file.kind == .image ? "photo" : "doc")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.6))
                            Text(file.displayName)
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.45))
                            Button {
                                pushUndoSnapshot()
                                draft.extraFiles.removeAll { $0.id == file.id }
                                persistDraft()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7).fill(.white.opacity(0.05)))
                    }
                }
            }
        }
    }

    private var packageSummarySection: some View {
        DisclosureGroup(isExpanded: $showPackageDetails) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Приоритет").font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                    Spacer()
                    DSSegmented(ReportPriority.allCases, selection: $draft.priority) { $0.title }
                        .frame(width: 190)
                        .onChange(of: draft.priority) { _, _ in persistDraft() }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Диагностика (macOS, архитектура)")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("Без путей, буфера обмена, токенов и логов")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    Spacer()
                    DSToggle("Включить диагностику", isOn: $draft.includeDiagnostics)
                        .onChange(of: draft.includeDiagnostics) { _, _ in persistDraft() }
                }

                if !draft.redactions.isEmpty {
                    HStack {
                        Text("Скрытых областей: \(draft.redactions.count) (необратимо в передаче)")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Сбросить") {
                            pushUndoSnapshot()
                            draft.redactions.removeAll()
                            persistDraft()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                    }
                }

                if activeScreenshot != nil {
                    DSButton("Экспорт размеченного PNG…", icon: "square.and.arrow.up", style: .secondary, small: true) {
                        exportCurrentPNG()
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            Text(packageSummaryLabel)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.04)))
    }

    private var packageSummaryLabel: String {
        var parts: [String] = ["Снимков: \(draft.screenshots.count)"]
        if !draft.annotations.isEmpty { parts.append("пометок: \(draft.annotations.count)") }
        if !draft.extraFiles.isEmpty { parts.append("файлов: \(draft.extraFiles.count)") }
        if !draft.redactions.isEmpty { parts.append("скрыто: \(draft.redactions.count)") }
        parts.append(draft.includeDiagnostics ? "диагностика" : "без диагностики")
        return "Состав: " + parts.joined(separator: " · ")
    }

    /// Прокручивает (смещает) увеличенный холст так, чтобы выбранная пометка оказалась в центре области просмотра.
    private func centerCanvas(on ann: ReportAnnotation, shot: ReportScreenshot) {
        let imageSize = CGSize(width: shot.widthPx, height: shot.heightPx)
        let anchor = ReportGeometry.badgeAnchor(for: ann)
        let currentPt = ReportGeometry.normalizedToView(
            normalized: anchor,
            imageSize: imageSize,
            viewportSize: canvasViewportSize,
            zoom: zoom,
            pan: pan,
            padding: 40
        )
        let dx = canvasViewportSize.width / 2 - currentPt.x
        let dy = canvasViewportSize.height / 2 - currentPt.y
        withAnimation(.easeInOut(duration: 0.18)) {
            pan = CGSize(width: pan.width + dx, height: pan.height + dy)
        }
    }

    private var panelFooter: some View {
        VStack(spacing: 8) {
            Button {
                submitNow()
            } label: {
                HStack(spacing: 6) {
                    if service.isSubmitting {
                        ProgressView().controlSize(.small)
                    }
                    Text("В \(activeTarget.title)")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("⌘↩")
                        .font(.system(size: 12, weight: .medium))
                        .opacity(0.8)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(accentBlue))
            }
            .buttonStyle(.plain)
            .disabled(service.isSubmitting)

            HStack(spacing: 8) {
                Button {
                    if persistDraft() { localMessage = "Черновик сохранён" }
                } label: {
                    Text("Сохранить черновик")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(0.07)))
                }
                .buttonStyle(.plain)

                Button {
                    persistDraft()
                    service.openHistory(targetId: draft.targetId)
                } label: {
                    Text("История (\(service.totalHistoryCount))")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
    }

    // MARK: - Действия модели и Undo/Redo

    private func pushUndoSnapshot() {
        undoStack.record(ReportEditorSnapshot(from: draft))
    }

    private func performUndo() {
        guard let prev = undoStack.undo(current: ReportEditorSnapshot(from: draft)) else { return }
        prev.apply(to: &draft)
        if selectedScreenshotId == nil || !draft.screenshots.contains(where: { $0.id == selectedScreenshotId }) {
            selectedScreenshotId = draft.screenshots.first?.id
        }
        persistDraft()
    }

    private func performRedo() {
        guard let next = undoStack.redo(current: ReportEditorSnapshot(from: draft)) else { return }
        next.apply(to: &draft)
        if selectedScreenshotId == nil || !draft.screenshots.contains(where: { $0.id == selectedScreenshotId }) {
            selectedScreenshotId = draft.screenshots.first?.id
        }
        persistDraft()
    }

    private func addAnnotation(type: ReportAnnotationType, attachmentId: String, points: [[Double]]) {
        pushUndoSnapshot()
        let number = draft.allocateAnnotationNumber()
        let ann = ReportAnnotation(
            id: "a\(number)-\(UUID().uuidString.prefix(6).lowercased())",
            number: number,
            type: type,
            attachmentId: attachmentId,
            points: points,
            comment: ""
        )
        draft.annotations.append(ann)
        selectedAnnotationId = ann.id
        focusedAnnotationId = ann.id
        persistDraft()
    }

    private func removeAnnotation(_ ann: ReportAnnotation) {
        pushUndoSnapshot()
        draft.annotations.removeAll { $0.id == ann.id }
        if selectedAnnotationId == ann.id { selectedAnnotationId = nil }
        persistDraft()
    }

    private func removeScreenshot(_ shot: ReportScreenshot) {
        pushUndoSnapshot()
        draft.screenshots.removeAll { $0.id == shot.id }
        draft.annotations.removeAll { $0.attachmentId == shot.id }
        draft.redactions.removeAll { $0.attachmentId == shot.id }
        if selectedScreenshotId == shot.id {
            selectedScreenshotId = draft.screenshots.first?.id
        }
        persistDraft()
    }

    private func resetAnnotationsAndShots() {
        pushUndoSnapshot()
        draft.screenshots.removeAll()
        draft.annotations.removeAll()
        draft.redactions.removeAll()
        selectedScreenshotId = nil
        selectedAnnotationId = nil
        zoom = 1
        pan = .zero
        persistDraft()
    }

    private func recordCommentEdit(id: String, newValue: String) {
        guard let index = draft.annotations.firstIndex(where: { $0.id == id }),
              draft.annotations[index].comment != newValue else { return }
        undoStack.recordText(ReportEditorSnapshot(from: draft), field: "annotation/\(id)")
        draft.annotations[index].comment = newValue
        service.scheduleDraftSave(draft)
    }

    @discardableResult
    private func persistDraft() -> Bool {
        service.updateDraft(draft)
    }

    func submitNow() {
        guard service.isEditorPresented, service.activeDraft?.draftId == draft.draftId else { return }
        do {
            _ = try service.submitDraft(draft)
            onClose()
        } catch {
            localMessage = error.localizedDescription
        }
    }

    private func recaptureWindow() {
        guard let captured = onRecapture?() else {
            localMessage = "Не удалось снять окно"
            return
        }
        do {
            pushUndoSnapshot()
            let shot = try service.addScreenshot(to: &draft, imageData: captured.pngData, backingScale: captured.backingScale)
            selectedScreenshotId = shot.id
            localMessage = "Снимок добавлен"
        } catch {
            localMessage = error.localizedDescription
        }
    }

    private func importImageFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try readImport(url)
            pushUndoSnapshot()
            let shot = try service.addScreenshot(to: &draft, imageData: data, displayName: url.lastPathComponent, backingScale: 1.0)
            selectedScreenshotId = shot.id
            localMessage = "Добавлен снимок: \(url.lastPathComponent)"
        } catch {
            localMessage = error.localizedDescription
        }
    }

    private func attachExtraFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try readImport(url)
            pushUndoSnapshot()
            _ = try service.addAttachmentFile(to: &draft, data: data, proposedName: url.lastPathComponent)
            localMessage = "Прикреплён файл: \(url.lastPathComponent)"
        } catch {
            localMessage = error.localizedDescription
        }
    }

    private func readImport(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= service.mockAPI.capabilities.maxFileBytes else {
            throw ReportAPIError.localValidation("Выбери обычный файл в пределах 8 МиБ")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: service.mockAPI.capabilities.maxFileBytes + 1) ?? Data()
        guard data.count == size else { throw ReportAPIError.localValidation("Размер файла изменился при чтении") }
        return data
    }

    private func exportCurrentPNG() {
        guard let shot = activeScreenshot else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "report-\(draft.targetId)-\(shot.id).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let png = try service.exportAnnotatedPNG(for: draft, screenshotId: shot.id)
            try png.write(to: url, options: .atomic)
            localMessage = "PNG сохранён: \(url.lastPathComponent)"
        } catch {
            localMessage = error.localizedDescription
        }
    }
}

/// Векторная форма стрелки для холста SwiftUI.
private struct ArrowShape: Shape {
    let start: CGPoint
    let end: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        let angle = atan2(end.y - start.y, end.x - start.x)
        let head: CGFloat = 14
        let spread: CGFloat = .pi / 6
        let p1 = CGPoint(x: end.x - head * cos(angle - spread), y: end.y - head * sin(angle - spread))
        let p2 = CGPoint(x: end.x - head * cos(angle + spread), y: end.y - head * sin(angle + spread))
        path.move(to: p1)
        path.addLine(to: end)
        path.addLine(to: p2)
        return path
    }
}
