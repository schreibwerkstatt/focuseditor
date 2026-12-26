//
//  TextRescueTests.swift
//  schreibwerkstatt-focuseditorTests
//
//  Scheitert der letzte Save eines Abschnitts beim Wechsel, darf sein Text nicht
//  verlorengehen und keinen anderen Abschnitt und keinen jüngeren Stand treffen.
//

import XCTest
import WebKit

@MainActor
final class TextRescueTests: XCTestCase {

    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("rescue-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func seededStore() async throws -> FakeStore {
        let store = FakeStore()
        for (id, html) in [("1", "<p>Eins</p>"), ("2", "<p>Zwei</p>")] {
            try await store.applyServerPage(id: id, html: html, pageName: "Abschnitt \(id)", bookId: 7,
                                            chapterId: nil, serverUpdatedAtMillis: 1_000)
            store.isos[id] = "iso-alt"
            store.ancestors[id] = html
        }
        return store
    }

    private func savedFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    /// Vorübergehender Fehler: der Text landet gleich im Spiegel, samt Outbox.
    func testFailedTextGoesToItsOwnPage() async throws {
        let store = try await seededStore()
        let bridge = EditorBridge(store: store, rescueDirectory: dir)
        var pushes = 0
        bridge.rescue.onRestored = { pushes += 1 }

        _ = try await bridge.route(op: "saveFailed", params: ["pageId": "1", "name": "Abschnitt 1", "html": "<p>Eins neu</p>"])

        XCTAssertEqual(store.pages["1"]?.html, "<p>Eins neu</p>")
        XCTAssertEqual(store.pages["2"]?.html, "<p>Zwei</p>")
        XCTAssertEqual(store.outbox.keys.sorted(), ["1"])
        XCTAssertEqual(pushes, 1)
        XCTAssertEqual(savedFiles(), [])
    }

    /// Datenbank bleibt kaputt, App startet neu, der Spiegel ist inzwischen
    /// weiter: der Text kommt zurück, aber mit der ALTEN Basis (→ 409 → Merge).
    func testTextSurvivesRestartAndKeepsItsBase() async throws {
        let store = try await seededStore()
        store.rejectsWrite = { _ in true }
        let first = EditorBridge(store: store, rescueDirectory: dir)
        let reply = try await first.route(op: "saveFailed", params: ["pageId": "1", "html": "<p>Eins neu</p>"])
        XCTAssertEqual((reply as? [String: Any])?["kept"] as? Bool, true)
        XCTAssertNil(first.rescue.unsafeNotice, "liegt auf der Platte")
        XCTAssertEqual(savedFiles(), ["1.json"])

        store.rejectsWrite = nil
        try await store.applyServerPage(id: "1", html: "<p>Server jünger</p>", pageName: "Abschnitt 1", bookId: 7,
                                        chapterId: nil, serverUpdatedAtMillis: 2_000)
        store.isos["1"] = "iso-jung"
        store.ancestors["1"] = "<p>Server jünger</p>"

        let second = EditorBridge(store: store, rescueDirectory: dir)
        await second.rescue.restoreAll()

        XCTAssertEqual(store.pages["1"]?.html, "<p>Eins neu</p>")
        XCTAssertEqual(store.isos["1"], "iso-alt")
        XCTAssertEqual(store.ancestors["1"], "<p>Eins</p>")
        XCTAssertEqual(store.outbox["1"]?.html, "<p>Eins neu</p>")
        XCTAssertFalse(second.rescue.hasPending)
        XCTAssertEqual(savedFiles(), [])
    }

    /// Solange er wartet, bekommt der Editor den Text — und ein Save schreibt ihn fort.
    func testEditorSeesWaitingTextAndContinuesIt() async throws {
        let store = try await seededStore()
        store.rejectsWrite = { _ in true }
        let bridge = EditorBridge(store: store, rescueDirectory: dir)
        _ = try await bridge.route(op: "saveFailed", params: ["pageId": "1", "html": "<p>Eins neu</p>"])

        let loaded = try await bridge.route(op: "load", params: ["pageId": "1"]) as? [String: Any]
        XCTAssertEqual(loaded?["html"] as? String, "<p>Eins neu</p>")

        store.rejectsWrite = nil
        _ = try await bridge.route(op: "save", params: ["pageId": "1", "html": "<p>Eins neu, weiter</p>"])
        await bridge.rescue.restoreAll()
        XCTAssertEqual(store.pages["1"]?.html, "<p>Eins neu, weiter</p>", "die Ablage überschreibt nichts Jüngeres")
        XCTAssertEqual(store.isos["1"], "iso-alt")
        XCTAssertFalse(bridge.rescue.hasPending)
    }

