//
//  BlockIdAlignmentTests.swift
//  schreibwerkstatt-focuseditorTests
//
//  WebKit klont beim Enter den Absatz samt `data-bid`. Der Block-Merge hält pro ID
//  genau einen Block, die übrigen Absätze fielen still und ohne Konflikt weg
//  (nachgestellt mit 3.30 gegen die Demo). `_alignBlockIds` räumt die IDs der drei
//  Fassungen vor dem Merge auf — hier in einer echten WKWebView.
//

import WebKit
import XCTest

@MainActor
final class BlockIdAlignmentTests: XCTestCase {

    /// Als Eigenschaft: eine lokale WebView gäbe der Optimierer mitten im Aufruf frei.
    private let webView = WKWebView()

    private struct Block: Equatable { let bid: String; let text: String }

    private func align(base: String, local: String, server: String) async throws
        -> (base: [Block], local: [Block], server: [Block]) {
        _ = try await webView.evaluateJavaScript(
            // Ohne Handler richtet sich die Facade nicht ein.
            "Object.defineProperty(window, 'webkit', { value: { messageHandlers: { swBridge: { postMessage: async () => null } } } });\n"
            + WebAssets.bridgeFacadeJS + "\n;1")
        let result = try await webView.callAsyncJavaScript("""
            const d = window.__focusBridge._alignBlockIds(base, local, server);
            const list = (h) => { const t = document.createElement('template'); t.innerHTML = h;
              return Array.from(t.content.children, (e) => [e.getAttribute('data-bid') || '', e.textContent]); };
            return [list(d.base), list(d.local), list(d.server)];
            """, arguments: ["base": base, "local": local, "server": server], contentWorld: .page)
        let docs = try XCTUnwrap(result as? [[[String]]]).map { $0.map { Block(bid: $0[0], text: $0[1]) } }
        return (docs[0], docs[1], docs[2])
    }

    private func p(_ bid: String?, _ text: String) -> String {
        bid.map { "<p data-bid=\"\($0)\">\(text)</p>" } ?? "<p>\(text)</p>"
    }

    private func assertUnique(_ blocks: [Block], line: UInt = #line) {
        XCTAssertEqual(Set(blocks.map(\.bid)).count, blocks.count, "doppelte ID in \(blocks)", line: line)
        XCTAssertFalse(blocks.contains { $0.bid.isEmpty }, "fehlende ID", line: line)
    }

    /// Mehrere neue Absätze nach Enter: jeder behält seinen Text und eine eigene ID.
    func testClonedIdsKeepEveryParagraph() async throws {
        let d = try await align(base: p("a", "Alt A.") + p("q", "Alt Q."),
                                local: p("a", "Alt A.") + p("a", "Neu 1.") + p("a", "Neu 2.") + p("q", "Alt Q."),
                                server: p("a", "Alt A.") + p("q", "Alt Q, anderes Gerät."))
        assertUnique(d.local)
        XCTAssertEqual(d.local.map(\.text), ["Alt A.", "Neu 1.", "Neu 2.", "Alt Q."])
        XCTAssertEqual(d.local[0].bid, "a", "der alte Absatz behält seine ID")
        XCTAssertEqual(d.local[3].bid, "q")
    }

    /// Gesicherte Klone heissen am Server anders. Basis und lokaler Stand
    /// übernehmen dessen IDs, auch beim weitergeschriebenen Absatz — sonst meldet
    /// der Merge einen Konflikt, obwohl verschiedene Absätze geändert wurden.
    func testAdoptsIdsTheServerAssigned() async throws {
        let d = try await align(base: p("a", "Eins.") + p("a", "Zwei."),
                                local: p("a", "Eins.") + p("a", "Zwei. Weiter."),
                                server: p("a", "Eins, ergänzt.") + p("b", "Zwei."))
        XCTAssertEqual(d.base.map(\.bid), ["a", "b"])
        XCTAssertEqual(d.local.map(\.bid), ["a", "b"])
        XCTAssertEqual(d.local[1].text, "Zwei. Weiter.")
    }

    /// Enter am Absatzanfang: der leere Klon steht vorn, die ID gehört dem Text.
    func testEmptyCloneInFrontGivesUpTheId() async throws {
        let d = try await align(base: p("a", "Text."), local: p("a", "") + p("a", "Text."),
                                server: p("a", "Text, geändert."))
        assertUnique(d.local)
        XCTAssertEqual(d.local[1], Block(bid: "a", text: "Text."))
    }

    /// Eindeutige IDs bleiben, wie sie sind; fehlende werden ergänzt.
    func testUniqueIdsStayUntouched() async throws {
        let html = p("a", "Eins.") + p("b", "Zwei.")
        let d = try await align(base: html, local: p("b", "Zwei.") + p(nil, "Neu.") + p("a", "Eins."), server: html)
        assertUnique(d.local)
        XCTAssertEqual(d.base.map(\.bid), ["a", "b"])
        XCTAssertEqual([d.local[0].bid, d.local[2].bid], ["b", "a"])
    }

    func testDuplicateCheck() {
        XCTAssertTrue(BlockIDs.hasDuplicates(p("a", "1") + p("a", "2")))
        XCTAssertFalse(BlockIDs.hasDuplicates(p("a", "1") + p("b", "2") + p(nil, "3") + p(nil, "4")))
    }
}
