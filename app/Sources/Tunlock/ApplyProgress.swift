import AppKit
import SwiftUI

/// The checklist while install.sh --verify checks the exit, with the current
/// step's cause and how long Tunlock still waits before it goes back (#22).
struct ApplyProgressView: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        let p = model.applyProgress
        VStack(alignment: .leading, spacing: 4) {
            if p["phase"] == "restoring" {
                Label(L("The new settings did not work. Going back to the last verified settings…",
                        "Новые настройки не заработали. Возвращаю последние подтверждённые…"),
                      systemImage: "arrow.uturn.backward.circle.fill")
                    .foregroundStyle(.orange)
            }
            ForEach(applySteps(state: model.state, progress: p), id: \.title) { step in
                HStack(spacing: 6) {
                    switch step.status {
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .current: ProgressView().controlSize(.small)
                    case .pending: Image(systemName: "circle").foregroundStyle(.secondary)
                    }
                    Text(step.title).foregroundStyle(step.status == .pending ? .secondary : .primary)
                }
                if step.status == .current, let note = note(p) {
                    Text(note).font(.caption).foregroundStyle(.secondary).padding(.leading, 22)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The guard's cause once it runs the new settings, and the time left.
    private func note(_ p: [String: String]) -> String? {
        guard let since = TimeInterval(p["since"] ?? ""), let deadline = TimeInterval(p["deadline"] ?? "") else { return nil }
        var parts: [String] = []
        if (TimeInterval(model.state["updated"] ?? "") ?? 0) >= since, model.reason != "ok" { parts.append(model.closeReason()) }
        let left = Int(max(0, deadline - Date().timeIntervalSince1970))
        if p["phase"] == "restoring" {
            parts.append(L("Up to \(left) s more.", "Ещё до \(left) с."))
        } else if p["fallback"] == "1" {
            parts.append(L("Up to \(left) s more, then Tunlock goes back to the last verified settings.",
                           "Ещё до \(left) с, затем Tunlock вернёт последние подтверждённые настройки."))
        } else {
            parts.append(L("Up to \(left) s more. There are no earlier verified settings to go back to.",
                           "Ещё до \(left) с. Более ранних подтверждённых настроек для возврата нет."))
        }
        return parts.joined(separator: " ")
    }
}

/// A failed apply: what happened, why, what is in force, what to do, and the
/// installer's own words behind a disclosure.
struct ApplyReportView: View {
    let report: ApplyReport
    let fix: () -> Void
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(report.title, systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            ForEach([report.reason, report.now, report.hint].filter { !$0.isEmpty }, id: \.self) {
                Text($0).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if !report.details.isEmpty {
                DisclosureGroup(L("Details", "Подробности")) {
                    Text(report.details).font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
            }
            HStack {
                Button(L("Copy details", "Скопировать подробности")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report.text, forType: .string)
                }
                Spacer()
                Button(L("Try again", "Попробовать снова"), action: retry)
                Button(L("Fix settings", "Исправить настройки"), action: fix).keyboardShortcut(.defaultAction)
            }
        }
    }
}
