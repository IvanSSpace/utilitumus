import SwiftUI

/// Локальный экран «Репорты»: черновики, исходящие записи и история с явной отметкой тестовой доставки.
struct ReportsHistoryView: View {
    @ObservedObject var service: ReportService
    var onNewReport: () -> Void
    var onClose: (() -> Void)?

    @State private var intakeOnly = false
    private let canReview = ReportOwner.privateKey != nil

    @State private var selectedTargetFilter: String? = nil

    private var filteredHistory: [ReportHistoryEntry] {
        service.visibleHistory.filter {
            (!intakeOnly || $0.status == "intake") && (selectedTargetFilter == nil || $0.targetId == selectedTargetFilter)
        }
    }

    private var filteredDrafts: [ReportDraft] {
        service.drafts.filter { selectedTargetFilter == nil || $0.targetId == selectedTargetFilter }
    }

    private var availableFilterTargets: [ReportTarget] {
        let ids = Set(service.visibleHistory.map(\.targetId) + service.drafts.map(\.targetId))
        return ReportRegistry.allTargets.filter { ids.contains($0.targetId) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Репорты")
                            .font(.system(size: 18, weight: .semibold))
                        DSChip("Тестовая доставка · локальный имитатор", color: .orange, icon: "hammer.fill")
                    }
                    Text(syncSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                }
                Spacer()
                if service.pendingOutboxCount > 0 {
                    DSButton("Повторить отправку (\(service.pendingOutboxCount))", icon: "arrow.clockwise", style: .secondary, small: true) {
                        service.retryPendingOutbox()
                    }
                }
                DSButton("Новый репорт", icon: "plus", style: .primary, small: true, action: onNewReport)
                if let onClose {
                    DSButton("Готово", style: .plain, small: true, action: onClose)
                }
            }
            .padding(18)

            Divider().overlay(.white.opacity(0.08))

            if !availableFilterTargets.isEmpty {
                Toggle("Приёмка · только неподтверждённые репорты", isOn: $intakeOnly)
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        filterChip(title: "Все (\(service.totalHistoryCount))", targetId: nil)
                        ForEach(availableFilterTargets) { target in
                            let count = service.visibleHistory.filter { $0.targetId == target.targetId }.count
                            filterChip(title: "\(target.title) (\(count))", targetId: target.targetId)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                }
                Divider().overlay(.white.opacity(0.06))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !intakeOnly && !filteredDrafts.isEmpty {
                        DSSection("Черновики", trailing: "\(filteredDrafts.count)") {
                            ForEach(filteredDrafts) { draft in
                                let target = ReportRegistry.target(id: draft.targetId)
                                DSRow(
                                    icon: target?.icon ?? "doc.text",
                                    title: draft.title.isEmpty ? (draft.description.isEmpty ? "Черновик · \(target?.title ?? draft.targetId)" : String(draft.description.prefix(60))) : draft.title,
                                    subtitle: "\(target?.title ?? draft.targetId) · снимков: \(draft.screenshots.count), пометок: \(draft.annotations.count)"
                                ) {
                                    HStack(spacing: 8) {
                                        DSButton("Открыть", style: .primary, small: true) {
                                            service.openExistingDraft(draft)
                                            onClose?()
                                        }
                                        DSButton("Удалить", style: .plain, small: true) {
                                            service.deleteDraft(draft)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    DSSection(intakeOnly ? "Приёмка" : "История и исходящие записи", trailing: "\(filteredHistory.count)") {
                        if filteredHistory.isEmpty {
                            DSRow(
                                icon: "tray",
                                title: "Пока нет отправленных репортов",
                                subtitle: "Нажмите «Репорт» или ⌃↩ / ⌘↩ на любом экране, чтобы сделать снимок и разметить проблему."
                            )
                        } else {
                            ForEach(filteredHistory) { item in
                                let target = ReportRegistry.target(id: item.targetId)
                                DSRow(
                                    icon: target?.icon ?? "exclamationmark.bubble",
                                    title: item.title,
                                    subtitle: historySubtitle(item, target: target)
                                ) {
                                    HStack(spacing: 6) {
                                        if item.isMockDelivery {
                                            DSChip("Имитатор", color: .orange)
                                        }
                                        DSChip(item.statusLabel, color: statusColor(item))
                                        if canReview && item.status == "intake" {
                                            DSButton("Принять", style: .primary, small: true) {
                                                service.acceptFromIntake(item)
                                            }
                                        }
                                        if item.localState == .pending || item.localState == .delivering {
                                            DSButton("Повторить", icon: "arrow.clockwise", style: .secondary, small: true) {
                                                _ = service.deliverOutbox(reportId: item.reportId)
                                            }
                                        }
                                        if item.localState == .delivered, item.status != "intake",
                                           let details = ReportDetails.url(path: item.detailsPath, reportId: item.reportId) {
                                            if item.isMockDelivery {
                                                DSButton("Копировать ссылку", icon: "link", style: .plain, small: true) {
                                                    NSPasteboard.general.clearContents()
                                                    NSPasteboard.general.setString(details.absoluteString, forType: .string)
                                                }
                                                .help("Тестовая запись. В Hub Desk её нет")
                                            } else {
                                                Link("Детали", destination: details)
                                            }
                                        }
                                        if item.localState == .delivered && item.allowedActions.contains("follow_up") {
                                            DSButton("Доработка", icon: "arrow.turn.up.right", style: .plain, small: true) {
                                                service.isHistoryPresented = false
                                                DispatchQueue.main.async {
                                                    _ = service.openFollowUpDraft(from: item)
                                                }
                                            }
                                            .help("Создать новый репорт-доработку со ссылкой parentReportId")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(18)
            }
        }
        .frame(minWidth: 680, minHeight: 460)
        .onAppear {
            selectedTargetFilter = service.historyFilterTargetId
            service.syncChanges()
        }
        .onChange(of: service.historyFilterTargetId) { _, newValue in
            selectedTargetFilter = newValue
        }
    }

    private func filterChip(title: String, targetId: String?) -> some View {
        let selected = selectedTargetFilter == targetId
        return Button {
            selectedTargetFilter = targetId
            service.historyFilterTargetId = targetId
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(selected ? .white : .white.opacity(0.65))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(selected ? Color.accentColor.opacity(0.85) : .white.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private var syncSubtitle: String {
        if let error = service.lastError { return error }
        if let last = service.lastSyncAt {
            return "Только локально, без сети · последняя сверка: \(last)"
        }
        return "Только локально, без сетевой отправки и изменений Hub Desk"
    }

    private func historySubtitle(_ item: ReportHistoryEntry, target: ReportTarget?) -> String {
        var parts: [String] = [target?.title ?? item.targetId]
        if item.status == "intake" { parts.append("Автор не подтверждён · только на этом Mac") }
        if let id = item.taskBotId { parts.append(item.isMockDelivery ? "тестовая карточка #\(id)" : "карточка #\(id)") }
        if let pos = item.position { parts.append("очередь: \(pos)") }
        parts.append("rev \(item.revision)")
        parts.append("ID \(item.reportId.prefix(8))")
        return parts.joined(separator: " · ")
    }

    private func statusColor(_ item: ReportHistoryEntry) -> Color {
        switch item.localState {
        case .pending, .delivering: return .orange
        case .conflict, .failed: return .red
        case .delivered:
            switch item.status {
            case "published": return .green
            case "queued", "running": return .blue
            case "blocked", "failed": return .red
            default: return .secondary
            }
        }
    }
}
