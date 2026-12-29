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
    /// What the dialog says, and what of that would be lost: it stays while the copy goes on changing.
    @State private var deleting: (text: String, loss: ServerArchiveModel.Loss)?
    @State private var stillApproved: (device: String, how: ServerArchiveModel.Leaving, knowing: ServerArchiveModel.Loss)?
    @State private var error: String?

    var body: some View {
        Section("Archiv vom Server benutzen") {
            if archive.isConnected { connected } else { offer }
            if let pairing = archive.pairing { approval(pairing) }
            if let person = archive.approvedBy { question(person) }
            if let problem = archive.connectError ?? error {
                Text(DisplayText.safe(problem)).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    // MARK: Not connected

    @ViewBuilder
    private var offer: some View {
        if archive.pairing == nil, archive.approvedBy == nil {
            TextField("Adresse", text: $address, prompt: Text(verbatim: "http://server.example.ziti:8729"))
                .disabled(archive.connecting != nil)
            HStack {
                Text("MailKeeper legt eine Kopie deines Archivs vom Server auf diesen Mac und hält sie aktuell. Dein bisheriges Archiv bleibt, wie es ist.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if archive.connecting != nil { waiting } else if archive.isLeaving { ProgressView().controlSize(.small) }  // the copy is being deleted
                Button("Verbinden") {
                    error = nil
                    archive.connect(address)
                }
                .disabled(archive.connecting != nil || archive.isLeaving || address.isEmpty)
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
            Text("Melde dich auf der Seite an, vergleiche den Code und gib diesen Mac frei. Der Code gilt fünf Minuten. Danach fragt MailKeeper hier noch einmal nach.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            waiting
            Button("Im Browser freigeben") {
                if ServerArchiveModel.isSafePage(pairing.url) { NSWorkspace.shared.open(pairing.url) }
            }
        }
    }

    /// Before anything is loaded: whose archive it is.
    @ViewBuilder
    private func question(_ person: String) -> some View {
        LabeledContent("Freigegeben von") { Text(DisplayText.safe(person)).font(.title2.weight(.semibold)).textSelection(.enabled) }
        HStack {
            Text("MailKeeper lädt das Archiv dieser Person auf diesen Mac. Ist es nicht deins, brich ab und melde dich auf der Seite mit deinem Konto an.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Abbrechen") { archive.cancelConnecting() }
            Button("Archiv laden") { archive.loadApproved() }
        }
        // The person is still in the browser.
        .onAppear { NSApp.requestUserAttention(.informationalRequest) }
    }

    // MARK: Connected

    @ViewBuilder
    private var connected: some View {
        LabeledContent("Adresse") { Text(DisplayText.safe(archive.marker?.server ?? "")).textSelection(.enabled) }
        LabeledContent("Person") { Text(DisplayText.safe(archive.marker?.person ?? "")) }
        LabeledContent("Kopie") { Text(archive.line).foregroundStyle(archive.isRevoked ? .orange : .secondary).help(archive.lineHelp) }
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
                .disabled(archive.connecting != nil || archive.isLeaving)
            }
        }
        HStack {
            if archive.isWorking || archive.isLeaving { ProgressView().controlSize(.small) } else if let checked = archive.checked {
                Text(checked).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Kopie prüfen") { archive.verify() }
                .disabled(archive.isWorking || archive.isRevoked || archive.isLeaving)
                .help("Liest jede Mail auf diesem Mac noch einmal und lädt beschädigte neu vom Server")
            Button("Kopie neu aufbauen") { archive.rebuild() }
                .disabled(archive.isWorking || archive.isRevoked || archive.isLeaving)
                .help("Baut Listen und Suche neu auf. Die Mails selbst bleiben und werden nicht noch einmal geladen.")
            Button("Trennen …") { isAsking = true }.disabled(archive.isLeaving)
        }
        .confirmationDialog("Verbindung zum Server-Archiv trennen?", isPresented: $isAsking) {
            if archive.canKeep { Button("Kopie behalten") { leave(.keep) } }
            Button("Kopie löschen …", role: .destructive) { askToDelete() }
        } message: {
            Text(archive.canKeep
                 ? "Behalten: Die Kopie wird ein eigenes Archiv auf diesem Mac. Sie ruft nichts mehr ab, bis du ihre Konten hier einrichtest. Auf dem Server ändert sich nichts."
                 : "Behalten lässt sich die Kopie erst, wenn sie vollständig ist. Auf dem Server ändert sich nichts.")
        }
        .confirmationDialog("Kopie auf diesem Mac löschen?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { asked in
            Button("Kopie löschen", role: .destructive) { leave(.delete, knowing: asked.loss) }
        } message: { Text($0.text) }
        .confirmationDialog("Der Server antwortet nicht", isPresented: Binding(get: { stillApproved != nil }, set: { if !$0 { stillApproved = nil } }),
                            presenting: stillApproved) { left in
            Button("Trotzdem trennen", role: .destructive) { leave(left.how, knowing: left.knowing, evenIfUnreachable: true) }
        } message: { left in
            Text("Das Gerät „\(DisplayText.safe(left.device))“ bleibt auf dem Server freigegeben, bis du es dort bei deinen Geräten sperrst.")
        }
    }

    private func askToDelete() {
        later {
            guard archive.isConnected else { return }
            let stats = archive.app?.stats
            deleting = (ServerArchiveModel.deletionText(folder: archive.app?.archiveRoot?.lastPathComponent ?? "",
                                                        mails: (stats?.messages ?? 0) + (stats?.trashed ?? 0), state: archive.state), archive.loss)
        }
    }

    private func leave(_ how: ServerArchiveModel.Leaving, knowing: ServerArchiveModel.Loss = .init(), evenIfUnreachable: Bool = false) {
        error = nil
        Task {
            do {
                switch try await archive.disconnect(how, knowing: knowing, evenIfUnreachable: evenIfUnreachable) {
                case .done: break
                case .stillApproved(let device): later { stillApproved = (device, how, knowing) }
                case .moreToLose: askToDelete()  // once more, with what is known now
                }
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
            // Not fixedSize(vertical:): the column is also measured at almost no width, where the text
            // would insist on 2,000 pt and push the window's content out at the top. Six lines are more
            // than it takes at the smallest width.
            Text(text).font(.callout).lineLimit(6)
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
                .help(archive.lineHelp)
            if let trouble = archive.trouble {
                Label(DisplayText.safe(trouble), systemImage: "exclamationmark.triangle").foregroundStyle(.orange).lineLimit(1).help(DisplayText.safe(trouble))
            }
        }
    }
}
