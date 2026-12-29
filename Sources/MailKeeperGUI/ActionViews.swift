import MailKeeperKit
import SwiftUI

/// The plan before anything happens (ADR-0006): what would run, what is skipped and why,
/// examples — then the user's go.
struct PlanSheet: View {
    let model: AppModel
    let plan: PlannedAction
    @State private var graceDays: Int
    @State private var destination: RestoreOptions.Destination
    @State private var keepDate: Bool
    /// "Kein Spam" (6.8): each mail back where it lay, or all to one folder.
    @State private var rescueDestination = RescueDestination.origin
    @State private var rescueFolders: [String] = []
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, plan: PlannedAction) {
        self.model = model
        self.plan = plan
        _graceDays = State(initialValue: plan.job.graceDays ?? 30)
        let restore = plan.job.restore ?? RestoreOptions()
        _destination = State(initialValue: restore.destination)
        _keepDate = State(initialValue: restore.keepDate)
    }

    /// Options can change only while planning from a selection (not on resume or retry).
    private var replannable: Bool { !plan.stored && plan.filter.ids != [] }

    private var job: ActionJob { plan.job }
    private var runs: Int { job.open.count }
    /// "Komplett entfernen": the mails the archive half would take — those with no server copy
    /// the server half skips (it may still fail on one; the writer then leaves it).
    private var archiveRuns: Int {
        guard let followUp = plan.followUp else { return 0 }
        let staying = Set(job.items.filter { $0.state == .skipped }.flatMap(ActionJob.mailKeys))
        return followUp.open.filter { !ActionJob.mailKeys($0).contains(where: staying.contains) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(plan.removesEverywhere ? AppModel.removalTitle : AppModel.actionTitle(job.kind)).font(.title3.weight(.semibold))
                Text(DisplayText.safe(job.title)).foregroundStyle(.secondary).lineLimit(2)
            }
            Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow {
                    Text(job.kind == .serverDelete ? "In den Papierkorb des Servers"
                         : job.kind == .restore ? "Auf den Server zurück"
                         : job.kind == .moveToInbox ? "Aus dem Spam-Ordner zurück"
                         : job.kind == .moveToJunk ? "In den Spam-Ordner des Servers"
                         : job.kind == .moveToFolder ? "Auf dem Server in einen anderen Ordner" : "In den Papierkorb des Archivs")
                    Text("\(runs.formatted()) Mails · \(job.openBytes.formatted(.byteCount(style: .file)))").fontWeight(.semibold)
                }
                if job.kind == .serverDelete || job.kind == .moveToInbox || job.kind == .moveToJunk || job.kind == .moveToFolder {
                    ForEach(plan.summary.perAccount.sorted { $0.key < $1.key }, id: \.key) { account, count in
                        GridRow {
                            Text(job.kind == .moveToInbox || job.kind == .moveToFolder ? "Nach \(DisplayText.safe(account))" : "Konto \(account)")
                                .foregroundStyle(.secondary)
                            Text(count.formatted())
                        }
                    }
                    if job.kind == .moveToInbox {
                        GridRow {
                            Text("Ziel").foregroundStyle(.secondary)
                            Picker("", selection: Binding(get: { rescueDestination }, set: { rescueDestination = $0; model.retarget($0) })) {
                                Text("Wo sie vorher lagen (sonst Posteingang)").tag(RescueDestination.origin)
                                ForEach(rescueFolders, id: \.self) { name in
                                    Text(name.uppercased() == "INBOX" ? String(localized: "Alle in den Posteingang") : String(localized: "Alle nach „\(DisplayText.safe(name))“"))
                                        .tag(RescueDestination.folder(name))
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    if plan.summary.archiveOnly > 0 {
                        GridRow {
                            Text(plan.removesEverywhere ? "Nur im Archiv (gehen gleich mit)" : "Nur im Archiv (nichts zu tun)").foregroundStyle(.secondary)
                            Text(plan.summary.archiveOnly.formatted())
                        }
                    }
                } else if job.kind == .restore {
                    ForEach(plan.summary.perAccount.sorted { $0.key < $1.key }, id: \.key) { target, count in
                        GridRow {
                            Text("Nach \(DisplayText.safe(target))").foregroundStyle(.secondary).lineLimit(1)
                            Text(count.formatted())
                        }
                    }
                } else if plan.summary.messages - plan.summary.archiveOnly > 0 {
                    GridRow {
                        Text("Davon noch auf einem Server").foregroundStyle(.secondary)
                        Text((plan.summary.messages - plan.summary.archiveOnly).formatted())
                    }
                }
                ForEach(job.reasons, id: \.reason) { reason, count in
                    GridRow {
                        Text("Übersprungen: \(reason)").foregroundStyle(.orange)
                        Text(count.formatted())
                    }
                }
                if plan.removesEverywhere {  // the second half under the first, after what the server keeps
                    GridRow {
                        Text("Danach in den Papierkorb des Archivs")
                        Text("bis zu \(archiveRuns.formatted()) Mails").fontWeight(.semibold)
                    }
                    .padding(.top, 8)  // a Divider across the grid made the reason above truncate instead of wrap
                    .help("Alle ausgewählten Mails, die danach auf keinem Server mehr liegen – auch die, die schon nur im Archiv waren")
                }
            }
            .font(.callout)

            if job.kind == .serverDelete, replannable {
                VStack(alignment: .leading, spacing: 4) {
                    Stepper(value: $graceDays, in: 0...3650) {
                        Text(graceDays == 1 ? "Schonfrist: 1 Tag ab Eingang auf dem Server"
                                            : "Schonfrist: \(graceDays) Tage ab Eingang auf dem Server")
                    }
                    .onChange(of: graceDays) { model.replan(plan, graceDays: graceDays) }
                    .help("Schützt neue Mails und andere Programme, die das Postfach lesen (z. B. Paperless).")
                    if graceDays < 7 {
                        Label("Auch ganz neue Mails – Paperless und andere Programme haben sie vielleicht noch nicht abgeholt.",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                    if job.reasons.contains(where: { $0.reason == ArchiveReader.graceReason(job.graceDays ?? graceDays) }) {
                        Text("Gezählt wird ab dem Eingang auf dem Server, nicht ab dem Datum der Mail. Eine alte Mail, die erst kürzlich hochgeladen wurde (Umzug, Import), ist dort neu.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if job.kind == .restore, replannable {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Wohin", selection: $destination) {
                        Text("Wo sie zuletzt lagen").tag(RestoreOptions.Destination.original)
                        ForEach(model.restoreTargets, id: \.account) { target in
                            Section(DisplayText.safe(target.account)) {
                                ForEach(target.mailboxes, id: \.self) { box in
                                    Text(verbatim: DisplayText.safe(box))
                                        .tag(RestoreOptions.Destination.mailbox(account: target.account, mailbox: box))
                                }
                            }
                        }
                    }
                    .fixedSize()
                    Toggle("Ursprüngliches Eingangsdatum behalten", isOn: $keepDate)
                        .help("Aus: Die Mail gilt auf dem Server als heute eingegangen. Proton nimmt immer das Datum aus der Mail.")
                }
                .onChange(of: destination) { model.replan(plan, restore: RestoreOptions(destination: destination, keepDate: keepDate)) }
                .onChange(of: keepDate) { model.replan(plan, restore: RestoreOptions(destination: destination, keepDate: keepDate)) }
            }

            if !plan.examples.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Beispiele").font(.caption).foregroundStyle(.secondary)
                    ForEach(plan.examples) { m in
                        HStack(spacing: 8) {
                            Text(m.date.map { $0.formatted(date: .numeric, time: .omitted) } ?? "—")
                                .monospacedDigit().foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
                            Text(DisplayText.safe(m.fromDisplay)).lineLimit(1).frame(width: 140, alignment: .leading)
                            Text(DisplayText.safe(m.subject ?? "")).lineLimit(1)
                        }
                        .font(.callout)
                    }
                }
            }

            HStack {
                if plan.stored {
                    Button("Verwerfen") { model.discard(job); dismiss() }
                        .help("Den unterbrochenen Auftrag nicht fortsetzen")
                }
                if job.kind == .archiveDelete, !plan.stored, plan.filter.ids != [],
                   job.reasons.contains(where: { $0.reason == ArchiveReader.stillOnServer }) {
                    Button("Auch auf dem Server löschen …") {
                        model.planRemoval(filter: plan.filter, title: job.title)
                    }
                    .help("Komplett entfernen: erst vom Server, dann in den Papierkorb des Archivs – im Papierkorb liegt nur, was auf keinem Server mehr ist")
                }
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(runs + archiveRuns == 0 ? "Nichts zu tun" : job.kind == .restore ? "Zurückspielen" : "Ausführen",
                       role: job.kind == .restore ? nil : .destructive) { model.execute(plan) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(runs + archiveRuns == 0 || model.actionRunning || model.syncRunning || model.importRunning)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { if job.kind == .moveToInbox { rescueFolders = model.rescueFolders(plan) } }  // once, not per render
    }

    private var explanation: String {
        if plan.removesEverywhere {
            return String(localized: "Erst wandern die Mails in den Papierkorb ihres Servers – mit denselben Prüfungen wie beim Löschen auf dem Server –, danach in den Papierkorb des Archivs. \(TrashPeriod.stay(model.trashDays)); bis dahin lassen sie sich wiederherstellen. Was der Server nicht hergibt (Schonfrist, markiert, nicht erreichbar), bleibt auf dem Server und im Archiv.")
        }
        return switch job.kind {
        case .serverDelete:
            String(localized: "Die Mails wandern in den Papierkorb ihres Servers; das Archiv behält sie. Unmittelbar vorher prüft MailKeeper jede einzelne: Archivkopie intakt, noch dieselbe Mail, nicht inzwischen markiert.")
        case .archiveDelete:
            String(localized: "Die Mails wandern in den Papierkorb des Archivs. \(TrashPeriod.stay(model.trashDays)); bis dahin lassen sie sich wiederherstellen. Was noch auf einem Server liegt, bleibt dort — nach dem endgültigen Löschen holt MailKeeper es nicht wieder.")
        case .restore:
            String(localized: "MailKeeper lädt die Mails aus dem Archiv wieder auf den Server – mit ihrem Status (gelesen, beantwortet, markiert), bei Gmail mit den Labels. Vorher sucht es jede im Zielordner: Was dort schon liegt, kommt nicht doppelt. Danach holt es sie zur Kontrolle zurück. Ordner legt MailKeeper nicht an.")
                + (protonInvolved ? " " + String(localized: "Proton braucht etwa 1,5 Sekunden je Mail und nimmt das Datum aus der Mail.") : "")
        case .moveToInbox:
            String(localized: "Die Mails wandern auf dem Server aus dem Spam-Ordner dorthin zurück, wo sie vorher lagen – sonst in den Posteingang –, das Archiv merkt sich den neuen Ort und deine Entscheidung „Kein Spam“. Vorher prüft MailKeeper jede einzelne: noch dieselbe Mail im Spam-Ordner. Der Spam-Filter deines Servers lernt dabei meist mit (z. B. rspamd bei mailcow): Eine Mail, die den Spam-Ordner verlässt, gilt ihm als erwünscht – deshalb nur echte Mails zurückholen.")
        case .moveToJunk:
            String(localized: "Die Mails wandern auf dem Server in den Spam-Ordner ihres Kontos, das Archiv behält sie und merkt sich deine Entscheidung „Spam“. Vorher prüft MailKeeper jede einzelne: noch dieselbe Mail am selben Ort. Aus Gesendet, Entwürfen und dem Papierkorb verschiebt es nichts.")
        case .moveToFolder:
            String(localized: "Die Mails wandern auf dem Server in den gewählten Ordner, das Archiv merkt sich den neuen Ort. Vorher prüft MailKeeper jede einzelne: noch dieselbe Mail am selben Ort. Aus dem Papierkorb, Gesendet und Entwürfen verschiebt es nichts, Ordner legt es nicht an.")
        case .export, .unsubscribe:
            ""
        }
    }

    private var protonInvolved: Bool {
        job.open.contains { $0.target.map { model.accountKind($0.account) == .protonBridge } ?? false }
    }
}

/// After a job: what got done, what failed and why; failed items can go again.
struct ResultSheet: View {
    let model: AppModel
    let job: ActionJob
    /// "Komplett entfernen": the archive half, after the server half (`job`).
    var followUp: ActionJob?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(followUp != nil ? AppModel.removalTitle : AppModel.actionTitle(job.kind)): fertig").font(.title3.weight(.semibold))
            Text(DisplayText.safe(job.title)).foregroundStyle(.secondary).lineLimit(2)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow { Text(followUp != nil ? "In den Papierkorb des Servers" : "Erledigt"); Text(job.count(.done).formatted()).fontWeight(.semibold) }
                if job.count(.failed) > 0 { GridRow { Text("Fehlgeschlagen").foregroundStyle(.red); Text(job.count(.failed).formatted()) } }
                if job.count(.skipped) > 0 { GridRow { Text("Übersprungen").foregroundStyle(.orange); Text(job.count(.skipped).formatted()) } }
                if !job.open.isEmpty { GridRow { Text("Offen").foregroundStyle(.secondary); Text(job.open.count.formatted()) } }
                if let followUp {
                    Divider().gridCellColumns(2)
                    GridRow { Text("In den Papierkorb des Archivs"); Text(followUp.count(.done).formatted()).fontWeight(.semibold) }
                    if followUp.count(.skipped) > 0 {
                        GridRow { Text("Bleibt, liegt noch auf einem Server").foregroundStyle(.orange); Text(followUp.count(.skipped).formatted()) }
                    }
                    if followUp.count(.failed) > 0 {
                        GridRow { Text("Fehlgeschlagen").foregroundStyle(.red); Text(followUp.count(.failed).formatted()) }
                    }
                }
            }
            .font(.callout)
            if !job.reasons.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Gründe").font(.caption).foregroundStyle(.secondary)
                    ForEach(job.reasons, id: \.reason) { reason, count in
                        Text("\(count.formatted()) × \(DisplayText.safe(reason))").font(.callout)
                    }
                }
            }
            if !job.notes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Hinweise zu Erledigten").font(.caption).foregroundStyle(.secondary)
                    ForEach(job.notes, id: \.reason) { reason, count in
                        Text("\(count.formatted()) × \(DisplayText.safe(reason))").font(.callout)
                    }
                }
            }
            Text("Jede Aktion steht im Prüfprotokoll (\(DisplayPath.tilde(AuditLog.defaultURL.path))).")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                if job.count(.failed) > 0 {
                    Button("Fehlgeschlagene erneut versuchen …") { model.retryFailed(job, followUp: followUp) }
                }
                Button("Schließen") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// Format choice before the destination panel.
struct ExportSheet: View {
    let model: AppModel
    let request: ExportRequest
    @State private var format: ExportFormat = .eml
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Exportieren").font(.title3.weight(.semibold))
                Text(DisplayText.safe(request.title)).foregroundStyle(.secondary).lineLimit(2)
            }
            Text("\(request.count.formatted()) Mails · \(request.bytes.formatted(.byteCount(style: .file)))").font(.callout)
            Picker("Format", selection: $format) {
                Text("Einzelne .eml-Dateien").tag(ExportFormat.eml)
                Text("Eine mbox-Datei").tag(ExportFormat.mbox)
            }
            .pickerStyle(.radioGroup)
            Text(format == .eml
                 ? "Je Mail eine Datei mit genau den archivierten Bytes, benannt nach Datum und Betreff. Öffnet in Apple Mail und lässt sich in jedes Mailprogramm ziehen."
                 : "Alle Mails in einer Datei (mboxrd) – zum Import in Apple Mail (Ablage › Postfächer importieren), Thunderbird oder wieder in MailKeeper.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Jede Archivkopie wird vorher geprüft; beschädigte werden nicht geschrieben, sondern gemeldet.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Exportieren …") { model.runExport(request, format: format) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(request.count == 0 || model.actionRunning)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// Above the list in the spam review: what is unchecked, what the model doubts, and the actions.
/// Above the list in "Verdächtig" (6.4): what it is, and a check of older mail on request.
struct SuspiciousBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield").foregroundStyle(.secondary)
            Text("Außerhalb der Spam-Ordner: Phishing- oder Spam-Verdacht der KI, Nachahmer bekannter Absender, fehlgeschlagene Prüfung deines Servers. Neue Mails prüft MailKeeper nach jedem Abruf.")
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
            Menu("Posteingang prüfen") {
                Button("Letzte 14 Tage") { model.screenInbox(days: 14) }
                Button("Letzte 90 Tage") { model.screenInbox(days: 90) }
                Button("Letztes Jahr") { model.screenInbox(days: 365) }
            }
            .fixedSize()
            .disabled(!model.aiConfig.enabled || model.actionRunning)
            .help("Mails dieses Zeitraums, die noch keine KI geprüft hat – nur verdächtige Kandidaten gehen ans Modell (höchstens \(AppModel.maxClassify))")
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

struct SpamReviewBar: View {
    let model: AppModel

    var body: some View {
        let r = model.junkReview ?? ArchiveReader.JunkReview()
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield").foregroundStyle(.secondary)
            Text("\(r.total) im Spam-Ordner · \(r.notSpam) laut KI kein Spam · \(r.spam) Spam · \(r.unchecked) ungeprüft")
                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            if r.phishing > 0 {
                Button { model.appendFilter("is:phishing") } label: {
                    Label("\(r.phishing) Phishing", systemImage: "exclamationmark.shield.fill").foregroundStyle(.red)
                }
                .help("Mails, in denen die KI Phishing sieht oder vermutet")
            }
            Spacer()
            // 6.8: the server's false positives — seen first, then sent back in one plan
            if model.showsFalsePositives {
                Button("Alle zurückholen …") { model.rescueFalsePositives() }
                    .disabled(model.actionRunning || model.messageIDs.isEmpty)
                    .decides(model, help: "Alle hier gelisteten Mails, die noch im Spam-Ordner auf dem Server liegen, dorthin zurück, wo sie vorher lagen (sonst Posteingang) – mit Plan und Rückfrage. Was nicht zurück soll, vorher mit „Ist Spam“ markieren: dann fällt es aus der Liste.")
            } else {
                Button("Laut KI kein Spam (\(r.notSpam)) …") { model.appendFilter("is:fehlalarm") }
                    .disabled(r.notSpam == 0)
                    .help("Zeigt, was die KI weder für Spam noch für Phishing hält und du noch nicht entschieden hast – mögliche Fehlalarme des Spam-Filters auf dem Server")
            }
            Button("Kein Spam") { model.rescueSelection() }
                .disabled(model.actionSelection.isEmpty || model.actionRunning)
                .decides(model, help: "Liegt die Mail im Spam-Ordner eines abgerufenen Kontos, wandert sie dort zurück – wo sie vorher lag, sonst in den Posteingang; bei importierten Mails wird nur dein Urteil vermerkt")
            Button("Ist Spam") { model.markSpamSelection() }
                .disabled(model.actionSelection.isEmpty)
                .decides(model)
            // TJ: everything had been judged by the Mac's model before the endpoint was set up —
            // re-checking must be possible, not only the unchecked.
            Menu(r.unchecked > 0 ? "Spam-Ordner prüfen (\(r.unchecked))" : "Neu prüfen") {
                Button("Ungeprüfte prüfen (\(r.unchecked))") { model.checkJunk(.unchecked) }.disabled(r.unchecked == 0)
                Button("Vom Mac-Modell geprüfte neu prüfen (\(r.byMac))") { model.checkJunk(.onDevice) }.disabled(r.byMac == 0)
                Button("Alle neu prüfen (\(r.total - r.decided))") { model.checkJunk(.all) }.disabled(r.total - r.decided == 0)
            } primaryAction: {
                model.checkJunk(r.unchecked > 0 ? .unchecked : (r.byMac > 0 ? .onDevice : .all))
            }
            .fixedSize()
            .disabled(!model.aiConfig.enabled || model.actionRunning || r.total - r.decided == 0)
            .help(model.aiConfig.enabled ? "Die KI prüft Mails im Spam-Ordner – deine eigenen Entscheidungen bleiben" : "KI einrichten: Einstellungen › KI")
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// Reader pane while several messages are selected.
struct SelectionSummaryView: View {
    let model: AppModel

    var body: some View {
        let ids = model.actionSelection
        let bytes = model.summaries(ids).reduce(Int64(0)) { $0 + Int64($1.size) }
        VStack(spacing: 12) {
            Image(systemName: "envelope.stack").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("\(ids.count.formatted()) Mails ausgewählt").font(.title3.weight(.semibold))
            Text(bytes.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
            // TJ: one under the other, full text and a tooltip — side by side they were cut off
            VStack(spacing: 6) {
                if model.sidebarSelection == .trash {
                    action("Wiederherstellen", "arrow.uturn.backward", "Zurück aus dem Papierkorb ins Archiv") { model.restoreSelection() }
                    action("Endgültig löschen …", "trash.slash", "Aus dem Archiv entfernen – nicht rückgängig zu machen; vorher kommt eine Übersicht",
                           role: .destructive) { Task { await model.purgeSelection() } }
                } else {
                    action("Auf dem Server löschen …", "server.rack",
                           "In den Papierkorb des Servers verschieben – das Archiv behält die Mails; vorher kommt eine Übersicht") {
                        model.planSelection(.serverDelete)
                    }
                    action("Aus dem Archiv löschen …", "archivebox",
                           "In den Papierkorb des Archivs – nur Mails, die auf keinem Server mehr liegen; vorher kommt eine Übersicht") {
                        model.planSelection(.archiveDelete)
                    }
                    action("Komplett entfernen …", "trash",
                           "Erst vom Server, dann in den Papierkorb des Archivs; vorher kommt eine Übersicht", role: .destructive) {
                        model.planSelectionRemoval()
                    }
                    action("Auf den Server zurückspielen …", "arrow.up.to.line",
                           "Mails, die nur noch im Archiv liegen, wieder auf einen Server hochladen; vorher kommt eine Übersicht") {
                        model.planSelection(.restore)
                    }
                }
                action("Exportieren …", "square.and.arrow.up", "Als .eml-Dateien oder als eine mbox-Datei sichern", decides: false) { model.exportSelection() }
                if model.aiConfig.enabled {
                    action("Mit KI einordnen", "sparkles",
                           "Die KI bestimmt Art und Phishing-Verdacht (höchstens \(AppModel.maxClassify) Mails); deine eigenen Entscheidungen bleiben", decides: false) {
                        model.classifySelection()
                    }
                }
            }
            .frame(width: 280)
            .disabled(model.actionRunning)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func action(_ title: LocalizedStringKey, _ icon: String, _ help: LocalizedStringKey, role: ButtonRole? = nil,
                        decides: Bool = true, _ run: @escaping () -> Void) -> some View {
        let button = Button(role: role, action: run) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading)
        }
        .controlSize(.large)
        return Group { if decides { button.decides(model, help: help) } else { button.help(help) } }
    }
}

/// Above the list in the trash view.
struct TrashBar: View {
    let model: AppModel
    /// The picker's own value, set back to the saved period after every change: a cancelled
    /// Touch ID leaves the model as it was, and the menu must not keep showing the refused choice.
    @State private var choice: Int

    init(model: AppModel) {
        self.model = model
        _choice = State(initialValue: model.trashDays ?? 0)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "trash").foregroundStyle(.secondary)
            if model.isServerCopy {
                Text("Der Papierkorb wird hier noch nicht geleert.").font(.callout).foregroundStyle(.secondary)
            } else {
                period
            }
            Spacer()
            Button("Wiederherstellen") { model.restoreSelection() }
                .disabled(model.actionSelection.isEmpty || model.actionRunning)
                .decides(model)
            Button("Endgültig löschen …") { Task { await model.purgeSelection() } }
                .disabled(model.actionSelection.isEmpty || model.actionRunning)
                .decides(model)
            Button("Papierkorb leeren …") { Task { await model.emptyTrash() } }
                .disabled((model.stats?.trashed ?? 0) == 0 || model.actionRunning)
                .decides(model)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder
    private var period: some View {
        Text("Automatisch leeren").font(.callout).foregroundStyle(.secondary)
        Picker("Automatisch leeren", selection: $choice) {
            ForEach(TrashPeriod.choices(including: model.trashDays), id: \.self) { days in
                Text(TrashPeriod.label(days)).tag(days)
            }
            Divider()
            Text("nur von Hand").tag(0)
        }
        .labelsHidden()
        .fixedSize()
        .disabled(model.actionRunning)
        .help("Wie lange Mails im Papierkorb dieses Archivs bleiben, bevor MailKeeper sie von selbst endgültig löscht")
        .onChange(of: choice) { _, days in
            Task {
                await model.changeTrashDays(days == 0 ? nil : days)
                choice = model.trashDays ?? 0
            }
        }
        .onChange(of: model.trashDays) { _, saved in choice = saved ?? 0 }  // another archive opened
        if model.trashSettingsUnreadable {
            Label("settings.json des Archivs nicht lesbar – leert nur von Hand, bis du eine Frist wählst", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange).lineLimit(2)
        }
    }
}

/// The archive trash's period in words (per archive, `ArchiveSettings.trashDays`).
enum TrashPeriod {
    /// The trash view's choices, and the archive's own period if it is not among them.
    static func choices(including current: Int?) -> [Int] {
        var all = ArchiveSettings.trashDayChoices
        if let current, !all.contains(current) { all.append(current); all.sort() }
        return all
    }

    static func label(_ days: Int) -> String {
        days == 1 ? String(localized: "nach 1 Tag") : String(localized: "nach \(days) Tagen")
    }

    /// How long the mails of a plan stay in the trash, as a sentence of its own.
    static func stay(_ days: Int?) -> String {
        switch days {
        case nil: String(localized: "Dort bleiben sie, bis du den Papierkorb leerst")
        case 1?: String(localized: "Dort bleiben sie 1 Tag")
        case let d?: String(localized: "Dort bleiben sie \(d) Tage")
        }
    }
}
