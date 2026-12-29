import AppKit
import SwiftUI

// SwiftUI app entry without @main, so the executable target can keep a main.swift
// (SwiftPM convention used across these apps).

/// A pass over a server's archive ends before the app does: it is writing into the copy.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var archive: ServerArchiveModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let archive, archive.isConnected else { return .terminateNow }
        var hasReplied = false
        let reply = {
            guard !hasReplied else { return }
            hasReplied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task { await archive.stop(); reply() }
        // The copy survives being cut off (the next start reads it again), so nobody waits for long.
        Task { try? await Task.sleep(for: .seconds(10)); reply() }
        return .terminateLater
    }
}

struct MailKeeperApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()
    @State private var tour = IntroTour()
    @State private var setup = SetupAssistant()
    @State private var server = ServerModel()

    var body: some Scene {
        Window("MailKeeper", id: "main") {
            ContentView(model: model, tour: tour, setup: setup)
                .frame(minWidth: 900, minHeight: 520)
                .task { await ContentRules.shared.compile() }
                .onAppear { delegate.archive = model.serverArchive }
        }
        Window("MailKeeper-Hilfe", id: "help") {
            HelpWindow()
        }
        .defaultSize(width: 860, height: 560)
        Settings {
            TabView {
                AccountsSettings(model: model)
                    .tabItem { Label("Konten", systemImage: "person.crop.circle") }
                AISettings(model: model)
                    .tabItem { Label("KI", systemImage: "sparkles") }
                MemorySettings(model: model)
                    .tabItem { Label("Gedächtnis", systemImage: "brain") }
                RelationSettings(model: model)
                    .tabItem { Label("Beziehungen", systemImage: "building.2") }
                RuleSettings(model: model)
                    .tabItem { Label("Regeln", systemImage: "list.bullet.rectangle") }
                ServerSettings(server: server, archive: model.serverArchive)
                    .tabItem { Label("Server", systemImage: "server.rack") }
                GoldSettings(model: model)
                    .tabItem { Label("Messung", systemImage: "gauge.with.dots.needle.50percent") }
            }
        }
        .commands {
            // "Nach Updates suchen …" belongs next to "Über MailKeeper" in the app menu.
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton()
            }
            CommandGroup(after: .newItem) {
                Button("Archiv öffnen …") { model.openArchive() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(model.archiveSwitchBlocked)
                Button("Neues Archiv anlegen …") { model.createArchive() }
                    .disabled(model.archiveSwitchBlocked)
                if !model.serverArchive.isConnected {
                    Menu("Archiv wechseln") { ArchiveMenuItems(model: model) }
                        .disabled(model.archiveSwitchBlocked)
                }
                Menu("Importieren") {
                    ForEach(ImportKind.allCases) { kind in
                        Button(kind.title) { model.startImport(kind) }
                    }
                }
                .disabled(!model.hasArchive)
                .decides(model)
                Divider()
                Button("Auswahl exportieren …") { model.exportSelection() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.actionSelection.isEmpty || model.actionRunning)
                Button("Alle Mails der Liste exportieren …") { model.exportResults() }
                    .disabled(!model.canExportResults || model.actionRunning)
            }
            HistoryCommands(model: model)
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Aus dem Archiv löschen …") { model.planSelection(.archiveDelete) }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.actionSelection.isEmpty || model.sidebarSelection == .trash)
                    .decides(model)
                Button("Auf dem Server löschen …") { model.planSelection(.serverDelete) }
                    .disabled(model.actionSelection.isEmpty || model.sidebarSelection == .trash)
                    .decides(model)
                Button("Komplett entfernen …") { model.planSelectionRemoval() }
                    .keyboardShortcut(.delete, modifiers: [.command, .option])
                    .disabled(model.actionSelection.isEmpty || model.sidebarSelection == .trash)
                    .decides(model)
                Button("Auf den Server zurückspielen …") { model.planSelection(.restore) }
                    .disabled(model.actionSelection.isEmpty || model.sidebarSelection == .trash)
                    .decides(model)
            }
            CommandGroup(after: .textEditing) {
                Button("Suchtext in Suchsprache übersetzen") { model.translateSearch() }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                    .disabled(!model.canTranslateSearch)
                Button("Offene Mails der Liste mit KI einordnen") { model.classifyOpenInList() }
                    .disabled(!model.aiConfig.enabled || model.actionRunning)
                Button("Mail zusammenfassen") { model.summarizeSelected(conversation: false) }
                    .keyboardShortcut("s", modifiers: [.command, .option])
                    .disabled(!model.aiConfig.enabled || model.selectedMessageID == nil)
                Button("Konversation zusammenfassen") { model.summarizeSelected(conversation: true) }
                    .keyboardShortcut("s", modifiers: [.command, .option, .shift])
                    .disabled(!model.aiConfig.enabled || model.selectedMessageID == nil)
            }
            CommandGroup(after: .toolbar) {
                Button("Aktualisieren") { model.refresh() }
                    .keyboardShortcut("r")
                Button("Neue Mails abrufen") { model.syncAll() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.isServerCopy && !model.serverArchive.canFetch)
            }
            // The stock help item would open a help book that does not exist.
            CommandGroup(replacing: .help) { HelpMenuItems(tour: tour, setup: setup) }
        }
    }
}

AttachmentFiles.removeStale()  // once per launch, never while copies may still be open
MailKeeperApp.main()
