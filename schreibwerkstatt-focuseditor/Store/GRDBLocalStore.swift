//
//  GRDBLocalStore.swift
//  schreibwerkstatt-focuseditor
//
//  GRDB/SQLite-Implementierung des `LocalStore` — der app-weite, persistente
//  Spiegel. Gleiche Outbox-/Basis-Semantik wie der Ersatzspeicher
//  (`InMemoryLocalStore`).
//
//  DB-I/O läuft über die async-APIs des `DatabasePool` (WAL): Lesen (Picker,
//  Suche) wartet nicht auf einen laufenden Pull oder den Index-Aufbau, und die
//  @MainActor-Methoden suspendieren nur. Schema und Migrationen liegen in
//  GRDBLocalStore+Schema.swift.
//

import Foundation
import GRDB
import os

@MainActor
final class GRDBLocalStore: LocalStore {
    /// `var`, weil ein Server-Wechsel die zugrundeliegende DB in-place tauscht
    /// (Objekt-Identität bleibt erhalten → die Bridge-Referenz bleibt gültig).
    private var db: DatabasePool
    /// Fester Pfad-Override (Tests). `nil` → Per-Server-Standardort.
    private let fixedURL: URL?
    /// Nachtragen abgeleiteter Werte im Hintergrund (s. `startMaintenance`).
    private var maintenance: Task<Void, Never>?

    /// Öffnet (oder legt an) die SQLite-Datei und führt die Migrationen aus.
    /// `url == nil` → Per-Server-Standardort im Application-Support-Verzeichnis.
    init(url: URL? = nil) throws {
        self.fixedURL = url
        db = try Self.open(url ?? Self.defaultURL())
        startMaintenance()
    }

    /// Wechselt den Spiegel auf den aktuell konfigurierten Server (Per-Server-
    /// Namespace). In-Place: die Objekt-Identität bleibt erhalten. Bei festem
    /// Pfad-Override (Tests) ein No-op.
    func switchToCurrentServer() async throws {
        guard fixedURL == nil else { return }
        let next = try Self.open(Self.defaultURL())
        let old = db
        maintenance?.cancel()
        db = next
        startMaintenance()
        // Offene Zugriffe des alten Servers laufen noch zu Ende.
        Task.detached { try? old.close() }
    }

    private static func open(_ url: URL) throws -> DatabasePool {
        let pool = try DatabasePool(path: url.path)
        // GRDB stellt im WAL-Modus `synchronous = NORMAL` ein — dann können nach
        // einem Stromausfall die letzten Commits fehlen. Ein Save muss halten.
        try pool.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = FULL") }
        try migrator.migrate(pool)
        return pool
    }

    // MARK: - Abgeleitete Werte (Titel, Volltext-Index, Zählwerte)

    /// Führt den FTS-Eintrag (Picker-Inhaltssuche) und die Zählwerte nach — in
    /// derselben Transaktion wie der Text, damit nichts auseinanderdriftet.
    /// `nonisolated`, da im DB-Writer-Thread aufgerufen.
    nonisolated private static func upsertDerived(_ db: Database, id: String, html: String, pageName: String?) throws {
        try upsertSearchIndex(db, id: id, html: html, pageName: pageName)
        let stats = PageMetrics.counts(html: html)
        try db.execute(sql: "UPDATE page SET charCount = ?, wordCount = ? WHERE id = ?",
                       arguments: [stats.chars, stats.words, id])
    }

    /// Der FTS-Eintrag trägt die `rowid` der Seite: Löschen und Ersetzen treffen
    /// ihn direkt. `id` ist UNINDEXED — die Suche danach läse den ganzen Index.
    /// Darum nie `VACUUM`: `page` hat einen Text-Schlüssel, ihre rowids wären danach neu.
    nonisolated private static func upsertSearchIndex(_ db: Database, id: String, html: String, pageName: String?) throws {
        guard let rowid = try pageRowID(db, id: id) else { return }
        try db.execute(sql: "DELETE FROM page_fts WHERE rowid = ?", arguments: [rowid])
        try db.execute(sql: "INSERT INTO page_fts (rowid, id, content) VALUES (?, ?, ?)",
                       arguments: [rowid, id, PageText.plain(html: html, pageName: pageName)])
    }

