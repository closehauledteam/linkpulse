import SwiftUI
import AppKit

struct IncidentBanner: View {
    @ObservedObject var engine: FailoverEngine
    let confirmed: Bool
    let l: L10n
    @State private var preview = false

    var body: some View {
        HStack {
            Text(confirmed ? l.t("LinkPulse crashed", "Сбой LinkPulse") :
                l.t("Previous session ended unexpectedly", "В прошлый раз приложение закрылось неожиданно"))
            Spacer()
            Button(l.t("Review report", "Просмотреть отчёт")) { preview = true }
            Button { engine.previousCrash = nil } label: { Image(systemName: "xmark") }
        }.controlSize(.small).font(.caption)
            .sheet(isPresented: $preview) { ReportPreview(l: l, full: false) }
    }
}

struct DiagnosticSettings: View {
    @ObservedObject var engine: FailoverEngine
    let l: L10n
    @State private var preview = false
    @State private var logs = false
    @State private var clearLogs = false
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l.t("Diagnostics", "Диагностика")).font(.headline)
            Toggle(l.t("Save 24 hours of charts locally", "Хранить графики за сутки на Mac"), isOn: $engine.settings.saveHistory)
            Text(l.t("Turning this off clears saved history. Reports open for review before sending.",
                     "При отключении история удалится. Перед отправкой можно проверить отчёт."))
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(l.routeDiagToggle, isOn: $engine.settings.enableRouteDiagnostics)
            Text(l.routeDiagToggleDesc)
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(l.t("View logs", "Открыть журнал")) { logs = true; preview = true }
                Button(l.t("Report a bug", "Сообщить об ошибке")) { logs = false; preview = true }
            }
            HStack {
                Button(l.t("Clear history", "Очистить историю")) { clearLogs = false; confirm = true }
                Button(l.t("Clear logs", "Очистить журнал")) { clearLogs = true; confirm = true }
            }
        }.font(.caption).controlSize(.small).padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05)).cornerRadius(10)
            .sheet(isPresented: $preview) { ReportPreview(l: l, full: logs) }
            .alert(isPresented: $confirm) {
                Alert(title: Text(clearLogs ? l.t("Clear logs?", "Очистить журнал?") : l.t("Clear history?", "Очистить историю?")),
                      primaryButton: .destructive(Text(l.t("Clear", "Очистить"))) {
                          if clearLogs { Diagnostics.shared.clear() } else { engine.clearHistory() }
                      }, secondaryButton: .cancel())
            }
    }
}

private struct ReportPreview: View {
    let l: L10n
    let full: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var report = ""
    @State private var error = ""
    private let destination = "d.v.barannik@gmail.com"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(full ? l.t("Event log", "Журнал событий") : l.t("Review report", "Просмотреть отчёт")).font(.headline)
            if !full { Text(destination).foregroundColor(.secondary) }
            TextEditor(text: $report).font(.system(size: 11, design: .monospaced))
            if !error.isEmpty { Text(error).foregroundColor(.orange) }
            HStack {
                Button(l.t("Close", "Закрыть")) { dismiss() }
                Spacer()
                Button(l.t("Export", "Экспорт")) {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "LinkPulse.txt"
                    if panel.runModal() == .OK, let url = panel.url {
                        do { try report.write(to: url, atomically: true, encoding: .utf8) }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(report.isEmpty)
                if !full {
                    Button(l.t("Open email draft", "Создать письмо")) {
                        guard let mail = NSSharingService(named: .composeEmail), mail.canPerform(withItems: [report]) else {
                            error = l.t("Mail unavailable. Export the report.", "Почта недоступна. Экспортируйте отчёт.")
                            return
                        }
                        mail.recipients = [destination]
                        mail.subject = "LinkPulse diagnostic report"
                        mail.perform(withItems: [report])
                    }.disabled(report.isEmpty)
                }
            }
        }.padding(14).frame(width: 395, height: 450)
            .task { report = await Diagnostics.shared.report(full: full) }
    }
}
