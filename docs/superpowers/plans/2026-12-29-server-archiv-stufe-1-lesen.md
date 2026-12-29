# Server-Archiv in der App, Stufe 1 (Lesen): Umsetzungsplan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Der Entwicklungs-Build der App gibt sich per Anmeldung als Gerät einer Person frei, lädt deren Server-Archiv vollständig auf den Mac und hält die Kopie laufend aktuell, nur lesend.

**Architecture:** `mailkeeperd` bekommt eine zweite Schnittstelle (`access`) mit Geräte-Token. Sie liefert Übersicht, Journalstücke und Mails. Auf dem Mac nimmt ein Archiv mit der Datei `copy.json` nur noch an, was vom Server kommt: Journalbytes werden unverändert angehängt, Fundorte warten in einer Schlange im Index, bis ihre Mail geladen ist. Die Ansichten der App lesen die Kopie wie jedes andere Archiv.

**Tech Stack:** Swift 6, SwiftNIO (`MailKeeperHTTP`), SQLite, URLSession, SwiftUI, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-29-server-archiv-in-der-app-design.md`

## Global Constraints

- „Nur `mailkeeperd` schreibt ins Archiv. Die App schreibt nie ins Journal der Kopie.“
- „Das Verwaltungs-Token kann kein Gerät freigeben und keine Mails lesen.“
- „Ein Token gilt für ein Gerät und genau eine Person. Der Server speichert nur seine Prüfsumme.“
- „Protokolliert werden Gerät, Aktion und Anzahl, nie Betreff oder Adressen.“ Auch keine Pfade und Prüfsummen von Mails.
- Schnittstelle nur auf Loopback, erlaubte Hostnamen, keine Anfragen mit `Origin`, Antworten höchstens 8 MiB.
- Sichtbar nur im Entwicklungs-Build (Bundle-ID endet auf `.dev`), bis Stufe 3 fertig ist.
- Ohne `access` in der Konfiguration und ohne `copy.json` ändert sich nichts.
- `MailKeeperKit` und `MailKeeperServer` bauen auch unter Linux. Keine neue Abhängigkeit.
- Das Repository ist öffentlich: keine echten Hostnamen, Adressen oder Personen. Beispiele: `example.org`, `example.ziti`, `jan`, `katja`.
- App-Texte deutsch mit `String(localized:)`, danach `scripts/localize.sh`. Konfigurations- und API-Fehler englisch.
- Jeder Commit endet mit `Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>`.

**Bewusst später (Stufe 2):** Gespeicherte Suchen und die Papierkorb-Frist wandern noch nicht mit. Der Server hat beide heute nicht, und ändern kann man sie erst mit den Entscheidungen. Die Ordnerrollen kommen schon jetzt mit, ohne sie erkennt der Mac Spam anders als der Server.

## Review Focus

1. **Zwei verschiedene Mails mit derselben Message-ID:** Beide bleiben getrennt, mit derselben Kennung wie auf dem Server (Aufgabe 2 und 5).
2. **Der Mac schläft oder verliert das Netz mitten im ersten Laden:** Es geht dort weiter, nichts doppelt (Aufgabe 6).
3. **Der Server fängt ein neues Konto an, während die Kopie noch lädt:** Neue Mails kommen dazu, ohne von vorn anzufangen (Aufgabe 6).
4. **Eine Mail wird auf dem Server endgültig gelöscht, bevor der Mac sie geladen hat:** Sie wird übersprungen, die Kopie wird trotzdem fertig (Aufgabe 2 und 6).
5. **Eine Person klickt ständig „Abrufen“:** Die Konten der anderen kommen trotzdem im normalen Takt dran (Aufgabe 5).

## Dateien

| Datei | Aufgabe |
|---|---|
| `Sources/MailKeeperKit/Archive/CopyMarker.swift` (neu) | Kennzeichen einer Kopie, Anlegen, Loslösen |
| `Sources/MailKeeperKit/Index/ArchiveCopy.swift` (neu) | Journalbytes annehmen, Schlange, Anwenden, Zurücksetzen |
| `Sources/MailKeeperServer/AccessSettings.swift` (neu) | Abschnitt `access` der Konfiguration |
| `Sources/MailKeeperServer/DeviceStore.swift` (neu) | Geräte und offene Freigaben |
| `Sources/MailKeeperServer/ProxyGate.swift` (neu) | Prüfung der Anmeldung, herausgelöst aus `WebView.swift` |
| `Sources/MailKeeperServer/DevicePages.swift` (neu) | Seite „Geräte“ |
| `Sources/MailKeeperServer/ArchiveFeed.swift` (neu) | Übersicht, Journalstücke und Mails aus einem Archiv lesen |
| `Sources/MailKeeperServer/AccessAPI.swift` (neu) | Schnittstelle: Zugang, Wege, Protokoll |
| `Sources/MailKeeperServer/ArchiveClient.swift` (neu) | Gegenstück in der App |
| `Sources/MailKeeperServer/ArchiveSync.swift` (neu) | Ein Abgleich von Anfang bis Ende |
| `Sources/MailKeeperGUI/ServerArchiveModel.swift`, `ServerArchiveViews.swift` (neu) | Verbindung, Takt, Statuszeile, Einstellungen |
| `docs/adr/0022-server-archive-copy.md` (neu) | Entscheidungen |

---

### Task 1: Eine Kopie, in die nichts geschrieben wird

**Files:**
- Create: `Sources/MailKeeperKit/Archive/CopyMarker.swift`
- Modify: `Sources/MailKeeperKit/Archive/Journal.swift` (`init`, `append`), `Sources/MailKeeperKit/Archive/BlobStore.swift` (`ArchiveError`), `Sources/MailKeeperKit/Index/ArchiveWriter.swift` (`init`, `ingest`, `rebuildIndex`)
- Test: `Tests/MailKeeperKitTests/ArchiveCopyTests.swift`

**Interfaces:**
- Produces:
  - `public struct CopyMarker: Codable, Sendable, Equatable { public var server: String; public var person: String; public var created: Date }`
  - `ArchiveLayout.copyMarker() throws -> CopyMarker?` (nil: gewöhnliches Archiv; unlesbar: Fehler, nie nil)
  - `static ArchiveLayout.createCopy(at: URL, marker: CopyMarker) throws -> ArchiveLayout`
  - `ArchiveLayout.detachCopy() throws` (entfernt `copy.json`)
  - `ArchiveError.copyIsReadOnly`
  - `ArchiveWriter.isCopy: Bool` (nonisolated)

- [ ] **Step 1: Tests schreiben**

```swift
@Suite("Kopie: nur lesen")
struct ArchiveCopyMarkerTests {
    let marker = CopyMarker(server: "http://mail.example.ziti:8731", person: "jan", created: Date(timeIntervalSince1970: 1_800_000_000))