    nonisolated private static func pageRowID(_ db: Database, id: String) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT rowid FROM page WHERE id = ?", arguments: [id])
    }

    /// Entfernt Seite und Index-Eintrag (die Basis hängt als Spalte an der Seite).
    nonisolated private static func deletePageRow(_ db: Database, id: String) throws {
        if let rowid = try pageRowID(db, id: id) {
            try db.execute(sql: "DELETE FROM page_fts WHERE rowid = ?", arguments: [rowid])
        }
        _ = try StoredPage.deleteOne(db, key: id)
    }

    /// Trägt Index, Zählwerte und Titel nach, wo sie fehlen: nach einer Migration
    /// (die den Index leert) oder einem Drift. Im Hintergrund und in Häppchen —
    /// der Start wartet nicht darauf, und ein Save kommt jederzeit dazwischen. Bis
    /// zum Ende findet die Inhaltssuche noch nicht alles.
    private func startMaintenance() {
        maintenance = Task.detached(priority: .utility) { [db] in
            do {
                try await db.write { db in
                    try db.execute(sql: """
                        DELETE FROM page_fts WHERE rowid IN (
                            SELECT id FROM page_fts_docsize EXCEPT SELECT rowid FROM page)
                        """)
                }
                while !Task.isCancelled {
                    let done = try await db.write { try Self.deriveNextBatch($0) }
                    if done { return }
                }
            } catch is CancellationError {
                // Serverwechsel: der nächste Start trägt den Rest nach.
            } catch {
                AppLog.store.error("Index-/Zählwert-Nachtrag abgebrochen: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    nonisolated private static func deriveNextBatch(_ db: Database) throws -> Bool {
        let rows = try Row.fetchAll(db, sql: """
            SELECT p.id, p.html, p.pageName FROM page p
            LEFT JOIN page_fts_docsize d ON d.id = p.rowid
            WHERE d.id IS NULL OR p.charCount IS NULL LIMIT 100
            """)
        for row in rows {
            let id: String = row["id"], html: String = row["html"]
            if let title = PageTitle.derive(from: html) {
                try db.execute(sql: "UPDATE page SET title = ? WHERE id = ?", arguments: [title, id])
            }
            try upsertDerived(db, id: id, html: html, pageName: row["pageName"])
        }
        return rows.isEmpty
    }

    #if DEBUG
    /// Test-Helfer: wartet den Hintergrund-Nachtrag ab.
    func waitForMaintenance() async { await maintenance?.value }
    #endif

    /// Baut aus freier Nutzereingabe eine sichere FTS5-MATCH-Query: jedes Token
    /// als quotiertes Präfix (`"wort"*`), per implizitem AND verknüpft. Das Quoting
    /// (innere `"` verdoppelt) schützt vor FTS5-Syntaxfehlern bei Sonderzeichen;
    /// `nil`, wenn nichts Sinnvolles übrig bleibt.
    nonisolated private static func ftsQuery(_ raw: String) -> String? {
        let tokens = raw
            .split(whereSeparator: { $0.isWhitespace })
            .map { $0.replacingOccurrences(of: "\"", with: "\"\"") }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    // MARK: - Lesen

    func page(id: String) async throws -> StoredPage? {
        try await self.db.read { db in
            try StoredPage.fetchOne(db, key: id)
        }
    }

    func list(bookId: Int?) async throws -> [PageSummary] {
        // Schlanke Übersicht ohne HTML-Body → nur die Picker-Spalten selektieren.
        let columns = "id, title, pageName, bookId, chapterId, updatedAt"
        return try await self.db.read { db in
            if let bookId {
                return try PageSummary.fetchAll(
                    db,
                    sql: "SELECT \(columns) FROM page WHERE bookId = ? ORDER BY updatedAt DESC",
                    arguments: [bookId])
            }
            return try PageSummary.fetchAll(
                db,
                sql: "SELECT \(columns) FROM page ORDER BY updatedAt DESC")
        }
    }

    func searchContent(query: String, bookId: Int?) async throws -> [String] {
        guard let match = Self.ftsQuery(query) else { return [] }
        return try await self.db.read { db in
            // Nach `rank` (FTS5-Relevanz) sortiert, auf den Buch-Spiegel skopiert.
            // LIMIT als defensive Schranke gegen Riesentreffer bei sehr kurzen
            // Präfixen — der Picker zeigt ohnehin eine gefilterte Liste.
            if let bookId {
                return try String.fetchAll(db, sql: """
                    SELECT f.id FROM page_fts f JOIN page p ON p.id = f.id
                    WHERE f.content MATCH ? AND p.bookId = ?
                    ORDER BY rank LIMIT 500
                    """, arguments: [match, bookId])
            }
            return try String.fetchAll(db, sql: """
                SELECT f.id FROM page_fts f
                WHERE f.content MATCH ?
                ORDER BY rank LIMIT 500
                """, arguments: [match])
        }
    }

    func pageStats(bookId: Int?) async throws -> [String: PageStats] {
        try await self.db.read { db in
            // Ohne HTML-Body — nur die drei Zahlen-Spalten (der Picker fragt das
            // für ALLE Seiten des Buchs ab). `charCount IS NULL` (noch nicht
            // gerechnet) fällt raus, damit der Picker „—" zeigt statt einer 0,
            // die „Seite ist leer" behaupten würde.
            let rows: [Row]
            if let bookId {
                rows = try Row.fetchAll(db, sql: """
                    SELECT id, charCount, wordCount FROM page
                    WHERE bookId = ? AND charCount IS NOT NULL
                    """, arguments: [bookId])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT id, charCount, wordCount FROM page WHERE charCount IS NOT NULL
                    """)
            }
            var out: [String: PageStats] = [:]
            out.reserveCapacity(rows.count)
            for row in rows {
                let id: String = row["id"]
                out[id] = PageStats(chars: row["charCount"] ?? 0, words: row["wordCount"] ?? 0)
            }
            return out
        }
    }

    func pendingOutbox() async throws -> [OutboxEntry] {
        try await self.db.read { db in
            try OutboxEntry
                .order(Column("queuedAt").asc)
                .fetchAll(db)
        }
    }

    func outboxEntry(id: String) async throws -> OutboxEntry? {
        try await self.db.read { try OutboxEntry.fetchOne($0, key: id) }
    }

    func pendingPageIds() async throws -> Set<String> {
        try await self.db.read { try String.fetchSet($0, sql: "SELECT pageId FROM outbox") }
    }

    func pendingCount() async throws -> Int {
        try await self.db.read { try OutboxEntry.fetchCount($0) }
    }

    // MARK: - Schreiben (local-first)

    func save(id: String, html: String, baseUpdatedAt: Double?) async throws -> StoredPage {
        let now = Self.nowMillis()
        return try await self.db.write { db in
            let existing = try StoredPage.fetchOne(db, key: id)
            // No-op-Guard: ist das HTML byte-identisch zum bereits gespeicherten Stand,
            // erzeugt der Save KEINEN Outbox-Eintrag (und bumpt updatedAt nicht). Der
            // Editor-Autosave feuert entprellt auch ohne echte Inhaltsänderung (Timer,
            // Fokuswechsel, Cursor-Bewegung) — ohne diesen Guard ginge dafür jedes Mal
            // ein redundanter Push raus (Server bumpt updated_at → Pull echot zurück).
            // Liegt bereits ein ungepushter Eintrag vor, trägt er per Upsert dasselbe
            // HTML, ist also ebenfalls unberührt. (Datenverlust-Schutz: wir verwerfen
            // nichts, wir überspringen nur einen inhaltsgleichen Schreibvorgang.)
            if let existing, existing.html == html { return existing }
            // Basis übernehmen: explizit übergebene Basis gewinnt, sonst bisherige behalten.
            let base = baseUpdatedAt ?? existing?.baseUpdatedAt
            let title = PageTitle.derive(from: html) ?? existing?.title
            // Buch-/Kapitel-Zuordnung bleibt erhalten (lokaler Save ändert nur Inhalt).
            let page = StoredPage(id: id,
                                  html: html,
                                  title: title,
                                  pageName: existing?.pageName,
                                  bookId: existing?.bookId,
                                  chapterId: existing?.chapterId,
                                  updatedAt: now,
                                  baseUpdatedAt: base)
            try page.save(db)

            // Outbox: einen Eintrag pro Seite (save = upsert auf pageId). Ersetzt er
            // einen älteren, erbt er dessen unbestätigte Save-Kennungen.
            let previous = try OutboxEntry.fetchOne(db, key: id)
            let entry = OutboxEntry.queued(pageId: id, html: html, baseUpdatedAt: base, queuedAt: now,
                                           replacing: previous)
            try entry.save(db)
            // Volltext-Index + Zählwerte nachführen (selbe Transaktion → kein Drift).
            try Self.upsertDerived(db, id: id, html: html, pageName: page.pageName)
            return page
        }
    }

    func restore(_ text: RescuedText) async throws {
        let now = Self.nowMillis()
        try await self.db.write { db in
            let existing = try StoredPage.fetchOne(db, key: text.pageId)
            let pending = try OutboxEntry.fetchOne(db, key: text.pageId)
            guard !text.isObsolete(existing: existing, pending: pending) else { return }
            let page = text.page(over: existing, updatedAt: now)
            try page.save(db)
            try text.outboxEntry(replacing: pending, queuedAt: now).save(db)
            try db.execute(sql: "UPDATE page SET serverBaseISO = ?, serverBaseHtml = ? WHERE id = ?",
                           arguments: [text.base.iso, text.base.ancestor, page.id])
            try Self.upsertDerived(db, id: page.id, html: page.html, pageName: page.pageName)
        }
    }

    @discardableResult
    func markPushed(_ entry: OutboxEntry, stamp: ServerStamp) async throws -> Bool {
        let id = entry.pageId
        return try await self.db.write { db in
            let current = try OutboxEntry.fetchOne(db, key: id)
            let acknowledged = current?.queuedAt == entry.queuedAt
            if acknowledged {
                try current?.delete(db)
            } else if var successor = current {
                successor = successor.forgetting(entry.sentUnconfirmedIds + [entry.saveId])
                successor.baseUpdatedAt = stamp.millis
                try successor.update(db)
            }
            // Inhalt/updatedAt bleiben unangetastet.
            try db.execute(sql: """
                UPDATE page SET baseUpdatedAt = ?, serverBaseISO = ?, serverBaseHtml = ? WHERE id = ?
                """, arguments: [stamp.millis, stamp.iso, entry.html, id])
            return acknowledged
        }
    }

    @discardableResult
    func applyMergedPush(_ entry: OutboxEntry, html: String, stamp: ServerStamp) async throws -> Bool {
        let id = entry.pageId
        return try await self.db.write { db in
            guard let current = try OutboxEntry.fetchOne(db, key: id), current.queuedAt == entry.queuedAt else {
                try db.execute(sql: "UPDATE page SET serverBaseHtml = ? WHERE id = ?",
                               arguments: [entry.html, id])
                return false
            }
            try current.delete(db)
            try Self.writeServerPage(db, ServerPage(id: id, html: html, stamp: stamp))
            return true
        }
    }

    func markSaveIdSent(pageId: String, queuedAt: Double) async throws -> OutboxEntry? {
        try await self.db.write { db in
            guard let entry = try OutboxEntry.fetchOne(db, key: pageId), entry.queuedAt == queuedAt else {
                return nil
            }
            let sent = entry.markingSent()
            try sent.update(db)
            return sent
        }
    }

    func forgetSaveIds(_ ids: [String], pageId: String) async throws {
        try await self.db.write { db in
            guard let entry = try OutboxEntry.fetchOne(db, key: pageId) else { return }
            try entry.forgetting(ids).update(db)
        }
    }

    // MARK: - Server-Stand übernehmen

    func applyServerPage(_ page: ServerPage) async throws {
        try await self.db.write { try Self.writeServerPage($0, page) }
    }

    @discardableResult
    func applyServerPageIfClean(_ page: ServerPage) async throws -> Bool {
        try await self.db.write { db in
            if try OutboxEntry.exists(db, key: page.id) { return false }
            try Self.writeServerPage(db, page)
            return true
        }
    }

    func adoptServerPage(_ page: ServerPage, replacing queuedAt: Double?) async throws -> Bool {
        try await self.db.write { db in
            let current = try OutboxEntry.fetchOne(db, key: page.id)
            guard current?.queuedAt == queuedAt else { return false }
            try current?.delete(db)
            try Self.writeServerPage(db, page)
            return true
        }
    }

    func renamePage(id: String, name: String, stamp: ServerStamp, serverHtml: String?) async throws {
        try await self.db.write { db in
            try db.execute(sql: "UPDATE page SET pageName = ? WHERE id = ?", arguments: [name, id])
            guard let page = try StoredPage.fetchOne(db, key: id) else { return }
            try Self.upsertSearchIndex(db, id: id, html: page.html, pageName: name)
            // Ohne bekannten Ancestor oder Server-Text greift der Vergleich nie.
            try db.execute(sql: """
                UPDATE page SET serverBaseISO = ?, baseUpdatedAt = ? WHERE id = ? AND serverBaseHtml = ?
                """, arguments: [stamp.iso, stamp.millis, id, serverHtml])
        }
    }

    /// Schreibt Seite, abgeleitete Werte und Push-Basis. `nonisolated`, weil GRDB
    /// die Closure im DB-Writer-Thread ausführt.
    nonisolated private static func writeServerPage(_ db: Database, _ page: ServerPage) throws {
        let existing = try StoredPage.fetchOne(db, key: page.id)
        let row = StoredPage(id: page.id,
                             html: page.html,
                             title: PageTitle.derive(from: page.html) ?? existing?.title,
                             pageName: page.pageName ?? existing?.pageName,
                             bookId: page.bookId ?? existing?.bookId,
                             chapterId: page.chapterId ?? existing?.chapterId,
                             updatedAt: page.stamp.millis,
                             baseUpdatedAt: page.stamp.millis)
        try row.save(db)
        try db.execute(sql: "UPDATE page SET serverBaseISO = ?, serverBaseHtml = ? WHERE id = ?",
                       arguments: [page.stamp.iso, page.html, page.id])
        try upsertDerived(db, id: page.id, html: page.html, pageName: row.pageName)
    }

    /// Übernimmt ungepushten Text aus dem Ersatzspeicher (alles in EINER
    /// Transaktion), samt der MITGEBRACHTEN Push-Basis (ISO + Ancestor), auch wenn
    /// der Spiegel weiter ist — wie `restore`. Mit der hiesigen ISO-Basis ginge ein
    /// zurückgestellter Text nach dem Push der hiesigen Fassung ohne 409 durch und
    /// überschriebe sie. So läuft der Push bei bewegtem Server in 409 → Merge.
    ///
    /// Hat die Seite hier schon eine eigene ungepushte Änderung, sind es zwei
    /// lokale Fassungen — dann bleibt die hiesige unangetastet und der Eintrag im
    /// zurückgegebenen Rest: der nächste Start versucht es erneut, sobald die
    /// hiesige gepusht ist. Der Rest gehört zurück in die Datei.
    func importFallback(_ snapshot: FallbackSnapshot) async throws -> FallbackSnapshot {
        try await self.db.write { db in
            var rest = FallbackSnapshot(pages: [], outbox: [], ancestors: [:], baseISOs: [:])
            for entry in snapshot.outbox {
                let source = snapshot.pages.first { $0.id == entry.pageId }
                let ancestor = snapshot.ancestors?[entry.pageId]
                let baseISO = snapshot.baseISOs?[entry.pageId]
                let pending = try OutboxEntry.fetchOne(db, key: entry.pageId)
                if let pending {
                    guard pending.html != entry.html else { continue }
                    rest.outbox.append(entry)
                    if let source { rest.pages.append(source) }
                    rest.ancestors?[entry.pageId] = ancestor
                    rest.baseISOs?[entry.pageId] = baseISO
                    continue
                }
                let existing = try StoredPage.fetchOne(db, key: entry.pageId)
                if existing?.html == entry.html { continue }
                let page = StoredPage(id: entry.pageId,
                                      html: entry.html,
                                      title: PageTitle.derive(from: entry.html) ?? existing?.title,
                                      pageName: existing?.pageName ?? source?.pageName,
                                      bookId: existing?.bookId ?? source?.bookId,
                                      chapterId: existing?.chapterId ?? source?.chapterId,
                                      updatedAt: entry.queuedAt,
                                      baseUpdatedAt: entry.baseUpdatedAt)
                try page.save(db)
                try entry.save(db)
                try Self.upsertDerived(db, id: page.id, html: page.html, pageName: page.pageName)
                // Ohne mitgebrachten Ancestor (Alt-Datei) keinen falschen stehen
                // lassen: dann entscheidet der Nutzer in der Konflikt-Ansicht. Ohne
                // ISO-Basis ebenso NULL: `repairStalledSyncBases` vergleicht dann
                // mit `baseUpdatedAt` und merged bei bewegtem Server.
                try db.execute(sql: "UPDATE page SET serverBaseISO = ?, serverBaseHtml = ? WHERE id = ?",
                               arguments: [baseISO, ancestor, page.id])
            }
            return rest
        }
    }

    // MARK: - Push-Basis

    func syncBase(id: String) async throws -> SyncBase {
        try await self.db.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT serverBaseISO, serverBaseHtml FROM page WHERE id = ?",
                                       arguments: [id])
            return SyncBase(iso: row?["serverBaseISO"], ancestor: row?["serverBaseHtml"])
        }
    }

    func serverBaseISOs(ids: [String]) async throws -> [String: String] {
        try await self.db.read { db in
            // In Blöcken: SQLite begrenzt die Zahl der Platzhalter je Anweisung.
            var out: [String: String] = [:]
            for start in stride(from: 0, to: ids.count, by: 500) {
                let block = Array(ids[start..<min(start + 500, ids.count)])
                let marks = databaseQuestionMarks(count: block.count)
                for row in try Row.fetchAll(db, sql: """
                    SELECT id, serverBaseISO FROM page WHERE serverBaseISO IS NOT NULL AND id IN (\(marks))
                    """, arguments: StatementArguments(block)) {
                    let id: String = row["id"]
                    out[id] = row["serverBaseISO"]
                }
            }
            return out
        }
    }

    func setSyncBase(_ base: SyncBase, id: String) async throws {
        try await self.db.write { db in
            try db.execute(sql: "UPDATE page SET serverBaseISO = ?, serverBaseHtml = ? WHERE id = ?",
                           arguments: [base.iso, base.ancestor, id])
            guard base.iso == nil else { return }
            // Basis unbekannt → auch der Epoch-Stempel darf keine behaupten, sonst
            // hielte `repairStalledSyncBases` den Server für unverändert.
            try db.execute(sql: "UPDATE page SET baseUpdatedAt = NULL WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE outbox SET baseUpdatedAt = NULL WHERE pageId = ?", arguments: [id])
        }
    }

    func clearServerBaseISO(id: String) async throws {
        try await self.db.write { db in
            try db.execute(sql: "UPDATE page SET serverBaseISO = NULL WHERE id = ?", arguments: [id])
        }
    }

    func clearAllServerBaseISOs() async throws {
        try await self.db.write { try $0.execute(sql: "UPDATE page SET serverBaseISO = NULL") }
    }

    func importLegacyBases(isos: [String: String], ancestors: [String: String]) async throws {
        try await self.db.write { db in
            for (column, values) in [("serverBaseISO", isos), ("serverBaseHtml", ancestors)] {
                let update = try db.makeStatement(sql: """
                    UPDATE page SET \(column) = ? WHERE id = ? AND \(column) IS NULL
                    """)
                for (id, value) in values { try update.execute(arguments: [value, id]) }
            }
        }
    }

    // MARK: - Löschen & Zuordnung

    func deletePage(id: String) async throws {
        try await self.db.write { db in
            try Self.deletePageRow(db, id: id)
            _ = try OutboxEntry.deleteOne(db, key: id)
        }
    }

    @discardableResult
    func deletePageIfClean(id: String) async throws -> Bool {
        try await self.db.write { db in
            if try OutboxEntry.exists(db, key: id) { return false }
            try Self.deletePageRow(db, id: id)
            return true
        }
    }

    func pageIdsWithoutBook() async throws -> [String] {
        try await self.db.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM page WHERE bookId IS NULL")
        }
    }

    func assignBook(pageId: String, bookId: Int, chapterId: Int?) async throws {
        try await self.db.write { db in
            // Nur Metadaten korrigieren — Inhalt/Stempel bleiben unangetastet.
            guard var page = try StoredPage.fetchOne(db, key: pageId) else { return }
            page.bookId = bookId
            if let chapterId { page.chapterId = chapterId }
            try page.update(db)
        }
    }

    // MARK: - Hilfen

    /// Epoch-Millisekunden — gleiche Einheit wie `Date.now()` in der WebView.
    private static func nowMillis() -> Double {
        Date().timeIntervalSince1970 * 1000
    }

    /// Standard-DB-Pfad: Application Support / schreibwerkstatt-focuseditor /
    /// servers/<slug>/localstore.sqlite (Per-Server-Namespace). Migriert eine
    /// evtl. noch global abgelegte Alt-DB einmalig in den aktuellen Namespace.
    private static func defaultURL() throws -> URL {
        AppSupport.migrateLegacyFileIfNeeded(named: "localstore.sqlite")
        return AppSupport.serverDir().appendingPathComponent("localstore.sqlite")
    }
}

// MARK: - GRDB-Record-Konformität
//
// Die Domänen-Typen sind bereits Codable; GRDB leitet Fetch/Persist daraus ab.
// Spaltennamen == Property-Namen (siehe Migration oben).

extension StoredPage: nonisolated FetchableRecord, nonisolated PersistableRecord {
    nonisolated static let databaseTableName = "page"
}

extension OutboxEntry: nonisolated FetchableRecord, nonisolated PersistableRecord {
    nonisolated static let databaseTableName = "outbox"
}

extension PageSummary: nonisolated FetchableRecord {}
