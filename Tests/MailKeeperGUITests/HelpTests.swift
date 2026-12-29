import Testing

@testable import MailKeeperGUI

@MainActor
@Suite("Hilfe in der App")
struct HelpTests {
    @Test("the server's archive is explained only where the app can show it")
    func serverArchiveOnlyWhereItExists() {
        let released = HelpBook.chapters(serverArchive: false)
        let development = HelpBook.chapters(serverArchive: true)
        #expect(released.count == 12)  // the number in docs/funktionen.md
        #expect(released.contains { $0.id == "eigener-server" })
        #expect(!released.contains { $0.id == "server-kopie" })
        #expect(development.map(\.id).filter { $0 != "server-kopie" } == released.map(\.id))
        #expect(development.contains { $0.id == "server-kopie" })
        for chapters in [released, development] { #expect(Set(chapters.map(\.id)).count == chapters.count) }
    }

    @Test("nobody is told that the app does not show the server's mails where it does")
    func noContradiction() {
        let sentence = "zeigt die app nicht"
        #expect(HelpBook.chapters(serverArchive: false).contains { $0.haystack.contains(sentence) })
        #expect(!HelpBook.chapters(serverArchive: true).contains { $0.haystack.contains(sentence) })
    }
}