    @Test func aCopyRefusesEveryDecisionAndEveryMail() async throws {
        let layout = try ArchiveLayout.createCopy(at: tempDir().appending(path: "c"), marker: marker)
        let w = try ArchiveWriter(layout: layout)
        #expect(w.isCopy)
        let mail = sampleMessage(id: "<1@x>", subject: "s")
        await #expect(throws: ArchiveError.self) { _ = try await w.ingest(mail, at: LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 1, uid: 1)) }
        await #expect(throws: ArchiveError.self) { try await w.register(AccountInfo(id: "a", kind: "imap", name: "a")) }
        await #expect(throws: ArchiveError.self) { try await w.saveNote(kind: .preference, text: "x") }
        await #expect(throws: ArchiveError.self) { try await w.forgetMemory(["x"]) }
        await #expect(throws: ArchiveError.self) { try await w.saveRule(name: "r", query: "sender:a@x.de", action: .moveToJunk) }
        await #expect(throws: ArchiveError.self) { _ = try await w.rebuildIndex() }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: layout.journalURL.path).isEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: layout.blobsURL.path).isEmpty)  // no orphan mail either
    }

    @Test func anUnreadableMarkerIsAnErrorNotAnOrdinaryArchive() throws {
        let layout = try ArchiveLayout.createCopy(at: tempDir().appending(path: "c"), marker: marker)
        try Data("{".utf8).write(to: layout.root.appending(path: "copy.json"))
        #expect(throws: ArchiveError.self) { try layout.copyMarker() }
        #expect(throws: ArchiveError.self) { _ = try ArchiveWriter(layout: layout) }
    }

    @Test func anArchiveWithMailNeverBecomesACopy() async throws {
        let root = tempDir().appending(path: "a")
        let w = try ArchiveWriter(layout: try ArchiveLayout.open(at: root, create: true))
        _ = try await w.ingest(sampleMessage(id: "<1@x>", subject: "s"), at: LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 1, uid: 1))
        #expect(throws: ArchiveError.self) { _ = try ArchiveLayout.createCopy(at: root, marker: marker) }
    }

    @Test func detachedItIsAnOrdinaryArchiveAgain() async throws {
        let layout = try ArchiveLayout.createCopy(at: tempDir().appending(path: "c"), marker: marker)
        try layout.detachCopy()
        try await ArchiveWriter(layout: layout).register(AccountInfo(id: "a", kind: "imap", name: "a"))
        #expect(try layout.copyMarker() == nil)
    }
}
```

- [ ] **Step 2: Fehlschlag sehen.** `swift test --filter ArchiveCopyMarkerTests` → baut nicht: `cannot find 'CopyMarker'`.
- [ ] **Step 3: Umsetzen.** `copy.json` mit `writeDurably` und `fsyncDirectory`. `createCopy` nimmt einen neuen oder leeren Ordner und ein Archiv ohne Journaldateien (ein Absturz zwischen beiden Dateien). `Journal.init(root:readOnly:)`: `append` wirft `copyIsReadOnly`. Weil jeder Schreibweg über `append` geht, ist das die eine Sperre. Zusätzlich je ein Guard am Anfang von `ingest` und `rebuildIndex`. Text: „Dieses Archiv ist die Kopie eines Server-Archivs. Ändern lässt es sich nur auf dem Server.“
- [ ] **Step 4: Tests grün.** Derselbe Befehl → 4 Tests bestanden. Danach `swift test --filter MailKeeperKitTests`, alles wie vorher.
- [ ] **Step 5: Commit** `feat(kit): a copy of a server's archive refuses to be changed`

---

### Task 2: Journal fortlaufend anwenden

**Files:**
- Create: `Sources/MailKeeperKit/Index/ArchiveCopy.swift`
- Modify: `Sources/MailKeeperKit/Index/ArchiveWriter.swift` (benötigte `private` → intern; `Mode` um `.copied(sha256: String, identity: String)` erweitern)
- Test: `Tests/MailKeeperKitTests/ArchiveCopyTests.swift`

