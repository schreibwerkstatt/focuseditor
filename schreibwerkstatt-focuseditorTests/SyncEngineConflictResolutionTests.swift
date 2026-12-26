//
//  SyncEngineConflictResolutionTests.swift
//  schreibwerkstatt-focuseditorTests
//
//  Manuelle Konflikt-Auflösung (`SyncEngine.resolveConflict(pageId:keepLocal:)`):
//  die Wahl „Mein Stand"/„Server-Stand" betrifft nur die kollidierenden Absätze,
//  alle übrigen Änderungen beider Seiten bleiben erhalten. Ohne Merge-Ancestor
//  oder bei werfendem Merge greift das alte „alles oder nichts".
//
//  HTTP-Stubs und LocalStore-Fake teilt die Datei mit SyncEngineTests; der
//  Editor-Fake hier mergt absatzweise wie `block-merge.js` (Kollision ⇔ beide
//  Seiten haben denselben Absatz verschieden geändert), damit auch geprüft ist,
//  dass die Engine Basis/lokal/Server richtig übergibt.
//

import XCTest

/// Absatzweiser 3-Wege-Merge nach Position — genügt für Szenarien mit gleicher
/// Absatzzahl. `merged` = Kollision lokal, `mergedRemote` = Kollision Server.
@MainActor
private final class BlockMergeEditor: EditorCoordinating {
    var openPageId: String?
    var mergeError: Error?
    var declineReload = false
    private(set) var mergeCalls = 0
    private(set) var reloaded: [String] = []

    func isDirty(_ pageId: String) -> Bool { false }

    func reloadPage(pageId: String, html: String, baseUpdatedAt: Double, force: Bool) async -> Bool {
        if declineReload && !force { return false }
        reloaded.append(html)
        return true
    }

    func merge3(base: String?, local: String, server: String) async throws -> MergeOutcome {
        mergeCalls += 1
        if let mergeError { throw mergeError }
        let b = Self.blocks(base ?? ""), l = Self.blocks(local), r = Self.blocks(server)
        var merged: [String] = [], remote: [String] = [], conflicts = 0
        for i in 0..<max(l.count, r.count) {
            let bi = i < b.count ? b[i] : nil, li = i < l.count ? l[i] : nil, ri = i < r.count ? r[i] : nil
            if li == ri || ri == bi { merged.append(li ?? ""); remote.append(li ?? "") }
            else if li == bi { merged.append(ri ?? ""); remote.append(ri ?? "") }
            else { conflicts += 1; merged.append(li ?? ""); remote.append(ri ?? "") }
        }
        let mergedRemote = remote.joined()
        return MergeOutcome(merged: merged.joined(), conflictCount: conflicts,
                            mergedRemote: mergedRemote, remoteUnchanged: mergedRemote == server)
    }

    func flushDraftSave() async {}

    private static func blocks(_ html: String) -> [String] {
        html.components(separatedBy: "</p>").filter { !$0.isEmpty }.map { $0 + "</p>" }
    }
}

@MainActor
final class SyncEngineConflictResolutionTests: XCTestCase {

    private let baseISO = "2026-01-01T00:00:00.000Z"
    private let serverISO = "2026-01-02T00:00:00.000Z"
    private let pushedISO = "2026-01-03T00:00:00.000Z"
    private var router = StubRouter()
    /// Engines dieses Tests — ihre Snapshot-Writes laufen asynchron und müssen
    /// vor dem nächsten Test durch sein: sonst landet ein Konflikt auf Seite 5
    /// NACH dem Löschen in `setUp` auf der Platte, und die nächste Engine (auch
    /// in SyncEngineTests, gleicher Namespace) stellt ihn im `init` wieder her.
    private var engines: [SyncEngine] = []

    override func setUp() {
        super.setUp()
        router = StubRouter()
        router.install()
        ServerConfig.baseURLString = "http://synctest.local"
        try? FileManager.default.removeItem(
            at: AppSupport.serverDir().appendingPathComponent("syncstate.json"))
    }

