import MailKeeperKit
import MailKeeperServer
import SwiftUI

/// Settings › Server: a MailKeeper server set up from here — its accounts per person, what goes
/// to Paperless, and how the last fetch went (ADR-0020). Mail itself is not shown here.
struct ServerSettings: View {
    let server: ServerModel
    let archive: ServerArchiveModel

    var body: some View {
        Group {
            if server.address == nil { ServerConnectForm(server: server, archive: archive) } else { ServerOverview(server: server, archive: archive) }
        }
        .frame(width: 640, height: 620)
    }
}

private struct ServerConnectForm: View {
    let server: ServerModel
    let archive: ServerArchiveModel
    @State private var address = ""
    @State private var token = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Form {
            if archive.isAvailable { ServerArchiveSection(archive: archive) }
            Section("Mit einem MailKeeper-Server verbinden") {
                TextField("Adresse", text: $address, prompt: Text(verbatim: "http://server.example.ziti:8728"))
                SecureField("Token", text: $token, prompt: Text("aus der Konfiguration des Servers"))
                if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
                HStack {
                    if working { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Verbinden") { Task { await connect() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(working || address.isEmpty || token.isEmpty)
                }
            }
            Section {
                Text("Ein MailKeeper-Server ruft Postfächer rund um die Uhr ab, auch wenn dieser Mac aus ist. Hier richtest du ihn ein: Konten, Ordner und was er an Paperless übergibt. Wer keinen betreibt, braucht diesen Bereich nicht.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func connect() async {
        working = true
        error = nil
        defer { working = false }
        do { try await server.connect(address, token: token) } catch { self.error = "\(error)" }
    }
}

private struct ServerOverview: View {
    struct Editing: Identifiable {
        let person: String
        let account: AdminSnapshot.Account?
        var id: String { "\(person)/\(account?.settings.id ?? "")" }
    }

    let server: ServerModel
    let archive: ServerArchiveModel
    @State private var editing: Editing?
    @State private var removing: Editing?
    @State private var disconnecting = false
    @State private var message: String?
    @State private var error: String?

    var body: some View {
        Form {
            if archive.isAvailable { ServerArchiveSection(archive: archive) }
            Section {
                LabeledContent("Adresse") { Text(server.address?.absoluteString ?? "").textSelection(.enabled) }
                if let updated = server.snapshot?.statusUpdated {
                    LabeledContent("Letzte Meldung") { Text(updated, format: .relative(presentation: .named)) }
                }
                if let problem = server.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                }
                HStack {
                    if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) } else if let message {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Trennen …") { disconnecting = true }
                    Button("Jetzt abrufen") {
                        run(String(localized: "Angefordert – der Abruf beginnt innerhalb einer Minute.")) { try await server.fetchNow() }
                    }
                    .disabled(server.snapshot == nil)
                }
            } header: {
                if archive.isAvailable { Text("Server verwalten") }  // two addresses on one page
            }
            if let snapshot = server.snapshot {
                ForEach(snapshot.people, id: \.id) { person in accounts(person) }
                if let export = snapshot.export { ServerExportSection(server: server, export: export, people: snapshot.people) }
            } else if server.problem == nil {
                Section { ProgressView().frame(maxWidth: .infinity) }
            }
            Section {
                Text("Der Server ruft nur lesend ab. Passwörter speichert er verschlüsselt; auslesen kann sie auch diese App nicht. Änderungen gelten ab dem nächsten Abruf. Personen, Speicherorte und das Ziel in Paperless stehen in der Konfiguration des Servers.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                await server.refresh()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .sheet(item: $editing) { ServerAccountSheet(server: server, person: $0.person, account: $0.account) }
        .confirmationDialog("Konto „\(DisplayText.safe(removing?.account?.settings.username ?? ""))“ vom Server entfernen?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Entfernen und Passwort löschen", role: .destructive) {
                guard let r = removing, let spec = r.account?.settings else { return }
                run(nil) { try await server.remove(spec, person: r.person) }
            }
        } message: {
            Text("Der Server ruft das Postfach nicht mehr ab. Archivierte Mails bleiben erhalten.")
        }
        .confirmationDialog("Verbindung zum Server trennen?", isPresented: $disconnecting) {
            Button("Trennen und Token löschen", role: .destructive) {
                do { try server.disconnect() } catch { self.error = "\(error)" }
            }
        } message: {
            Text("Der Server läuft unverändert weiter. Zum erneuten Verbinden brauchst du Adresse und Token.")
        }
    }

    private func accounts(_ person: AdminSnapshot.Person) -> some View {
        Section {
            if person.accounts.isEmpty { Text("Noch kein Konto").foregroundStyle(.secondary) }
            ForEach(person.accounts, id: \.settings.id) { account in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: AccountsSettings.icon(account.settings.kind)).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(DisplayText.safe(account.settings.username))
                        Text(Self.detail(account.settings)).font(.caption).foregroundStyle(.secondary)
                        ServerAccountStatus(account: account)
                    }
                    Spacer()
                    Button("Bearbeiten …") { editing = Editing(person: person.id, account: account) }
                    Button { removing = Editing(person: person.id, account: account) } label: { Image(systemName: "minus") }
                        .help("Konto vom Server entfernen (archivierte Mails bleiben)")
                        .accessibilityLabel("Konto entfernen")
                }
            }
            Button("Konto hinzufügen …") { editing = Editing(person: person.id, account: nil) }
        } header: { Text("Konten von \(DisplayText.safe(person.id))") }
    }