**Interfaces:**
- Consumes: Task 1.
- Produces (Erweiterung von `ArchiveWriter`, jede wirft `ArchiveError.invalid`, wenn `!isCopy`):
  - `public struct CopiedFile: Codable, Sendable, Equatable { public var size: Int64; public var sha256: String }`
  - `public struct CopyItem: Sendable, Equatable { public var key: String; public var shas: [String] }`
  - `prepareCopy() throws`
  - `copiedFiles() throws -> [String: CopiedFile]` (Schlüssel `<konto>/<jjjj-mm>.jsonl`)
  - `appendCopied(_ data: Data, to file: String, at offset: Int64) throws`
  - `nextCopyItems(limit: Int) throws -> [CopyItem]`, neueste Mail zuerst
  - `applyCopied(_ items: [CopyItem], identities: [String: String], missing: Set<String>) throws`
  - `copyCounts() throws -> (waiting: Int, missing: Int)`, `retryMissing() throws`
  - `setMailboxRoles(_ roles: [String: [String: [String]]]) throws`
  - `resetCopy(settingJournalAsideAs name: String?) throws`
  - `reloadCopied(_ shas: [String]) throws` (beschädigte Dateien löschen, ihre Fundorte neu einreihen)

**Regeln, die Signaturen und Tests nicht hergeben:**
- Tabellen `copy_files`, `copy_queue`, `copy_decisions`, `copy_identities` legt `prepareCopy` mit `CREATE TABLE IF NOT EXISTS` in `index.sqlite` an. Keine neue Schema-Version, gewöhnliche Archive und der Server bekommen nichts davon.
- `appendCopied`: erst Bytes in die Datei und `fsync`, dann in **einer** Transaktion Schlange, Entscheidungen und neue Größe samt SHA-256. `prepareCopy` kürzt Dateien, die länger sind als `copy_files` sagt.
- Es kommen nur ganze Zeilen an (letztes Byte `\n`), der Dateiname besteht aus genau einem Ordner und `jjjj-mm.jsonl`, `offset` ist die bekannte Größe. Sonst Fehler, nichts geschrieben.
- `seen` und `gone` eines Fundorts (Konto, Ordner, UIDVALIDITY, UID bzw. Provider-ID) bilden **einen** Eintrag und werden immer in Journalreihenfolge angewandt. Sortiert wird nach dem jüngsten `internalDate`.
- Einträge mit einer als gelöscht bekannten Prüfsumme (`purged`) kommen nicht in die Schlange und fallen heraus, wenn die Löschung später eintrifft. Die Mail-Datei wird gelöscht, sobald nichts mehr auf sie zeigt.
- `account` und `memory` wirken sofort. `trashed`, `untrashed`, `classified`, `placed` wirken sofort und stehen zusätzlich in `copy_decisions`. Beim Einfügen einer neuen Mail werden die für ihre Kennung nachgeholt.
- Ist die Schlange zum ersten Mal leer, laufen alle Entscheidungen einmal in Zeitreihenfolge nach, wie in `rebuildIndex`.
- Die Kennung kommt aus `identities` (und bleibt in `copy_identities`), nie aus `resolveIdentity`: deren Ergebnis hängt von der Reihenfolge ab.
- `resetCopy` leert den Index, behält Mails und `copy_identities`. Mit Namen wird `journal/` dorthin umbenannt, ohne Namen werden alle Ereignisse aus dem vorhandenen Journal neu eingereiht.

- [ ] **Step 1: Tests schreiben.** Hilfen: `origin()` baut ein gewöhnliches Archiv mit 12 Mails in zwei Konten, darunter: dieselbe Mail in beiden Konten; zwei verschiedene Mails mit derselben Message-ID; eine Mail in zwei Ordnern, einer davon später `gone`; Flag-Änderung; je eine Mail im Papierkorb, zurückgeholt, endgültig gelöscht; eine Einordnung, ein „kein Spam“, eine Ablage, eine Notiz, ein vergessenes Beispiel. `facts(_:)` steht in `ArchiveFacts.swift`, je eine Kopie in `Tests/MailKeeperKitTests` und `Tests/MailKeeperServerTests` wie bei `LoopbackHTTPServer.swift` (Task 6 braucht sie auch), und liest aus einem Index ohne Zeilennummern: Kennungen, Fundorte mit `on_server`, Flags und Prüfsumme, `trashed`, `category`, `verdict`, Ablagen, `memory_items`, Tombstones, Rollen. `copyAll(from:to:chunk:)` überträgt mit Zeilenblöcken der Größe `chunk`.