    override func tearDown() {
        engines.forEach { $0.stateStore.flushForTesting() }
        engines = []
        goneEditor = nil
        try? FileManager.default.removeItem(
            at: AppSupport.serverDir().appendingPathComponent("syncstate.json"))
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: Szenario

    private static func page(_ a: String, _ b: String, _ c: String) -> String {
        "<p>\(a)</p><p>\(b)</p><p>\(c)</p>"
    }
    private let base = page("A", "B", "C")

    /// Engine mit offenem Konflikt auf Seite 5: Ancestor `base` (wenn `withBase`),
    /// lokal ungepusht `local`, Server liefert `server`.
    private func makeEngine(local: String, server: String, editor: BlockMergeEditor,
                            withBase: Bool = true) async throws -> (SyncEngine, FakeStore) {
        let store = FakeStore()
        store.seedServerPage(id: "5", html: base, bookId: 1, updatedAt: 1)
        if withBase { store.ancestors["5"] = base }
        _ = try await store.save(id: "5", html: local, baseUpdatedAt: nil)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        let api = APIClient(tokenProvider: { "swd_test" }, session: URLSession(configuration: cfg))
        let engine = SyncEngine(api: api, content: ContentAPI(api: api), store: store,
                                reachability: nil, shouldSync: { true })
        engine.editor = editor
        engines.append(engine)
        engine.stateStore.mutate { $0 = SyncState() }
        store.isos["5"] = baseISO
        await engine.recordConflict(pageId: "5", serverUpdatedAt: serverISO, serverEditorName: "Laptop")

        let serverJSON = try JSONSerialization.data(withJSONObject:
            ["id": 5, "updated_at": serverISO, "html": server])
        router.on("GET", "/content/pages/5", [Stub(status: 200, json: String(decoding: serverJSON, as: UTF8.self))])
        router.on("PUT", "/content/pages/5", [Stub(status: 200, json: #"{"id":5,"updated_at":"\#(pushedISO)"}"#)])
        return (engine, store)
    }

    /// Gepushte Bodies (HTML + erwartete Basis).
    private func pushes() -> [(html: String, expected: String?)] {
        router.sentBodies("PUT", "/content/pages/5").compactMap { data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let html = obj["html"] as? String else { return nil }
            return (html, obj["expected_updated_at"] as? String)
        }
    }

    // MARK: Am Server gelöscht (404)

    /// Die Engine hält ihren Editor nur schwach.
    private var goneEditor: BlockMergeEditor?

    private func makeGoneEngine() async throws -> (SyncEngine, FakeStore) {
        let editor = BlockMergeEditor()
        goneEditor = editor
        let (engine, store) = try await makeEngine(local: Self.page("A lokal", "B", "C"), server: base,
                                                   editor: editor)
        store.pages["5"]?.pageName = "Szene"
        store.pages["5"]?.chapterId = 9
        let gone = [Stub(status: 404, json: #"{"error_code":"PAGE_NOT_FOUND"}"#)]
        router.on("GET", "/content/pages/5", gone)
        router.on("PUT", "/content/pages/5", gone)
        return (engine, store)
    }

    func testGonePageIsReportedAndConflictStaysUntilDecided() async throws {
        let (engine, store) = try await makeGoneEngine()

        let load = await engine.conflictContents(pageId: "5")
        XCTAssertEqual(load, .serverGone(localHtml: Self.page("A lokal", "B", "C")))
        await engine.resolveConflict(pageId: "5", keepLocal: true)

        XCTAssertEqual(engine.conflicts.map(\.pageId), ["5"], "nicht nur die Anzeige entfernen")
        XCTAssertNotNil(store.outbox["5"], "lokaler Text bleibt")
    }

    func testRecreateGonePageMovesTextToNewSection() async throws {
        let (engine, store) = try await makeGoneEngine()
        let html = Self.page("A lokal", "B", "C")
        let json = try JSONSerialization.data(withJSONObject:
            ["id": 77, "updated_at": pushedISO, "name": "Szene", "html": html, "book_id": 1])
        // Das Kapitel gibt es auch nicht mehr → zweiter Versuch auf Buchebene.
        router.on("POST", "/content/pages", [Stub(status: 400, json: #"{"error_code":"CHAPTER_NOT_IN_BOOK"}"#),
                                             Stub(status: 200, json: String(decoding: json, as: UTF8.self))])
        var removed: [String] = []

        let newId = try await engine.recreateGonePage(pageId: "5", fallbackBookId: nil) { removed.append($0) }

        XCTAssertEqual(newId, 77)
        XCTAssertEqual(removed, ["5"])
        let body = try XCTUnwrap(router.sentBodies("POST", "/content/pages").last)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(sent["html"] as? String, html)
        XCTAssertNil(sent["chapter_id"])
        XCTAssertEqual(store.pages["77"]?.html, html)
        XCTAssertEqual(store.isos["77"], pushedISO)
        XCTAssertNil(store.pages["5"])
        XCTAssertNil(store.outbox["5"])
        XCTAssertTrue(engine.conflicts.isEmpty)
        try await engine.pushOutbox()
        XCTAssertTrue(engine.conflicts.isEmpty, "der Konflikt kommt nicht zurück")
    }

    func testFailedRecreateKeepsLocalText() async throws {
        let (engine, store) = try await makeGoneEngine()
        router.on("POST", "/content/pages", [Stub(status: 403, json: "{}")])

        do {
            _ = try await engine.recreateGonePage(pageId: "5", fallbackBookId: nil) { _ in
                XCTFail("vor dem Erfolg wird nichts entfernt")
            }
            XCTFail("muss werfen")
        } catch {}

        XCTAssertEqual(store.outbox["5"]?.html, Self.page("A lokal", "B", "C"))
        XCTAssertEqual(engine.conflicts.map(\.pageId), ["5"])
    }

    func testDiscardGonePageRemovesEverything() async throws {
        let (engine, store) = try await makeGoneEngine()
        try await engine.discardGonePage(pageId: "5")
        XCTAssertNil(store.pages["5"])
        XCTAssertNil(store.outbox["5"])
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    // MARK: Frühere Fassung wiederherstellen (Stempel + 409)

    private func makeRestoreEngine() async throws -> (SyncEngine, FakeStore) {
        let editor = BlockMergeEditor()
        goneEditor = editor
        let (engine, store) = try await makeEngine(local: base, server: base, editor: editor)
        engine.clearConflict(pageId: "5")
        store.outbox["5"] = nil
        return (engine, store)
    }

    func testRestoreStampFollowsOwnPush() async throws {
        let (engine, store) = try await makeRestoreEngine()
        let stamp = await engine.prepareRestore(pageId: "5") {
            _ = try? await store.save(id: "5", html: Self.page("A'", "B", "C"), baseUpdatedAt: nil)
        }
        XCTAssertEqual(pushes().count, 1)
        XCTAssertEqual(stamp, pushedISO, "eigener Push ist kein fremder Stand")
    }

    func testRestoreStampStaysOldWhenForeignChangeArrives() async throws {
        let (engine, store) = try await makeRestoreEngine()
        let stamp = await engine.prepareRestore(pageId: "5") {
            // Der Durchlauf holt eine fremde Änderung herein.
            store.ancestors["5"] = Self.page("A''", "B", "C")
            store.isos["5"] = serverISO
        }
        XCTAssertEqual(stamp, baseISO, "nie gesehen → alter Stempel, Server meldet 409")
    }

    func testRestoreStampStaysOldAfterMergeWithForeignChange() async throws {
        let (engine, store) = try await makeRestoreEngine()
        let server = try JSONSerialization.data(withJSONObject:
            ["id": 5, "updated_at": serverISO, "html": Self.page("A", "B", "C fremd")])
        router.on("GET", "/content/pages/5", [Stub(status: 200, json: String(decoding: server, as: UTF8.self))])
        router.on("PUT", "/content/pages/5", [Stub(status: 409, json: #"{"error_code":"PAGE_CONFLICT"}"#),
                                              Stub(status: 200, json: #"{"id":5,"updated_at":"\#(pushedISO)"}"#)])
        let stamp = await engine.prepareRestore(pageId: "5") {
            _ = try? await store.save(id: "5", html: Self.page("A'", "B", "C"), baseUpdatedAt: nil)
        }
        XCTAssertEqual(store.pages["5"]?.html, Self.page("A'", "B", "C fremd"))
        XCTAssertEqual(stamp, baseISO)
    }

    func testRestoreConflictAsksAndForceOmitsStamp() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        let api = APIClient(tokenProvider: { "swd_test" }, session: URLSession(configuration: cfg))
        let revisions = PageRevisionStore(api: api) { _ in self.baseISO }
        router.on("GET", "/content/pages/5/revisions", [Stub(status: 200, json: #"{"revisions":[]}"#)])
        let path = "/content/pages/5/revisions/2/restore"
        router.on("POST", path, [Stub(status: 409, json: #"{"error_code":"PAGE_CONFLICT"}"#),
                                 Stub(status: 200, json: #"{"ok":true}"#)])
        await revisions.load(pageId: 5)

        let first = await revisions.restore(revisionId: 2)
        XCTAssertEqual(first, .conflict)
        XCTAssertEqual(revisions.phase, .loaded, "Liste bleibt stehen")
        let second = await revisions.restore(revisionId: 2, force: true)
        XCTAssertEqual(second, .restored)

        let bodies = router.sentBodies("POST", path).map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(bodies.filter { $0.contains(baseISO) }.count, 1, "erzwungen = ohne Stempel")
    }

    func testRestoreIsBlockedWhenPrepareUncoversConflict() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        let api = APIClient(tokenProvider: { "swd_test" }, session: URLSession(configuration: cfg))
        var conflicted = false
        let revisions = PageRevisionStore(api: api, prepare: { _ in conflicted = true; return nil },
                                          hasOpenConflict: { _ in conflicted })
        router.on("GET", "/content/pages/5/revisions", [Stub(status: 200, json: #"{"revisions":[]}"#)])
        let path = "/content/pages/5/revisions/2/restore"
        router.on("POST", path, [Stub(status: 200, json: "unberührt"), Stub(status: 200, json: #"{"ok":true}"#)])
        await revisions.load(pageId: 5)

        for force in [false, true] {
            let outcome = await revisions.restore(revisionId: 2, force: force)
            XCTAssertEqual(outcome, .syncConflict)
        }
        XCTAssertEqual(router.next(method: "POST", path: path)?.json, "unberührt", "kein Restore-Request")
        XCTAssertEqual(revisions.phase, .loaded)
    }

    // MARK: „Mein Stand"

    func testKeepLocalKeepsServerOnlyChanges() async throws {
        let editor = BlockMergeEditor()
        let (engine, store) = try await makeEngine(local: Self.page("A'", "B", "C"),
                                                   server: Self.page("A''", "B", "C''"), editor: editor)

        await engine.resolveConflict(pageId: "5", keepLocal: true)

        let expected = Self.page("A'", "B", "C''")
        XCTAssertEqual(pushes().map(\.html), [expected], "Kollision lokal, Absatz C vom Server bleibt")
        XCTAssertEqual(pushes().first?.expected, serverISO, "gegen den frischen Server-Stand gepusht")
        let ancestor = try await store.serverBaseHtml(id: "5")
        XCTAssertEqual(ancestor, expected, "Basis = tatsächlich gepushtes HTML")
        XCTAssertEqual(store.pages["5"]?.html, expected, "Spiegel trägt den gepushten Stand")
        XCTAssertEqual(store.isos["5"], pushedISO)
        let pending = try await store.pendingOutbox()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testKeepLocalReloadsOpenPageWithPushedState() async throws {
        let editor = BlockMergeEditor()
        editor.openPageId = "5"
        let (engine, _) = try await makeEngine(local: Self.page("A'", "B", "C"),
                                               server: Self.page("A''", "B", "C''"), editor: editor)

        await engine.resolveConflict(pageId: "5", keepLocal: true)

        XCTAssertEqual(editor.reloaded, [Self.page("A'", "B", "C''")])
    }

    func testDeclinedReloadMakesLocalStateTheAncestor() async throws {
        let editor = BlockMergeEditor()
        editor.openPageId = "5"
        editor.declineReload = true   // inzwischen getippt
        let local = Self.page("A'", "B", "C")
        let (engine, store) = try await makeEngine(local: local,
                                                   server: Self.page("A''", "B", "C''"), editor: editor)

        await engine.resolveConflict(pageId: "5", keepLocal: true)

        let ancestor = try await store.serverBaseHtml(id: "5")
        XCTAssertEqual(ancestor, local, "Editor trägt noch den lokalen Stand → er ist der Ancestor")
        XCTAssertEqual(store.isos["5"], serverISO,
                       "ISO-Basis bleibt alt → nächster Push merged per 409")
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    // MARK: „Server-Stand"

    func testKeepServerWithOnlyCollidingLocalChangeAdoptsServer() async throws {
        let editor = BlockMergeEditor()
        let server = Self.page("A''", "B", "C''")
        let (engine, store) = try await makeEngine(local: Self.page("A'", "B", "C"),
                                                   server: server, editor: editor)

        await engine.resolveConflict(pageId: "5", keepLocal: false)

        XCTAssertTrue(pushes().isEmpty, "nichts Lokales ohne Kollision → kein PUT")
        XCTAssertEqual(store.pages["5"]?.html, server)
        let ancestor = try await store.serverBaseHtml(id: "5")
        XCTAssertEqual(ancestor, server)
        let pending = try await store.pendingOutbox()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testKeepServerKeepsLocalOnlyChanges() async throws {
        let editor = BlockMergeEditor()
        let (engine, store) = try await makeEngine(local: Self.page("A'", "B'", "C"),
                                                   server: Self.page("A''", "B", "C''"), editor: editor)

        await engine.resolveConflict(pageId: "5", keepLocal: false)

        let expected = Self.page("A''", "B'", "C''")
        XCTAssertEqual(pushes().map(\.html), [expected], "Kollision Server, lokales B' bleibt")
        let ancestor = try await store.serverBaseHtml(id: "5")
        XCTAssertEqual(ancestor, expected, "Basis = tatsächlich gepushtes HTML")
        XCTAssertEqual(store.pages["5"]?.html, expected)
        let pending = try await store.pendingOutbox()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    // MARK: Rückfall auf „alles oder nichts"

    func testWithoutBaseKeepLocalForcePushesRawLocal() async throws {
        let editor = BlockMergeEditor()
        let local = Self.page("A'", "B", "C")
        let (engine, store) = try await makeEngine(local: local, server: Self.page("A''", "B", "C''"),
                                                   editor: editor, withBase: false)

        await engine.resolveConflict(pageId: "5", keepLocal: true)

        XCTAssertEqual(editor.mergeCalls, 0, "ohne Ancestor kein Merge")
        XCTAssertEqual(pushes().map(\.html), [local], "Force-Push des rohen lokalen Stands")
        let ancestor = try await store.serverBaseHtml(id: "5")
        XCTAssertEqual(ancestor, local)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testWithoutBaseKeepServerAdoptsServer() async throws {
        let editor = BlockMergeEditor()
        let server = Self.page("A''", "B", "C''")
        let (engine, store) = try await makeEngine(local: Self.page("A'", "B'", "C"), server: server,
                                                   editor: editor, withBase: false)

        await engine.resolveConflict(pageId: "5", keepLocal: false)

        XCTAssertTrue(pushes().isEmpty)
        XCTAssertEqual(store.pages["5"]?.html, server)
        let pending = try await store.pendingOutbox()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testThrowingMergeFallsBackToForcePush() async throws {
        let editor = BlockMergeEditor()
        editor.mergeError = BridgeError.mergeTimedOut
        let local = Self.page("A'", "B", "C")
        let (engine, store) = try await makeEngine(local: local, server: Self.page("A''", "B", "C''"),
                                                   editor: editor)

        await engine.resolveConflict(pageId: "5", keepLocal: true)

        XCTAssertEqual(pushes().map(\.html), [local])
        let ancestor = try await store.serverBaseHtml(id: "5")
        XCTAssertEqual(ancestor, local)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testThrowingMergeFallsBackToAdoptServer() async throws {
        let editor = BlockMergeEditor()
        editor.mergeError = BridgeError.mergeFailed
        let server = Self.page("A''", "B", "C''")
        let (engine, store) = try await makeEngine(local: Self.page("A'", "B'", "C"), server: server,
                                                   editor: editor)

        await engine.resolveConflict(pageId: "5", keepLocal: false)

        XCTAssertTrue(pushes().isEmpty)
        XCTAssertEqual(store.pages["5"]?.html, server)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }
}