    private static func detail(_ spec: ServerConfig.AccountSpec) -> String {
        var parts = [spec.id]
        switch spec.kind {
        case .imap: parts.append(DisplayText.safe(spec.host ?? "") + (spec.port.map { ":\($0)" } ?? ""))
        case .gmail: parts.append("Gmail")
        case .protonBridge: parts.append("Proton Mail Bridge")
        }
        if let include = spec.include { parts.append(String(localized: "nur \(include.count) Ordner")) }
        if let exclude = spec.exclude, !exclude.isEmpty { parts.append(String(localized: "ohne \(exclude.count) Ordner")) }
        return parts.joined(separator: " · ")
    }

    private func run(_ done: String?, _ work: @escaping () async throws -> Void) {
        error = nil
        message = nil
        Task {
            do {
                try await work()
                message = done
            } catch { self.error = "\(error)" }
        }
    }
}

/// How the last fetch of one account went, and whether the server has a password for it.
private struct ServerAccountStatus: View {
    let account: AdminSnapshot.Account

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch account.password {
            case .none: Label("Kein Passwort", systemImage: "key.slash").foregroundStyle(.orange)
            case .unreadable: Label("Passwort nicht lesbar – bitte neu eintragen", systemImage: "key.slash").foregroundStyle(.orange)
            case .mounted, .stored: EmptyView()
            }
            if let status = account.status {
                if status.running == true {
                    Label("Ruft gerade ab …", systemImage: "arrow.down.circle").foregroundStyle(.secondary)
                } else if let error = status.error, account.password != .none {  // else it only repeats that
                    Label(DisplayText.safe(error), systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                    if let retry = status.retryAfter, retry > Date() {
                        Text("Nächster Versuch \(retry, format: .relative(presentation: .named))").foregroundStyle(.secondary)
                    }
                    if let last = status.lastSuccess {
                        Text("Zuletzt vollständig \(last, format: .relative(presentation: .named))").foregroundStyle(.secondary)
                    }
                } else if let last = status.lastSuccess {
                    Label("Abgerufen \(last, format: .relative(presentation: .named))", systemImage: "checkmark.circle").foregroundStyle(.green)
                }
            } else {
                Text("Noch kein Abruf").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}

/// What goes to Paperless. Saved only after the server has counted what it would change.
private struct ServerExportSection: View {
    let server: ServerModel
    let export: AdminSnapshot.Export
    let people: [AdminSnapshot.Person]
    @State private var form: ExportForm
    /// The rules the form was filled from.
    @State private var base: ExportRules
    @State private var preview: (rules: ExportRules, result: ExportPreview)?
    @State private var working = false
    @State private var message: String?
    @State private var error: String?

    init(server: ServerModel, export: AdminSnapshot.Export, people: [AdminSnapshot.Person]) {
        self.server = server
        self.export = export
        self.people = people
        _form = State(initialValue: ExportForm(export.rules))
        _base = State(initialValue: export.rules)
    }

    var body: some View {
        Section("Anhänge an Paperless") {
            Text(export.mode == "upload"
                 ? "Der Server übergibt passende Anhänge an Paperless\(since)."
                 : "Trockenlauf: Der Server schreibt nur auf, was er übergeben würde\(since).")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(people.filter { $0.export != nil }, id: \.id) { person in status(person) }
            Group {
                TextField("Nur Mails, auf die das passt", text: $form.rule, prompt: Text("leer = alle, z. B. -is:junk -is:list"))
                TextField("Dateiendungen", text: $form.extensions, prompt: Text(verbatim: "pdf, docx"))
                TextField("Mindestgröße in Byte", text: $form.minBytes)
                TextField("Mindestgröße für Bilder in Byte", text: $form.minImageBytes, prompt: Text("leer = wie oben"))
            }
            .disabled(working)
            HStack {
                if working { ProgressView().controlSize(.small) }
                if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) } else if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if form != ExportForm(base) { Button("Zurücksetzen") { reset() }.disabled(working) }
                Button("Regeln sichern …") { Task { await check() } }
                    .disabled(working || form.rules == nil || form.rules == base)
            }
        }
        // Someone else changed them: an untouched form follows, a touched one is refused on saving.
        .onChange(of: export.rules) { if form == ExportForm(base) { reset() } }
        .confirmationDialog("Export-Regeln sichern?", isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            Button("Sichern") {
                guard let rules = preview?.rules else { return }
                Task { await save(rules) }
            }
        } message: {
            if let result = preview?.result { Text(Self.summary(result, upload: export.mode == "upload")) }
        }
    }