```swift
@Suite("Kopie: Journal anwenden")
struct ArchiveCopyApplyTests {
    @Test(arguments: [1, 3, 1_000]) func theCopyHoldsWhatTheServerHolds(chunk: Int) async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: chunk)
        #expect(try facts(copy) == facts(origin))
        #expect(try await copy.copyCounts() == (waiting: 0, missing: 0))
        #expect(try journalBytes(copy) == journalBytes(origin))
    }

    @Test func appliedStepByStepEqualsBuiltAnew() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 3)
        let before = try facts(copy)
        try await copy.resetCopy(settingJournalAsideAs: nil)
        try await drain(copy)  // the mails are already here
        #expect(try facts(copy) == before)
    }

    @Test func theNewestMailComesFirst() async throws       // nextCopyItems(limit: 1) names the mail of the latest internalDate
    @Test func aTrashedMailNeverShowsUpWhileLoading() async throws  // after its item: trashed != nil, although other items still wait
    @Test func twoMailsWithOneMessageIDStayApart() async throws     // trashing the second on the server trashes the second here
    @Test func aMailPurgedBeforeItWasLoadedIsSkipped() async throws // no item asks for its sha, waiting reaches 0
    @Test func aPurgeRemovesTheFileHereToo() async throws           // blobs.contains(sha) == false
    @Test func aMissingMailWaitsAndComesWithTheNextTry() async throws // missing 1 → retryMissing → applied → missing 0
    @Test func aCrashBetweenFileAndIndexIsMadeGood() async throws   // bytes appended behind copy_files' size: prepareCopy cuts, appendCopied at the old offset works
    @Test(arguments: ["../x/2026-12.jsonl", "a/b/2026-12.jsonl", "a/x.jsonl", ".a/2026-12.jsonl", "a/2026-13.jsonl"])
    func aFileNameFromTheServerIsNoPath(name: String) async throws  // throws, nothing created outside journal/
    @Test func halfALineIsRefused() async throws
    @Test func aDamagedMailIsLoadedAgain() async throws             // verifyBlobs names it → reloadCopied → its item waits again, facts unchanged after applying
    @Test func resetKeepsTheOldJournalAndTheMails() async throws    // journal-<name>/ byte-equal, blobs unchanged, copiedFiles empty
}
```

Die Tests ohne Rumpf prüfen genau, was ihr Kommentar sagt.

- [ ] **Step 2: Fehlschlag sehen.** `swift test --filter ArchiveCopyApplyTests` → baut nicht.
- [ ] **Step 3: Umsetzen** nach Interfaces und Regeln.
- [ ] **Step 4: Tests grün.** Derselbe Befehl, danach `swift test --filter MailKeeperKitTests`. Gegenprobe: das Nachholen der Entscheidungen auskommentieren → `aTrashedMailNeverShowsUpWhileLoading` muss rot werden, dann zurück.
- [ ] **Step 5: Commit** `feat(kit): take in a server's journal step by step`

---

### Task 3: Geräte und der Abschnitt `access`

**Files:**
- Create: `Sources/MailKeeperServer/AccessSettings.swift`, `Sources/MailKeeperServer/DeviceStore.swift`
- Modify: `Sources/MailKeeperServer/ServerConfig.swift`, `Sources/MailKeeperServer/AdminAPI.swift`, `AdminClient.swift`, `Sources/mailkeeperd/main.swift`
- Test: `Tests/MailKeeperServerTests/DeviceTests.swift`

**Interfaces:**
- Produces:
  - `AccessSettings { listen: String; allowedHosts: [String]; devicesFile: String }`, `ServerConfig.access: AccessSettings?`
  - `Device: Codable, Sendable, Equatable { id, name, person: String; created: Date; lastUsed: Date?; tokenDigest: String }`
  - `actor DeviceStore`: `init(file: URL, now: @escaping @Sendable () -> Date = Date.init) throws`
    - `request(name: String, tokenDigest: String) throws -> (code: String, expires: Date)`
    - `pending(code: String) -> (name: String, expires: Date)?`
    - `approve(code: String, person: String) throws -> Device`, `deny(code: String)`
    - `enum Standing { case approved(Device), pending, unknown }`, `standing(token: String) throws -> Standing`
    - `devices(person: String?) -> [Device]`, `revoke(id: String, person: String?) throws -> Bool`
  - Admin-API: `GET /v1/devices` (ohne `tokenDigest`), `DELETE /v1/devices/{id}`; `AdminClient.devices()`, `revokeDevice(_:)`

**Werte:** Code aus 8 Zeichen des Alphabets `BCDFGHJKLMNPQRSTVWXZ`, angezeigt `XXXX-XXXX`, Eingabe ohne Rücksicht auf Bindestrich und Groß/Klein. Gültig 5 Minuten und einmal. Höchstens 10 offene Freigaben insgesamt, 20 Geräte je Person. Gerätename: `DisplayText.safe`, eine Zeile, höchstens 60 Zeichen. `tokenDigest`: 64 Hexziffern. `lastUsed` wird höchstens stündlich geschrieben. Datei 0600 mit `replaceDurably`, offene Freigaben nur im Speicher.

- [ ] **Step 1: Tests schreiben:** `approvedOnceForThePersonWhoSignedIn` (danach `.approved` mit `person == "jan"`, derselbe Code ein zweites Mal wirft) · `anExpiredCodeApprovesNothing` (Uhr +301 s) · `theEleventhRequestIsRefused` und nach Ablauf wieder möglich · `theFileHoldsNoToken` (Dateitext enthält das Token nicht, Rechte 0600) · `aRevokedDeviceIsUnknownAtOnceAndAfterARestart` · `nobodyRevokesAnotherPersonsDevice` (`revoke(id:person: "katja")` ist `false`, Gerät bleibt) · `anUnreadableFileIsAnError` · `theAdminTokenListsAndRevokesButCannotApprove` (jeder Weg unter `/v1/devices` außer GET und DELETE → 404) · Konfiguration: nicht-Loopback, belegter Port, ohne `mcp.web`, `devicesFile` in einem Archiv oder in `admin.stateDirectory/secrets` → je ein `ConfigError`; ein Name, der zugleich in `allowedHosts` und `mcp.web.host` steht → `ConfigError`.
- [ ] **Step 2: Fehlschlag sehen.** `swift test --filter DeviceTests` → baut nicht.
- [ ] **Step 3: Umsetzen.** `access` verlangt `mcp.web`: von dort kommen Hostname, Kopfzeile und Proxy-Geheimnis, aus `mcp.users` die Zuordnung Anmeldename → Person. Ein zweiter Ort dafür würde auseinanderlaufen. Den Umgang mit unbekannten Feldern übernimmt `requireKnownKeys`.
- [ ] **Step 4: Tests grün,** danach `swift test --filter MailKeeperServerTests`.
- [ ] **Step 5: Commit** `feat(server): devices of a person, approved once and revocable`