    /// Weder Datenbank noch Datei: der Nutzer erfährt es, der Text ist noch da.
    func testNoticeWhenNothingIsWritable() async throws {
        let store = try await seededStore()
        store.rejectsWrite = { _ in true }
        try Data().write(to: dir)   // Datei, wo der Ordner hin müsste
        let bridge = EditorBridge(store: store, rescueDirectory: dir)

        let reply = try await bridge.route(op: "saveFailed", params: ["pageId": "1", "html": "<p>Eins neu</p>"])

        XCTAssertEqual((reply as? [String: Any])?["kept"] as? Bool, false)
        XCTAssertEqual(bridge.rescue.unsafeNotice?.html, "<p>Eins neu</p>")
        XCTAssertEqual(bridge.rescue.unsafeNotice?.name, "Abschnitt 1")
        store.rejectsWrite = nil
        await bridge.rescue.restoreAll()
        XCTAssertNil(bridge.rescue.unsafeNotice)
        XCTAssertEqual(store.pages["1"]?.html, "<p>Eins neu</p>")
    }

    /// Wechselt der Server, während eine Übernahme wartet, darf der Text des alten
    /// nicht im gleichnamigen Abschnitt des neuen landen.
    func testServerSwitchKeepsTextWithItsServer() async throws {
        let store = try await seededStore()
        store.rejectsWrite = { _ in true }
        let rescue = TextRescue(store: store, directory: dir)
        await rescue.keep(pageId: "1", name: nil, html: "<p>alter Server</p>")
        let other = dir.appendingPathComponent("anderer")
        var waiting: Task<Void, Never>?

        try await rescue.rebind(to: other) {
            store.rejectsWrite = nil
            waiting = Task { await rescue.restoreAll() }
            for _ in 0..<20 { await Task.yield() }
        }
        await waiting?.value

        XCTAssertEqual(store.pages["1"]?.html, "<p>Eins</p>")
        XCTAssertFalse(rescue.hasPending)
        XCTAssertTrue(savedFiles().contains("1.json"), "wartet in der Ablage seines Servers")
    }

    /// Ein bewusst gelöschter Abschnitt darf darüber nicht wieder auftauchen.
    func testDeletedPageIsNotRescued() async throws {
        let store = FakeStore()
        let bridge = EditorBridge(store: store, rescueDirectory: dir)
        bridge.markPageDeleted("1")
        _ = try await bridge.route(op: "saveFailed", params: ["pageId": "1", "html": "<p>weg</p>"])
        XCTAssertTrue(store.pages.isEmpty)
        XCTAssertFalse(bridge.rescue.hasPending)
    }

    /// Dieselbe Übernahme in den zwei echten Speichern.
    func testRestoreInRealStores() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stores: [any LocalStore] = [try GRDBLocalStore(url: dir.appendingPathComponent("a.sqlite")),
                                        InMemoryLocalStore(snapshotURL: dir.appendingPathComponent("b.json"))]
        for store in stores {
            try await store.applyServerPage(id: "1", html: "<p>Server jünger</p>", pageName: "Eins", bookId: 7,
                                            chapterId: 3, serverUpdatedAtMillis: 2_000)
            let text = RescuedText(pageId: "1", html: "<p>getippt</p>",
                                   base: SyncBase(iso: "iso-alt", ancestor: "<p>Alt</p>"), baseUpdatedAt: 1_000,
                                   ownSaveIds: ["kennung-1"], rescuedAt: 3_000)
            try await store.restore(text)
            try await store.restore(text)   // Datei liess sich nicht löschen → kein zweiter Eintrag

            let page = try await store.page(id: "1")
            XCTAssertEqual(page?.html, "<p>getippt</p>")
            XCTAssertEqual(page?.pageName, "Eins")
            XCTAssertEqual(page?.baseUpdatedAt, 1_000)
            let base = try await store.syncBase(id: "1")
            XCTAssertEqual(base, SyncBase(iso: "iso-alt", ancestor: "<p>Alt</p>"))
            let outbox = try await store.pendingOutbox()
            XCTAssertEqual(outbox.map(\.html), ["<p>getippt</p>"])
            XCTAssertEqual(outbox.first?.sentUnconfirmedIds, ["kennung-1"])
        }
    }

    // MARK: - Echter Editor

    /// Der ganze Weg mit dem unveränderten Editor des Server-Repos: `savePage`
    /// lehnt beim Wechsel ab, der Text steht danach unter dem ALTEN Abschnitt.
    func testRejectedSaveDuringSwitchInRealEditor() async throws {
        let webRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SW_SERVER_REPO"]
                          ?? "/Users/bd/ClaudeProjects/schreibwerkstatt").appendingPathComponent("public")
        let standalone = webRoot.appendingPathComponent("js/editor/focus/standalone.js")
        guard let source = try? String(contentsOf: standalone, encoding: .utf8), source.contains("onSaveFailed") else {
            throw XCTSkip("Server-Repo mit api ≥ 22 fehlt")
        }
        let store = try await seededStore()
        let bridge = EditorBridge(store: store, rescueDirectory: dir)
        let page = EditorPage(bridge: bridge, webRoot: webRoot)
        try await page.open("1")
        try await page.type("Runde0")
        // In jeder Sicherungsrunde wird weitergetippt: der Rest geht erst mit dem
        // Abschieds-Save von `setPage` raus, und genau der scheitert.
        var rounds = 0
        page.duringSave = { id in
            guard id == "1", rounds < 3 else { return }
            rounds += 1
            try await page.type("Runde\(rounds)")
        }
        store.rejectsWrite = { $0.contains("Runde3") }

        try await page.open("2")
        try await page.waitUntil("Notablage") { bridge.rescue.pending("1") != nil }

        XCTAssertEqual(rounds, 3)
        XCTAssertTrue(bridge.rescue.pending("1")?.html.contains("Runde3") == true)
        XCTAssertNil(bridge.rescue.pending("2"))
        store.rejectsWrite = nil
        await bridge.rescue.restoreAll()
        XCTAssertTrue(store.pages["1"]?.html.contains("Runde3") == true)
        XCTAssertEqual(store.pages["2"]?.html, "<p>Zwei</p>")
        XCTAssertEqual(store.outbox.keys.sorted(), ["1"])
        let shown = try await page.text()
        XCTAssertTrue(shown.contains("Zwei") && !shown.contains("Runde"), shown)
    }
}