    private var since: String { export.since.map { String(localized: ", ab dem \(DisplayText.safe($0))") } ?? "" }

    @ViewBuilder private func status(_ person: AdminSnapshot.Person) -> some View {
        if let e = person.export {
            LabeledContent(DisplayText.safe(person.id)) {
                VStack(alignment: .trailing, spacing: 2) {
                    if let u = e.uploads {
                        Text("\(u.created) angelegt · \(u.duplicate) schon vorhanden · \(u.failed) fehlgeschlagen")
                    } else if let t = e.totals {
                        Text("\(t.upload) Dokumente aus \(t.messages) Mails")
                    }
                    if let u = e.uploads, u.queued > 0 { Text("\(u.queued) warten auf den nächsten Lauf").foregroundStyle(.secondary) }
                    if let error = e.error { Text(DisplayText.safe(error)).foregroundStyle(.orange).textSelection(.enabled) }
                    if let warning = e.warning { Text(DisplayText.safe(warning)).foregroundStyle(.orange).textSelection(.enabled) }
                }
                .font(.caption)
            }
        }
    }

    static func summary(_ preview: ExportPreview, upload: Bool) -> String {
        var lines: [String] = []
        for p in preview.people {
            let name = DisplayText.safe(p.id)
            if p.failed {
                lines.append(String(localized: "\(name): ließ sich nicht zählen – den Grund nennt das Protokoll des Servers."))
                continue
            }
            lines.append(upload
                ? String(localized: "\(name): \(p.added) Dokumente gehen zusätzlich an Paperless, \(p.dropped) kämen nicht mehr mit.")
                : String(localized: "\(name): \(p.added) Dokumente kämen dazu, \(p.dropped) nicht mehr mit."))
            if p.unread > 0 { lines.append(String(localized: "\(name): \(p.unread) Mails ließen sich dafür nicht prüfen.")) }
        }
        if !preview.complete { lines.append(String(localized: "Das Archiv ist zu groß, um es schnell ganz zu zählen – die Zahlen gelten nur für einen Teil.")) }
        if upload { lines.append(String(localized: "Was schon in Paperless liegt, bleibt dort.")) }
        return lines.joined(separator: "\n")
    }

    private func reset() {
        base = export.rules
        form = ExportForm(export.rules)
        error = nil
    }

    private func check() async {
        guard let rules = form.rules else { return }
        working = true
        error = nil
        message = nil
        defer { working = false }
        do { preview = (rules, try await server.preview(rules)) } catch { self.error = "\(error)" }
    }

    private func save(_ rules: ExportRules) async {
        working = true
        defer { working = false }
        do {
            try await server.save(rules, base: base)
            base = rules
            form = ExportForm(rules)
            message = String(localized: "Gesichert – gilt ab dem nächsten Abruf.")
        } catch { self.error = "\(error)" }
    }
}

/// Adds an account to the server or changes one: settings, sign-in tried by the server, folders
/// chosen — and only then saved, so the first fetch already takes the right ones.
private struct ServerAccountSheet: View {
    let server: ServerModel
    let person: String
    let account: AdminSnapshot.Account?
    @Environment(\.dismiss) private var dismiss
    @State private var form: ServerAccountForm
    @State private var password = ""
    @State private var offered: String?
    @State private var trusted = false
    @State private var choice: FolderChoice?
    /// What the server holds now: a second try after a password that was refused starts there.
    @State private var saved: ServerConfig.AccountSpec?
    @State private var working = false
    @State private var error: String?