---

### Task 4: Freigabe durch die Person

**Files:**
- Create: `Sources/MailKeeperServer/ProxyGate.swift`, `Sources/MailKeeperServer/DevicePages.swift`
- Modify: `Sources/MailKeeperMCP/WebView.swift` (nutzt `ProxyGate`, Verhalten unverändert)
- Test: `Tests/MailKeeperServerTests/DevicePageTests.swift`

**Interfaces:**
- Consumes: `DeviceStore` (Task 3).
- Produces:
  - `ProxyGate.init(secret: String) throws`, `authorized(_ authorization: String?) -> Bool`
  - `DevicePages.init(store: DeviceStore, web: MCPSettings.Web, users: [String: String], proxySecret: String, log:) throws`, `handle(_ request: HTTPRequest) async -> HTTPResponse`

| Weg | Wirkung |
|---|---|
| `GET /geraete` | eigene Geräte mit Name, Freigabe, letzter Nutzung, „Sperren“; Feld für einen Code |
| `GET /geraete?code=…` | Gerätename und Code groß, „Freigeben“, „Ablehnen“; ändert nichts |
| `POST /geraete/freigeben`, `/ablehnen`, `/sperren` | wirkt, danach 303 auf `/geraete` |

Text der Freigabe: „**„<Name>“ möchte deine Mails lesen.** Gib es nur frei, wenn auf dem Gerät vor dir genau dieser Code steht: **XXXX-XXXX**. Hat dir jemand diesen Link geschickt, lehne ab.“

