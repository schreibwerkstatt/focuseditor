//
//  InMemoryLocalStore.swift
//  schreibwerkstatt-focuseditor
//
//  Ersatzspeicher (In-Memory + JSON-Snapshot) für den Fall, dass sich die
//  SQLite-Datenbank nicht öffnen lässt.
//

import Foundation
import OSLog

/// Springt ein, wenn sich die Datenbank nicht öffnen lässt: hält alles im
/// Speicher und schreibt nach jeder Mutation einen JSON-Snapshot. Der nächste
/// normale Start holt ungepushten Text daraus in die Datenbank
/// (`GRDBLocalStore.importFallback`).
@MainActor
final class InMemoryLocalStore: LocalStore {
    private var pages: [String: StoredPage] = [:]
    private var outbox: [OutboxEntry] = []
    /// Push-Basis je Seite. Der Ancestor (volles HTML) steht im Snapshot nur für
    /// Seiten mit offener Outbox: die Übernahme in die Datenbank braucht ihn für
    /// den 3-Wege-Merge.
    private var bases: [String: SyncBase] = [:]

    private var snapshotURL: URL

    init() {
        AppSupport.migrateLegacyFileIfNeeded(named: FallbackSnapshot.filename)
        self.snapshotURL = AppSupport.serverDir().appendingPathComponent(FallbackSnapshot.filename)
        loadSnapshot()
    }

    /// Fester Ablageort (Tests).
    init(snapshotURL: URL) {
        self.snapshotURL = snapshotURL
        loadSnapshot()
    }

    /// Server-Wechsel: in-place auf den Namespace des aktuellen Servers
    /// umschalten (Speicher leeren + Snapshot des neuen Servers laden).
    func switchToCurrentServer() async throws {
        AppSupport.migrateLegacyFileIfNeeded(named: FallbackSnapshot.filename)
        snapshotURL = AppSupport.serverDir().appendingPathComponent(FallbackSnapshot.filename)
        pages = [:]
        outbox = []
        bases = [:]
        loadSnapshot()
    }

    func page(id: String) async throws -> StoredPage? {
        pages[id]
    }