    init(server: ServerModel, person: String, account: AdminSnapshot.Account?) {
        self.server = server
        self.person = person
        self.account = account
        _form = State(initialValue: account.map { ServerAccountForm($0.settings) } ?? ServerAccountForm())
        _saved = State(initialValue: account?.settings)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(account == nil ? "Konto für \(DisplayText.safe(person)) hinzufügen" : "Konto von \(DisplayText.safe(person)) bearbeiten").font(.headline)
            Picker("Art", selection: $form.kind) {
                Text("IMAP").tag(AccountConfig.Kind.imap)
                Text("Gmail").tag(AccountConfig.Kind.gmail)
                Text("Proton Mail Bridge").tag(AccountConfig.Kind.protonBridge)
            }
            .pickerStyle(.segmented)
            .disabled(account != nil || working)
            .onChange(of: form.kind) {
                form.port = ServerAccountForm.defaultPort(form.kind)
                form.fingerprint = nil
            }
            Form {
                TextField("Kürzel", text: $form.id, prompt: Text("z. B. gmail-privat")).disabled(account != nil)
                if account == nil {
                    Text("Der Name des Kontos auf dem Server; er benennt die Ordner im Archiv. Kleinbuchstaben, Ziffern, „-“ und „_“ – später nicht änderbar.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                TextField(form.kind == .imap ? "Benutzer" : "Adresse", text: $form.username)
                SecureField(form.kind == .gmail ? "App-Passwort" : (form.kind == .protonBridge ? "Bridge-Passwort" : "Passwort"), text: $password,
                            prompt: hasPassword ? Text("gespeichert – leer lassen, um es zu behalten") : nil)
                if form.kind == .gmail { Link("App-Passwort bei Google erzeugen ↗", destination: AddAccountSheet.appPasswords).font(.caption) }
                if form.kind == .imap {
                    TextField("Server", text: $form.host)
                    Toggle("STARTTLS statt TLS", isOn: $form.startTLS)
                }
                if form.kind != .gmail { TextField("Port", text: $form.port) }
            }
            .disabled(working)
            if form.kind == .protonBridge {
                Text("Gemeint ist die Bridge, die neben dem Server läuft – nicht die auf diesem Mac.").font(.caption).foregroundStyle(.secondary)
            }
            if let offered { certificate(offered) }
            if choice != nil { folders }
            if taken { Text("Dieses Kürzel ist schon vergeben.").font(.caption).foregroundStyle(.red) }
            if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                if let choice {
                    Button("Sichern") { Task { await save(choice) } }.keyboardShortcut(.defaultAction).disabled(working || !choice.isUsable)
                } else {
                    Button("Verbinden und prüfen") { Task { await check() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(working || !form.isComplete || taken || (offered != nil && !trusted))
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onChange(of: password) { choice = nil }
        // a change of the settings makes the test and a certificate of another server worthless
        .onChange(of: [form.id, form.kind.rawValue, form.username, form.host, form.port, "\(form.startTLS)"]) {
            choice = nil
            offered = nil
            trusted = false
        }
    }

    private var taken: Bool { saved == nil && server.snapshot?.settings(form.id, person: person) != nil }

    private var hasPassword: Bool { [.stored, .mounted].contains(account?.password) }

    private func certificate(_ fingerprint: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(form.fingerprint == nil ? "Zertifikat (SHA-256):" : "Ein anderes Zertifikat als bisher (SHA-256):").font(.caption)
            Text(DisplayText.safe(fingerprint)).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Toggle("Diesem Zertifikat vertrauen", isOn: $trusted)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary))
    }

    private var folders: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Anmeldung ok", systemImage: "checkmark.circle").foregroundStyle(.green)
            Picker("Ordner", selection: Binding(get: { choice?.onlyChosen ?? false }, set: { choice?.onlyChosen = $0 })) {
                Text("Alle, auch künftige").tag(false)
                Text("Nur ausgewählte").tag(true)
            }
            .pickerStyle(.radioGroup)
            List {
                ForEach(Binding(get: { choice?.rows ?? [] }, set: { choice?.rows = $0 })) { $row in
                    Toggle(isOn: $row.on) {
                        HStack {
                            Text(DisplayText.safe(row.name))
                            if row.missing { Text("nicht auf dem Mailserver").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            .frame(height: 160)
            Text("Spam und Papierkorb ruft der Server nie ab.").font(.caption).foregroundStyle(.secondary)
        }
        .disabled(working)
    }

    private func check() async {
        working = true
        error = nil
        defer { working = false }
        if let offered, trusted {
            form.fingerprint = offered
            self.offered = nil
        }
        guard let draft = form.spec else { return }
        do {
            if form.isPinned {
                // asked every time: a bridge set up anew has another certificate
                let now = try await server.certificate(for: draft, person: person)
                if now != form.fingerprint.map(Self.plain) {
                    offered = now
                    trusted = false
                    return
                }
            }
            let list = try await server.folders(for: draft, password: password.isEmpty ? nil : password, person: person)
            choice = FolderChoice(list, include: form.include, exclude: form.exclude)
        } catch { self.error = "\(error)" }
    }

    private static func plain(_ fingerprint: String) -> String { fingerprint.lowercased().filter(\.isHexDigit) }

    private func save(_ choice: FolderChoice) async {
        form.include = choice.include
        form.exclude = choice.exclude
        guard let spec = form.spec else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            try await server.save(spec, password: password.isEmpty ? nil : password, person: person, base: saved)
            dismiss()
        } catch {
            self.error = "\(error)"
            if server.snapshot?.settings(spec.id, person: person) == spec { saved = spec }
        }
    }
}