- [ ] **Step 1: Tests schreiben:** `aLinkAloneApprovesNothing` (GET mit Code, danach `pending`) · `approvingNeedsOriginAndFormToken` (fehlender oder fremder `Origin` → 403, falsches Formular-Token → 403, beides richtig → 303 und `.approved` für die angemeldete Person) · `aFormTokenOfOneUserDoesNotFitAnother` · `withoutTheProxySecretNothing` (401, auch mit gesetzter Kopfzeile) · `aUserWithoutAnArchiveGets403` · `tenWrongCodesAMinuteThenAPause` (429) · `aDeviceNameIsText` (`<script>` erscheint nur maskiert) · `eachSeesOnlyTheirOwnDevices` · `theHeadersKeepThePageAlone` (`Content-Security-Policy` ist genau `default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'`, dazu `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, `nosniff`) · `theLogNamesNoCode`.
- [ ] **Step 2: Fehlschlag sehen.** `swift test --filter DevicePageTests` → baut nicht.
- [ ] **Step 3: Umsetzen.** Formular-Token: HMAC-SHA256 über `benutzer|aktion|code oder id` mit einem beim Start gezogenen Schlüssel, Vergleich in konstanter Zeit. `Origin` muss `https://<web.host>` sein.
- [ ] **Step 4: Tests grün,** danach `swift test --filter MailKeeperMCPTests` (die Web-Ansicht verhält sich wie vorher).
- [ ] **Step 5: Commit** `feat(server): a person approves their own device`

---

### Task 5: Archiv-Schnittstelle und Abruf für eine Person

**Files:**
- Create: `Sources/MailKeeperServer/ArchiveFeed.swift`, `Sources/MailKeeperServer/AccessAPI.swift`
- Modify: `Sources/MailKeeperServer/AdminState.swift` (`RunTrigger`), `Daemon.swift` (`runOnce`), `Sources/mailkeeperd/main.swift`, `Sources/MailKeeperKit/Index/ArchiveReader.swift`
- Test: `Tests/MailKeeperServerTests/AccessTests.swift`

**Interfaces:**
- Consumes: `DeviceStore`, `DevicePages`.
- Produces:

```swift
public struct ArchiveManifest: Codable, Sendable, Equatable {
    public static let currentProtocol = 1
    public struct File: Codable, Sendable, Equatable { public var name: String; public var size: Int64; public var sha256: String }
    public struct Account: Codable, Sendable, Equatable { public var id: String; public var running: Bool; public var failing: Bool; public var lastSuccess: Date? }
    public var protocolVersion: Int
    public var person: String
    public var files: [File]
    public var messages: Int
    public var bytes: Int64
    public var roles: [String: [String: [String]]]   // account → mailbox → roles
    public var accounts: [Account]
}
```

  - `ArchiveReader.mailboxRoles() throws -> [String: [String: [String]]]`, `ArchiveReader.identity(ofBlob sha: String) throws -> String?`
  - `AccessAPI.init(config: ServerConfig, devices: DeviceStore, pages: DevicePages, trigger: RunTrigger, log:) throws`, `handle(_:) async -> HTTPResponse`
  - `RunTrigger.request(person: String? = nil)`, `takeRequest() -> Set<String>?` (nil: alle), `Daemon.runOnce(only: Set<String>? = nil)`

| Weg | Antwort |
|---|---|
| `POST /v1/devices` `{name, tokenDigest}` | 201 `{code, url, expires, protocolVersion}`, ohne Token erreichbar |
| `GET /v1/me` | 200 `{person, device, protocolVersion}` · 202 `pending` · 401 |
| `DELETE /v1/me` | 204, das Gerät sperrt sich selbst |
| `GET /v1/archive` | `ArchiveManifest` |
| `GET /v1/journal/<konto>/<datei>?from=N&sha=…` | ganze Zeilen ab `N`, höchstens 4 MiB · 409 `diverged`, wenn die ersten `N` Bytes nicht `sha` ergeben oder die Datei kürzer ist |
| `GET /v1/blobs/<sha>?from=N` | höchstens 8 MiB ab `N`, dazu `X-Mail-Size` und `X-Mail-Identity` (base64url); `from` gleich Größe liefert nur die Kopfzeilen · 404 |
| `POST /v1/fetch` | 202, Abruf nur für diese Person |

**Regeln:** *(Nach dem Review geändert: zwei Ports, siehe ADR-0022.)* Ein Port für beides, entschieden nach `Host`: `mcp.web.host` geht an `DevicePages`, `allowedHosts` an die Schnittstelle, alles andere 421. Größe und SHA-256 einer Journaldatei gelten bis zum letzten `\n`; der Hash wird nach Pfad, Größe und Änderungszeit gemerkt. Konto und Datei aus dem Pfad werden mit dem Verzeichnisinhalt verglichen, nie zu einem Pfad zusammengesetzt. Mails und Index liest ein nur lesender `ArchiveReader`. Fehlertexte von Konten verlassen den Server nicht, nur `failing`. Protokoll: eine Zeile je Übersicht mit Geräte-ID und der Zahl der seither geladenen Mails und Bytes.

- [ ] **Step 1: Tests schreiben:** `pairedDeviceReadsTheManifestOfItsPersonOnly` · `anotherPersonsMailIsNotThere` (Prüfsumme aus Katjas Archiv mit Jans Token → 404, Antwort byte-gleich zu einer erfundenen Prüfsumme) · `theAdminTokenReadsNothing` (401 auf jedem Weg) · `aDeviceTokenDoesNotAdminister` (401 an der Admin-API) · `aRevokedDeviceGets401AtOnce` · `webPagesAndForeignHostsAreRefused` (`Origin` → 403, Host → 421) · `theApprovalPageIsNotReachableUnderTheAPIsName` · `journalPiecesAddUpToTheFile` (Stücke über 4 MiB aneinandergehängt = Datei, jedes endet mit `\n`) · `aTornLastLineIsHeldBack` · `anotherBeginningIs409` · `aBigMailComesInPieces` (20 MiB → 3 Antworten, zusammen dieselbe Prüfsumme) · `theIdentityIsTheIndexs` (zwei Mails mit einer Message-ID liefern zwei Kennungen) · `namesFromThePathAreNoPath` (`..%2f`, `%00`) → 404 · `theLogHoldsNoMail` (keine Prüfsumme, kein Kontoname, kein Betreff) · `fetchForOneRunsOnlyThatPerson` · **`oneImpatientPersonDoesNotHoldUpTheOthers`**: Personenabruf alle 60 s bei Takt 900 s → der volle Lauf startet trotzdem spätestens nach 900 s.
- [ ] **Step 2: Fehlschlag sehen.** `swift test --filter AccessTests` → baut nicht.
- [ ] **Step 3: Umsetzen.** Für den Takt ein eigener Wert `RunSchedule { mutating func next(now: ContinuousClock.Instant, requested: Set<String>?) -> Run; enum Run { case all, only(Set<String>), wait(Duration) } }` in `AdminState.swift`, den die Schleife in `main.swift` fragt; der Test prüft ihn ohne Warten. `runOnce(only:)` behält in der Statusdatei auch die anderen Personen. `main.swift` startet den Listener wie den der Admin-API (`maxBody` 16 KiB, `maxConnections` 32); ein Fehler beim Start beendet den Prozess.
- [ ] **Step 4: Tests grün,** danach `swift test --filter MailKeeperServerTests`.
- [ ] **Step 5: Commit** `feat(server): a person's archive for their own devices`

---

### Task 6: Abgleich von Anfang bis Ende

**Files:**
- Create: `Sources/MailKeeperServer/ArchiveClient.swift`, `Sources/MailKeeperServer/ArchiveSync.swift`
- Test: `Tests/MailKeeperServerTests/ArchiveSyncTests.swift` (gegen die echte `AccessAPI` über den Loopback-Server der Tests)

**Interfaces:**
- Consumes: Task 2 und 5.
- Produces:
  - `ArchiveClient.init?(address: URL, token: String)`, `static newToken() -> String` (32 Zufallsbytes, base64url)
  - `requestDevice(name:) async throws -> Pairing { code, url: URL, expires }`, `standing() async throws -> Standing { case approved(person: String), pending, refused }`, `manifest()`, `journal(_ file: String, from: Int64, sha: String) async throws -> Data`, `blob(_ sha: String, from: Int64) async throws -> (data: Data, size: Int64, identity: String)`, `fetchNow()`, `revokeSelf()`
  - Fehler: `AdminClient.Failure` mitbenutzen
  - `ArchiveSync.init(client: ArchiveClient, writer: ArchiveWriter, marker: CopyMarker, freeSpace: @escaping @Sendable () -> Int64?)`
  - `run(progress: @Sendable (Progress) -> Void) async throws -> Outcome`; `Progress { loaded: Int; total: Int }`, `Outcome { manifest: ArchiveManifest; loaded: Int; missing: Int; setAside: String?; onlyHere: Int }`
  - `ArchiveSync.Problem: Error { wrongPerson, serverTooOld, appTooOld, notEnoughSpace(needed: Int64, free: Int64) }`

**Ablauf von `run`:** `prepareCopy` → Übersicht → Protokollversion und Person prüfen → beim ersten Laden Platz prüfen (`bytes` × 1,25 + 1 GiB) → abgewichene Dateien erkennen → fehlende Journalbytes holen, `_archive` zuerst → Rollen setzen → in Schritten von 200 Einträgen: Mails holen (4 gleichzeitig, vorhandene nur wegen der Kennung fragen), Prüfsumme vergleichen, ablegen, anwenden → fertig.

**Abweichung** heißt: Datei fehlt auf dem Server, ist dort kürzer, 409, oder gleiche Größe mit anderer Prüfsumme. Dann `resetCopy(settingJournalAsideAs: "journal-<Zeit>")` und im selben Lauf von vorn. `onlyHere` zählt Mails des alten Journals, die im neuen weder vorkommen noch gelöscht sind. Gelöscht wird davon nichts.

- [ ] **Step 1: Tests schreiben:** `aFirstRunCopiesEverything` (`facts` und jede Prüfsumme gleich) · `aSecondRunAsksForNothingButTheManifest` (ein Aufruf) · `cutOffAnywhereItGoesOn` (Verbindung bricht nach 1, 5 und 9 Anfragen; danach gleiche `facts`, keine Mail doppelt geladen) · `newMailWhileLoadingIsPickedUp` · `aMailPurgedMeanwhileDoesNotStopIt` · `aDamagedAnswerIsNotKept` (ein gekipptes Byte: Fehler, Datei nicht abgelegt, nächster Lauf heilt) · `aServerFromABackupSetsTheJournalAside` (Server auf älteren Stand zurück → `setAside != nil`, `onlyHere` stimmt, alle Mail-Dateien noch da, `facts` wie der Server) · `anotherPersonsArchiveIsRefused` (nichts geschrieben) · `tooLittleSpaceIsSaidBefore` · `anOlderOrNewerServerIsNamed` · `noRedirectNoProxy` (wie `AdminClient`).
- [ ] **Step 2: Fehlschlag sehen.** `swift test --filter ArchiveSyncTests` → baut nicht.
- [ ] **Step 3: Umsetzen.** Sitzung und Adressprüfung aus `AdminClient` herauslösen statt kopieren.
- [ ] **Step 4: Tests grün,** danach vollständig `swift test`.
- [ ] **Step 5: Commit** `feat(server): keep a copy of an archive in step`

---

### Task 7: Die App

**Files:**
- Create: `Sources/MailKeeperGUI/ServerArchiveModel.swift`, `Sources/MailKeeperGUI/ServerArchiveViews.swift`
- Modify: `AppModel.swift` (`open`, `syncAll`, `writeNow`, `startImport`, `plan`, `startTextIndexing`), `ServerSettings.swift`, `Views.swift` (`StatusBar`, Symbolleiste), `main.swift` (Menü), `AccountsView.swift`
- Test: `Tests/MailKeeperGUITests/ServerArchiveTests.swift`

**Interfaces:**
- Consumes: Task 1, 2, 6.
- Produces: `@MainActor @Observable final class ServerArchiveModel`; `static func isAvailable(bundleID: String?) -> Bool`; `struct CopyStanding { static func line(accounts: [ArchiveManifest.Account], lastPass: Date?, progress: ArchiveSync.Progress?, unreachable: Bool, now: Date) -> String }`; `AppModel.isServerCopy: Bool`

**Verhalten:**
- Einstellungen › Server bekommt den Abschnitt „Archiv vom Server benutzen“, unabhängig von der Verwaltung: Adresse, „Verbinden“, dann Code und „Im Browser freigeben“. Geöffnet wird nur eine `https`-Adresse. Alle 3 Sekunden fragen, bis freigegeben, abgelehnt oder abgelaufen.
- Token in den Schlüsselbund unter `device:<host>:<port>`. Die Kopie liegt unter `Application Support/MailKeeper/ServerArchives/<person>@<host>_<port>`.
- Abgleich beim Start, dann alle 60 Sekunden, solange die App läuft, und nach „Abrufen“ (`POST /v1/fetch`, dann alle 5 Sekunden, bis kein Konto mehr läuft, höchstens 2 Minuten). Nie zwei zugleich. Er hält den Schreiber wie heute der Abruf, die Hintergrund-Auswertung pausiert so lange.
- „Stand“ ist der ältere Wert aus letztem Abgleich und ältestem letzten Erfolg der Konten, die nicht gestört sind.
- In einer Kopie sind Import, Löschen, Ablage, Art, Spam-Urteil, Papierkorb leeren, Notizen und Regeln ausgegraut, Hilfetext „Kommt mit der nächsten Stufe: Entscheidungen am Server-Archiv“. `writeNow`, `startImport` und `plan` weisen zusätzlich ab. `startTextIndexing` leert dort keinen Papierkorb.
- Solange Mails warten, steht über den Suchergebnissen „Die Kopie ist noch unvollständig, ältere Mails können fehlen.“
- „Kopie prüfen“ in den Einstellungen liest alle Mails neu (`verifyBlobs`) und lädt beschädigte über `reloadCopied` nach. „Kopie neu aufbauen“ ruft `resetCopy(settingJournalAsideAs: nil)` auf.
- Konten: statt der Liste „Dieses Archiv führt der Server. Konten richtest du unter Server ein.“ Das Menü zum Archivwechsel ist ausgeblendet.
- „Trennen“: „Kopie behalten“ (nur wenn vollständig; `detachCopy`, Hinweis „Sie ruft nichts mehr ab, bis du ihre Konten hier einrichtest“) oder „Kopie löschen“. Beides ruft vorher `revokeSelf` auf; ist der Server nicht erreichbar, nennt der Dialog das Gerät, das noch zu sperren ist. Danach öffnet die App das vorher benutzte Archiv.
- Nach einer Abweichung: „Das Archiv auf dem Server ist älter als deine Kopie, vermutlich aus einem Backup. Die Kopie wurde neu aufgebaut. <N> Mails gibt es nur noch hier, sie sind aufgehoben.“

- [ ] **Step 1: Tests schreiben**

```swift
@Suite("Server-Archiv: App")
struct ServerArchiveTests {
    @Test func onlyTheDevelopmentBuildOffersIt() {
        #expect(ServerArchiveModel.isAvailable(bundleID: "de.example.MailKeeper.dev"))
        #expect(!ServerArchiveModel.isAvailable(bundleID: "de.example.MailKeeper"))
        #expect(!ServerArchiveModel.isAvailable(bundleID: nil))
    }
    // now = 14:20, letzter Abgleich 14:19
    @Test func standIsWhatTheServerFetchedLast()        // Konten 14:05 und 14:10 → "Stand 14:05"
    @Test func aFailingAccountIsNamedNotHidden()        // Konto b gestört, a 14:10 → "Stand 14:10 · 1 Konto wird nicht abgerufen"
    @Test func neverFetchedIsNoTime()                   // kein Erfolg → "Noch kein Abruf auf dem Server"
    @Test func anotherDayShowsTheDate()                 // gestern 14:05 → enthält das Datum
    @Test func loadingShowsProgress()                   // 3200 von 50000 → "Lädt 3.200 von 50.000 Mails"
    @Test func unreachableKeepsTheStand()               // → "Server nicht erreichbar, Stand 14:05"
    @Test func aCopyRefusesPlansAndImports() async throws // AppModel auf einer Kopie: writeNow liefert den Text, pendingPlan bleibt nil
}
```

- [ ] **Step 2: Fehlschlag sehen.** `swift test --filter ServerArchiveTests` → baut nicht.
- [ ] **Step 3: Umsetzen,** danach `scripts/localize.sh`.
- [ ] **Step 4: Tests grün,** dann `scripts/build-app.sh --dev` und gegen einen lokalen `mailkeeperd` mit erfundenem Archiv prüfen: verbinden, freigeben (die Anmeldung stellt ein Testskript nach, das Geheimnis und Kopfzeile setzt), Liste füllt sich von oben, Server beenden → Statuszeile, wieder starten → es geht weiter, trennen. Bildschirmfotos ablegen.
- [ ] **Step 5: Commit** `feat(app): show the server's archive (development build)`

---

### Task 8: Dokumentation und Abnahme

**Files:**
- Create: `docs/adr/0022-server-archive-copy.md`
- Modify: `docs/adr/README.md`, ein Verweis in `0015`, `0017`, `0018` und `0020`, `docs/architektur.md`

- [ ] **Step 1: ADR-0022** (englisch): eine Kopie statt eines Fensters; eine Sperre am Journal; Kennung vom Server; Freigabe durch die Person; ein Port, zwei Namen. Bekannte Grenzen: ein zurückgespieltes `devices.json` macht gesperrte Geräte wieder gültig (nach einem Restore prüfen); nach einem Neuaufbau des Server-Index Kopien neu aufbauen; `first_seen` und die angezeigte Fassung einer mehrfach vorhandenen Mail können sich zwischen Mac und Server unterscheiden. Handbuch und CHANGELOG erst mit der Freischaltung in Stufe 3.
- [ ] **Step 2: Alles prüfen.** `swift test` → 0 Fehler. `git grep -nE '<private Namen aus der lokalen Liste>'` über den Branch → leer. Linux-Build in der CI grün.
- [ ] **Step 3: Unabhängiges Review** durch `code-review-fable` (Bereich: ganzer Branch; Schwerpunkt Freigabe, Trennung der Personen, Verhalten bei Abbruch). Blocker beheben.
- [ ] **Step 4: Commit und PR.**

### Task 9: Inbetriebnahme (nicht in diesem Repository, nur mit Freigabe von TJ)

- [ ] Image ausrollen und `access` konfigurieren: Geräte-Datei auf dem gesicherten Volume, Proxy-Geheimnis zusätzlich für `mailkeeperd` lesbar, der Anmelde-Proxy leitet `/geraete` an den neuen Port.
- [ ] Neuer Ziti-Service für die Schnittstelle, Zugriff nur für TJs Geräte.
- [ ] Prüfen: ein von außen gesetzter Benutzername kommt nicht durch; die Schnittstelle ist ohne Ziti nicht erreichbar.
- [ ] Erster Abgleich mit dem echten Archiv im Entwicklungs-Build. Messen: Dauer, Prozessorlast, Speicher des Pods. Vergleichen: Zahl der Mails, Fundorte und Entscheidungen, jede Prüfsumme (`mkctl verify`).
- [ ] Server-Pod neu starten und den Mac schlafen legen, jeweils mitten im Laden.
- [ ] Wiki, Service-Atlas, Plandatei und Cockpit nachführen.
