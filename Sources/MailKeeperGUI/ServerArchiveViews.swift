import AppKit
import MailKeeperKit
import MailKeeperServer
import SwiftUI

extension View {
    /// For everything that decides about mails: grey on a copy, with the reason as its help text.
    /// `help`: what it says otherwise.
    @ViewBuilder
    func decides(_ model: AppModel, help: LocalizedStringKey? = nil) -> some View {
        if model.isServerCopy {
            disabled(true).help(ServerArchiveModel.notYet)
        } else if let help {
            self.help(help)
        } else {
            self
        }
    }
}

/// Settings › Server: the archive a server keeps, shown on this Mac. Nothing to do with setting
/// the server up, which is below it.
struct ServerArchiveSection: View {
    let archive: ServerArchiveModel
    @State private var address = ""
    @State private var isAsking = false
    @State private var isDeleting = false
    @State private var stillApproved: (device: String, how: ServerArchiveModel.Leaving)?
    @State private var error: String?

    var body: some View {
        Section("Archiv vom Server benutzen") {
            if archive.isConnected { connected } else { offer }
            if let pairing = archive.pairing { approval(pairing) }
            if let problem = archive.connectError ?? error {
                Text(DisplayText.safe(problem)).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    // MARK: Not connected

    @ViewBuilder
    private var offer: some View {
        if archive.pairing == nil {
            TextField("Adresse", text: $address, prompt: Text(verbatim: "http://server.example.ziti:8729"))
                .disabled(archive.connecting != nil)
            HStack {
                Text("MailKeeper legt eine Kopie deines Archivs vom Server auf diesen Mac und hält sie aktuell. Dein bisheriges Archiv bleibt, wie es ist.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if archive.connecting != nil { waiting }
                Button("Verbinden") {
                    error = nil
                    archive.connect(address)
                }
                .disabled(archive.connecting != nil || address.isEmpty)
            }
        }
    }

    @ViewBuilder
    private var waiting: some View {
        ProgressView().controlSize(.small)
        Button("Abbrechen") { archive.cancelConnecting() }
    }

    @ViewBuilder
    private func approval(_ pairing: ArchiveClient.Pairing) -> some View {
        LabeledContent("Code") { Text(verbatim: pairing.code).font(.title2.monospaced().weight(.semibold)).textSelection(.enabled) }
        LabeledContent("Seite zum Freigeben") { Text(verbatim: "https://\(pairing.url.host() ?? "")").textSelection(.enabled) }
        HStack {
            Text("Melde dich auf der Seite an, vergleiche den Code und gib diesen Mac frei. Der Code gilt fünf Minuten.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            waiting
            Button("Im Browser freigeben") {
                if ServerArchiveModel.isSafePage(pairing.url) { NSWorkspace.shared.open(pairing.url) }
            }
        }
    }

    // MARK: Connected

    @ViewBuilder
    private var connected: some View {
        LabeledContent("Adresse") { Text(DisplayText.safe(archive.marker?.server ?? "")).textSelection(.enabled) }
        LabeledContent("Person") { Text(DisplayText.safe(archive.marker?.person ?? "")) }
        LabeledContent("Kopie") { Text(archive.line).foregroundStyle(archive.isRevoked ? .orange : .secondary) }
        if let trouble = archive.trouble {
            Label(DisplayText.safe(trouble), systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).textSelection(.enabled)
        }
        if archive.isRevoked, archive.pairing == nil {
            HStack {
                Text("Die Kopie bleibt lesbar, bekommt aber nichts Neues.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if archive.connecting != nil { waiting }
                Button("Erneut verbinden") {
                    error = nil
                    archive.connectAgain()
                }
                .disabled(archive.connecting != nil)
            }
        }
        HStack {
            if archive.isWorking { ProgressView().controlSize(.small) } else if let checked = archive.checked {
                Text(checked).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Kopie prüfen") { archive.verify() }
                .disabled(archive.isWorking || archive.isRevoked)
                .help("Liest jede Mail auf diesem Mac noch einmal und lädt beschädigte neu vom Server")
            Button("Kopie neu aufbauen") { archive.rebuild() }
                .disabled(archive.isWorking || archive.isRevoked)
                .help("Baut Listen und Suche neu auf. Die Mails selbst bleiben und werden nicht noch einmal geladen.")
            Button("Trennen …") { isAsking = true }.disabled(archive.isLeaving)
        }
        .confirmationDialog("Verbindung zum Server-Archiv trennen?", isPresented: $isAsking) {
            if archive.canKeep { Button("Kopie behalten") { leave(.keep) } }
            Button("Kopie löschen …", role: .destructive) { later { isDeleting = true } }
        } message: {
            Text(archive.canKeep
                 ? "Behalten: Die Kopie wird ein eigenes Archiv auf diesem Mac. Sie ruft nichts mehr ab, bis du ihre Konten hier einrichtest. Auf dem Server ändert sich nichts."
                 : "Behalten lässt sich die Kopie erst, wenn sie vollständig ist. Auf dem Server ändert sich nichts.")
        }
        .confirmationDialog("Kopie auf diesem Mac löschen?", isPresented: $isDeleting) {
            Button("Kopie löschen", role: .destructive) { leave(.delete) }
        } message: { Text(deletion) }
        .confirmationDialog("Der Server antwortet nicht", isPresented: Binding(get: { stillApproved != nil }, set: { if !$0 { stillApproved = nil } }),
                            presenting: stillApproved) { left in
            Button("Trotzdem trennen", role: .destructive) { leave(left.how, evenIfUnreachable: true) }
        } message: { left in
            Text("Das Gerät „\(DisplayText.safe(left.device))“ bleibt auf dem Server freigegeben, bis du es dort bei deinen Geräten sperrst.")
        }
    }

    /// What goes, by name and number.
    private var deletion: String {
        let folder = archive.app?.archiveRoot?.lastPathComponent ?? "", stats = archive.app?.stats
        let mails = (stats?.messages ?? 0) + (stats?.trashed ?? 0)
        var text = String(localized: "Gelöscht wird der Ordner „\(DisplayText.safe(folder))“ mit \(mails.formatted()) Mails auf diesem Mac. Auf dem Server bleibt alles, wie es ist.")
        if archive.state.onlyHere == 1 { text += " " + String(localized: "1 Mail gibt es nur noch hier. Sie ist danach weg.") }
        if archive.state.onlyHere > 1 { text += " " + String(localized: "\(archive.state.onlyHere.formatted()) Mails gibt es nur noch hier. Sie sind danach weg.") }
        return text
    }

    private func leave(_ how: ServerArchiveModel.Leaving, evenIfUnreachable: Bool = false) {
        error = nil
        Task {
            do {
                if let device = try await archive.disconnect(how, evenIfUnreachable: evenIfUnreachable) { later { stillApproved = (device, how) } }
            } catch { self.error = "\(error)" }
        }
    }

    /// A dialog does not open while the one before is still closing.
    private func later(_ show: @escaping @MainActor () -> Void) {
        Task { try? await Task.sleep(for: .milliseconds(300)); show() }
    }
}

/// Above the list: the server's archive is older than the copy, until the person has closed it; and
/// above search results, that some mails are not here yet.
struct ServerArchiveBars: View {
    let model: AppModel

    var body: some View {
        let archive = model.serverArchive
        if archive.isConnected {
            if let onlyHere = archive.state.notice {
                bar("clock.arrow.circlepath", ServerArchiveModel.noticeText(onlyHere: onlyHere)) {
                    Button { archive.closeNotice() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Hinweis schließen")
                }
            }
            if archive.state.isIncomplete, !model.searchText.allSatisfy(\.isWhitespace) {
                bar("hourglass", String(localized: "Die Kopie ist noch unvollständig, ältere Mails können fehlen.")) {}
            }
        }
    }

    private func bar(_ symbol: String, _ text: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.orange)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// In the status bar: how current the copy is.
struct ServerArchiveStatus: View {
    let archive: ServerArchiveModel

    var body: some View {
        if archive.isConnected {
            if let p = archive.progress {
                ProgressView(value: Double(min(p.loaded, p.total)), total: Double(max(p.total, 1))).frame(width: 70).controlSize(.mini)
            }
            // Orange only for what does not pass by itself.
            Label(archive.line, systemImage: archive.isRevoked ? "lock.slash" : archive.isUnreachable ? "wifi.slash" : "server.rack")
                .foregroundStyle(archive.isRevoked ? .orange : .primary)
                .help(archive.isRevoked ? "Die Kopie bleibt lesbar. Neu verbinden: Einstellungen › Server" : "Was der Server zuletzt abgerufen hat und hier angekommen ist")
            if let trouble = archive.trouble {
                Label(DisplayText.safe(trouble), systemImage: "exclamationmark.triangle").foregroundStyle(.orange).lineLimit(1).help(DisplayText.safe(trouble))
            }
        }
    }
}