    func list(bookId: Int?) async throws -> [PageSummary] {
        pages.values
            .filter { bookId == nil || $0.bookId == bookId }
            .map { PageSummary(id: $0.id,
                               title: $0.title,
                               pageName: $0.pageName,
                               bookId: $0.bookId,
                               chapterId: $0.chapterId,
                               updatedAt: $0.updatedAt) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func save(id: String, html: String, baseUpdatedAt: Double?) async throws -> StoredPage {
        // Inhaltsgleich → kein neuer Push (wie `GRDBLocalStore.save`).
        if let same = pages[id], same.html == html { return same }
        let now = nowMillis()
        // Basis übernehmen: explizit übergebene Basis gewinnt, sonst bisherige behalten.
        let base = baseUpdatedAt ?? pages[id]?.baseUpdatedAt
        let title = PageTitle.derive(from: html) ?? pages[id]?.title
        // Buch-Zuordnung bleibt erhalten (lokaler Save ändert nur Inhalt).
        let existing = pages[id]
        let outboxBefore = outbox
        let page = StoredPage(id: id,
                              html: html,
                              title: title,
                              pageName: existing?.pageName,
                              bookId: existing?.bookId,
                              chapterId: existing?.chapterId,
                              updatedAt: now,
                              baseUpdatedAt: base)
        pages[id] = page

        // Outbox: einen Eintrag pro Seite vorhalten (jüngster Stand gewinnt).
        let old = outbox.first { $0.pageId == id }
        outbox.removeAll { $0.pageId == id }
        outbox.append(.queued(pageId: id, html: html, baseUpdatedAt: base, queuedAt: now, replacing: old))

        // Nicht auf der Platte = nicht gespeichert: werfen, damit der Warn-Banner
        // erscheint und der Editor die Seite nicht als sauber behandelt.
        do {
            try writeSnapshot()
        } catch {
            pages[id] = existing
            outbox = outboxBefore
            throw error
        }
        return page
    }

    func restore(_ text: RescuedText) async throws {
        let id = text.pageId
        let before = (pages[id], outbox, bases[id])
        let pending = outbox.first { $0.pageId == id }
        guard !text.isObsolete(existing: pages[id], pending: pending) else { return }
        let now = nowMillis()
        pages[id] = text.page(over: pages[id], updatedAt: now)
        outbox.removeAll { $0.pageId == id }
        outbox.append(text.outboxEntry(replacing: pending, queuedAt: now))
        bases[id] = text.base
        do {
            try writeSnapshot()
        } catch {
            (pages[id], outbox, bases[id]) = before
            throw error
        }
    }

    func searchContent(query: String, bookId: Int?) async throws -> [String] {
        // Einfache UND-Substring-Suche über den Klartext — der In-Memory-Spiegel
        // ist nur der Notbehelf; die echte FTS lebt im GRDB-Spiegel.
        let terms = query.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !terms.isEmpty else { return [] }
        return pages.values
            .filter { bookId == nil || $0.bookId == bookId }
            .filter { page in
                let hay = PageText.plain(html: page.html, pageName: page.pageName).lowercased()
                return terms.allSatisfy { hay.contains($0) }
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map(\.id)
    }

    func pageStats(bookId: Int?) async throws -> [String: PageStats] {
        // Notbehelf → beim Lesen rechnen. Der GRDB-Spiegel hält die
        // Zählwerte als Spalten (beim Schreiben gepflegt), weil dort Tausende
        // Seiten liegen können.
        var out: [String: PageStats] = [:]
        for page in pages.values where bookId == nil || page.bookId == bookId {
            out[page.id] = PageMetrics.counts(html: page.html)
        }
        return out
    }

    // MARK: Outbox

    func pendingOutbox() async throws -> [OutboxEntry] { outbox }
    func outboxEntry(id: String) async throws -> OutboxEntry? { outbox.first { $0.pageId == id } }
    func pendingPageIds() async throws -> Set<String> { Set(outbox.map(\.pageId)) }
    func pendingCount() async throws -> Int { outbox.count }

    func markSaveIdSent(pageId: String, queuedAt: Double) async throws -> OutboxEntry? {
        guard let idx = index(of: pageId, queuedAt: queuedAt) else { return nil }
        outbox[idx] = outbox[idx].markingSent()
        persistSnapshot()
        return outbox[idx]
    }

    func forgetSaveIds(_ ids: [String], pageId: String) async throws {
        guard let idx = outbox.firstIndex(where: { $0.pageId == pageId }) else { return }
        outbox[idx] = outbox[idx].forgetting(ids)
        persistSnapshot()
    }

    @discardableResult
    func markPushed(_ entry: OutboxEntry, stamp: ServerStamp) async throws -> Bool {
        let id = entry.pageId
        let acknowledged = index(of: id, queuedAt: entry.queuedAt)
        if let acknowledged {
            outbox.remove(at: acknowledged)
        } else if let idx = outbox.firstIndex(where: { $0.pageId == id }) {
            outbox[idx] = outbox[idx].forgetting(entry.sentUnconfirmedIds + [entry.saveId])
            outbox[idx].baseUpdatedAt = stamp.millis
        }
        if pages[id] != nil {
            pages[id]?.baseUpdatedAt = stamp.millis
            bases[id] = SyncBase(iso: stamp.iso, ancestor: entry.html)
        }
        persistSnapshot()
        return acknowledged != nil
    }

    @discardableResult
    func applyMergedPush(_ entry: OutboxEntry, html: String, stamp: ServerStamp) async throws -> Bool {
        let id = entry.pageId
        guard let idx = index(of: id, queuedAt: entry.queuedAt) else {
            if pages[id] != nil { bases[id, default: SyncBase()].ancestor = entry.html }
            persistSnapshot()
            return false
        }
        outbox.remove(at: idx)
        write(ServerPage(id: id, html: html, stamp: stamp))
        persistSnapshot()
        return true
    }

    // MARK: Server-Stand übernehmen

    func applyServerPage(_ page: ServerPage) async throws {
        write(page)
        persistSnapshot()
    }

    @discardableResult
    func applyServerPageIfClean(_ page: ServerPage) async throws -> Bool {
        guard !outbox.contains(where: { $0.pageId == page.id }) else { return false }
        write(page)
        persistSnapshot()
        return true
    }

    func adoptServerPage(_ page: ServerPage, replacing queuedAt: Double?) async throws -> Bool {
        guard outbox.first(where: { $0.pageId == page.id })?.queuedAt == queuedAt else { return false }
        outbox.removeAll { $0.pageId == page.id }
        write(page)
        persistSnapshot()
        return true
    }

    func renamePage(id: String, name: String, stamp: ServerStamp, serverHtml: String?) async throws {
        guard pages[id] != nil else { return }
        pages[id]?.pageName = name
        if let serverHtml, bases[id]?.ancestor == serverHtml {
            bases[id]?.iso = stamp.iso
            pages[id]?.baseUpdatedAt = stamp.millis
        }
        persistSnapshot()
    }

    private func write(_ page: ServerPage) {
        let old = pages[page.id]
        pages[page.id] = StoredPage(id: page.id,
                                    html: page.html,
                                    title: PageTitle.derive(from: page.html) ?? old?.title,
                                    pageName: page.pageName ?? old?.pageName,
                                    bookId: page.bookId ?? old?.bookId,
                                    chapterId: page.chapterId ?? old?.chapterId,
                                    updatedAt: page.stamp.millis,
                                    baseUpdatedAt: page.stamp.millis)
        bases[page.id] = SyncBase(iso: page.stamp.iso, ancestor: page.html)
    }

    // MARK: Push-Basis

    func syncBase(id: String) async throws -> SyncBase { bases[id] ?? SyncBase() }

    func serverBaseISOs(ids: [String]) async throws -> [String: String] {
        ids.reduce(into: [:]) { $0[$1] = bases[$1]?.iso }
    }

    func setSyncBase(_ base: SyncBase, id: String) async throws {
        guard pages[id] != nil else { return }
        bases[id] = base
        if base.iso == nil {
            // Basis unbekannt → auch der Epoch-Stempel darf keine behaupten, sonst
            // hielte `repairStalledSyncBases` den Server für unverändert.
            pages[id]?.baseUpdatedAt = nil
            if let idx = outbox.firstIndex(where: { $0.pageId == id }) { outbox[idx].baseUpdatedAt = nil }
        }
        persistSnapshot()
    }

    func clearServerBaseISO(id: String) async throws {
        bases[id]?.iso = nil
        persistSnapshot()
    }

    func clearAllServerBaseISOs() async throws {
        for id in bases.keys { bases[id]?.iso = nil }
        persistSnapshot()
    }

    func importLegacyBases(isos: [String: String], ancestors: [String: String]) async throws {
        for (id, iso) in isos where pages[id] != nil && bases[id]?.iso == nil {
            bases[id, default: SyncBase()].iso = iso
        }
        for (id, html) in ancestors where pages[id] != nil && bases[id]?.ancestor == nil {
            bases[id, default: SyncBase()].ancestor = html
        }
        try writeSnapshot()
    }

    // MARK: Löschen & Zuordnung

    func deletePage(id: String) async throws {
        pages.removeValue(forKey: id)
        outbox.removeAll { $0.pageId == id }
        bases.removeValue(forKey: id)
        persistSnapshot()
    }

    @discardableResult
    func deletePageIfClean(id: String) async throws -> Bool {
        guard !outbox.contains(where: { $0.pageId == id }) else { return false }
        try await deletePage(id: id)
        return true
    }

    func pageIdsWithoutBook() async throws -> [String] {
        pages.values.filter { $0.bookId == nil }.map(\.id)
    }

    func assignBook(pageId: String, bookId: Int, chapterId: Int?) async throws {
        guard var page = pages[pageId] else { return }
        page.bookId = bookId
        if let chapterId { page.chapterId = chapterId }
        pages[pageId] = page
        persistSnapshot()
    }

    // MARK: Hilfen

    /// Position des Eintrags, falls er seit `queuedAt` unverändert ist.
    private func index(of pageId: String, queuedAt: Double) -> Int? {
        outbox.firstIndex { $0.pageId == pageId && $0.queuedAt == queuedAt }
    }

    /// Epoch-Millisekunden — gleiche Einheit wie `Date.now()` in der WebView.
    private func nowMillis() -> Double {
        Date().timeIntervalSince1970 * 1000
    }

    // MARK: JSON-Snapshot

    private func loadSnapshot() {
        guard let snap = FallbackSnapshot.load(from: snapshotURL) else { return }
        pages = Dictionary(snap.pages.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        outbox = snap.outbox
        bases = (snap.baseISOs ?? [:]).mapValues { SyncBase(iso: $0) }
        for (id, html) in snap.ancestors ?? [:] { bases[id, default: SyncBase()].ancestor = html }
    }

    private func writeSnapshot() throws {
        let pending = Set(outbox.map(\.pageId))
        try FallbackSnapshot(pages: Array(pages.values), outbox: outbox,
                             ancestors: bases.filter { pending.contains($0.key) }.compactMapValues(\.ancestor),
                             baseISOs: bases.compactMapValues(\.iso))
            .write(to: snapshotURL)
    }

    /// Für Schreibvorgänge ohne eigenen Text (Pull, Quittung): ein Fehler wird
    /// nur geloggt, der Stand lässt sich vom Server neu holen.
    private func persistSnapshot() {
        do {
            try writeSnapshot()
        } catch {
            AppLog.store
                .error("Snapshot-Persistenz fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }
}