/// Schreibfläche ohne App: echte WKWebView, Glue aus den Ressourcen, Editor direkt
/// aus `public/` (das OTA-Bundle sind unveränderte Dateien von dort).
@MainActor
private final class EditorPage: NSObject, WKScriptMessageHandlerWithReply, WKURLSchemeHandler {
    private let bridge: EditorBridge
    private let webRoot: URL
    private var webView: WKWebView!
    var duringSave: ((String) async throws -> Void)?

    init(bridge: EditorBridge, webRoot: URL) {
        self.bridge = bridge
        self.webRoot = webRoot
        super.init()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(self, forURLScheme: "swk-app")
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: WebAssets.handlerName)
        config.userContentController.addUserScript(WKUserScript(source: WebAssets.bridgeFacadeJS,
                                                                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        webView.load(URLRequest(url: URL(string: "swk-app://local/index.html")!))
    }

    func open(_ id: String) async throws {
        try await waitUntil("Editor") {
            await self.js("return !!(window.__standalone && window.__focusBridge && window.__focusBridge._receive)") as? Bool == true
        }
        _ = await js("window.__focusBridge._receive('openPage', { pageId: id })", ["id": id])
        try await waitUntil("Abschnitt \(id)") {
            await self.js("return String(window.__standalone.host.currentPage && window.__standalone.host.currentPage.id)") as? String == id
        }
    }

    func type(_ text: String) async throws {
        let ok = await js("""
        const el = document.querySelector('.focus-editor.is-active .focus-editor__content')
          || document.querySelector('.focus-editor__content');
        const p = el.querySelector('p');
        p.append(text);
        el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }));
        return true;
        """, ["text": text])
        XCTAssertEqual(ok as? Bool, true)
    }

    func text() async throws -> String {
        await js("return document.querySelector('.focus-editor__content').textContent") as? String ?? ""
    }

    func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Zeitlimit: \(what)")
        throw CancellationError()
    }

    private func js(_ body: String, _ arguments: [String: Any] = [:]) async -> Any? {
        try? await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
    }

    func userContentController(_ controller: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String else { return (nil, "form") }
        let params = body["params"] as? [String: Any] ?? [:]
        do {
            if op == "save", let id = params["pageId"] as? String { try await duringSave?(id) }
            return (try await bridge.route(op: op, params: params) ?? NSNull(), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let url = task.request.url!
        let data = url.path == "/index.html"
            ? Data(WebAssets.indexHTML(cssFiles: [], sourceCommit: "test").utf8)
            : try? Data(contentsOf: webRoot.appendingPathComponent(url.path))
        guard let data else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
        let types = ["html": "text/html", "js": "text/javascript", "css": "text/css", "svg": "image/svg+xml"]
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": types[url.pathExtension] ?? "text/plain"])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
