//
//  FakeStore.swift
//  schreibwerkstatt-focuseditorTests
//
//  Der In-Memory-`LocalStore` der Tests: kein Disk-I/O, deterministische
//  Stempel. Bewusst nicht `InMemoryLocalStore` — der schriebe einen JSON-Snapshot
//  in den Application-Support-Ordner der echten App.
//

import Foundation

@MainActor
final class FakeStore: LocalStore {
    var pages: [String: StoredPage] = [:]
    var outbox: [String: OutboxEntry] = [:]
    /// Push-Basis je Seite: exakte Server-ISO und Merge-Ancestor.
    var isos: [String: String] = [:]
    var ancestors: [String: String] = [:]
    /// Schreiben dieses HTML scheitert (Platte voll, DB-Fehler).
    var rejectsWrite: ((String) -> Bool)?
    private func checkWritable(_ html: String) throws {
        if rejectsWrite?(html) == true { throw CocoaError(.fileWriteOutOfSpace) }
    }
    /// Monoton hochgezählter Stempel-Ersatz.
    private var clock: Double = 1000
    private func tick() -> Double { clock += 1; return clock }

    /// Einen sauberen Server-Stand setzen (ohne Outbox-Eintrag und ohne Basis).
    func seedServerPage(id: String, html: String, bookId: Int?, updatedAt: Double) {
        pages[id] = StoredPage(id: id, html: html, title: PageTitle.derive(from: html),
                               pageName: nil, bookId: bookId, chapterId: nil,
                               updatedAt: updatedAt, baseUpdatedAt: updatedAt)
    }

    // MARK: Lesen

    func page(id: String) async throws -> StoredPage? { pages[id] }

    func list(bookId: Int?) async throws -> [PageSummary] {
        pages.values
            .filter { bookId == nil || $0.bookId == bookId }
            .map { PageSummary(id: $0.id, title: $0.title, pageName: $0.pageName,
                               bookId: $0.bookId, chapterId: $0.chapterId, updatedAt: $0.updatedAt) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func searchContent(query: String, bookId: Int?) async throws -> [String] {
        let terms = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return [] }
        return pages.values
            .filter { bookId == nil || $0.bookId == bookId }
            .filter { p in
                let hay = PageText.plain(html: p.html, pageName: p.pageName).lowercased()
                return terms.allSatisfy { hay.contains($0) }
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map(\.id)
    }

    func pageStats(bookId: Int?) async throws -> [String: PageStats] {
        pages.values.filter { bookId == nil || $0.bookId == bookId }
            .reduce(into: [:]) { $0[$1.id] = PageMetrics.counts(html: $1.html) }
    }

    // MARK: Outbox

    func save(id: String, html: String, baseUpdatedAt: Double?) async throws -> StoredPage {
        try checkWritable(html)
        if let existing = pages[id], existing.html == html { return existing }
        let now = tick()
        let page = StoredPage(id: id, html: html, title: PageTitle.derive(from: html),
                              pageName: pages[id]?.pageName, bookId: pages[id]?.bookId,
                              chapterId: pages[id]?.chapterId, updatedAt: now,
                              baseUpdatedAt: baseUpdatedAt ?? pages[id]?.baseUpdatedAt)
        pages[id] = page
        outbox[id] = .queued(pageId: id, html: html, baseUpdatedAt: page.baseUpdatedAt, queuedAt: now,
                             replacing: outbox[id])
        return page
    }

    func restore(_ text: RescuedText) async throws {
        try checkWritable(text.html)
        let id = text.pageId
        guard !text.isObsolete(existing: pages[id], pending: outbox[id]) else { return }
        let now = tick()
        pages[id] = text.page(over: pages[id], updatedAt: now)
        outbox[id] = text.outboxEntry(replacing: outbox[id], queuedAt: now)
        isos[id] = text.base.iso
        ancestors[id] = text.base.ancestor
    }

    func pendingOutbox() async throws -> [OutboxEntry] { outbox.values.sorted { $0.queuedAt < $1.queuedAt } }
    func outboxEntry(id: String) async throws -> OutboxEntry? { outbox[id] }
    func pendingPageIds() async throws -> Set<String> { Set(outbox.keys) }
    func pendingCount() async throws -> Int { outbox.count }

    func markSaveIdSent(pageId: String, queuedAt: Double) async throws -> OutboxEntry? {
        guard let e = outbox[pageId], e.queuedAt == queuedAt else { return nil }
        outbox[pageId] = e.markingSent()
        return outbox[pageId]
    }

    func forgetSaveIds(_ ids: [String], pageId: String) async throws {
        outbox[pageId] = outbox[pageId]?.forgetting(ids)
    }

    @discardableResult
    func markPushed(_ entry: OutboxEntry, stamp: ServerStamp) async throws -> Bool {
        let id = entry.pageId
        let unchanged = outbox[id]?.queuedAt == entry.queuedAt
        if unchanged {
            outbox[id] = nil
        } else {
            outbox[id] = outbox[id]?.forgetting(entry.sentUnconfirmedIds + [entry.saveId])
            outbox[id]?.baseUpdatedAt = stamp.millis
        }
        if pages[id] != nil {
            pages[id]?.baseUpdatedAt = stamp.millis
            isos[id] = stamp.iso
            ancestors[id] = entry.html
        }
        return unchanged
    }

    @discardableResult
    func applyMergedPush(_ entry: OutboxEntry, html: String, stamp: ServerStamp) async throws -> Bool {
        guard outbox[entry.pageId]?.queuedAt == entry.queuedAt else {
            if pages[entry.pageId] != nil { ancestors[entry.pageId] = entry.html }
            return false
        }
        outbox[entry.pageId] = nil
        try await applyServerPage(ServerPage(id: entry.pageId, html: html, stamp: stamp))
        return true
    }

    // MARK: Server-Stand

    func applyServerPage(_ page: ServerPage) async throws {
        let old = pages[page.id]
        pages[page.id] = StoredPage(id: page.id, html: page.html, title: PageTitle.derive(from: page.html),
                                    pageName: page.pageName ?? old?.pageName, bookId: page.bookId ?? old?.bookId,
                                    chapterId: page.chapterId ?? old?.chapterId,
                                    updatedAt: page.stamp.millis, baseUpdatedAt: page.stamp.millis)
        isos[page.id] = page.stamp.iso
        ancestors[page.id] = page.html
    }

    @discardableResult
    func applyServerPageIfClean(_ page: ServerPage) async throws -> Bool {
        guard outbox[page.id] == nil else { return false }
        try await applyServerPage(page)
        return true
    }

    func adoptServerPage(_ page: ServerPage, replacing queuedAt: Double?) async throws -> Bool {
        guard outbox[page.id]?.queuedAt == queuedAt else { return false }
        outbox[page.id] = nil
        try await applyServerPage(page)
        return true
    }

    func renamePage(id: String, name: String, stamp: ServerStamp, serverHtml: String?) async throws {
        guard pages[id] != nil else { return }
        pages[id]?.pageName = name
        guard let serverHtml, ancestors[id] == serverHtml else { return }
        isos[id] = stamp.iso
        pages[id]?.baseUpdatedAt = stamp.millis
    }

    // MARK: Push-Basis

    func syncBase(id: String) async throws -> SyncBase { SyncBase(iso: isos[id], ancestor: ancestors[id]) }
    func serverBaseISOs(ids: [String]) async throws -> [String: String] { isos.filter { ids.contains($0.key) } }

    func setSyncBase(_ base: SyncBase, id: String) async throws {
        guard pages[id] != nil else { return }
        isos[id] = base.iso
        ancestors[id] = base.ancestor
        if base.iso == nil {
            pages[id]?.baseUpdatedAt = nil
            outbox[id]?.baseUpdatedAt = nil
        }
    }

    func clearServerBaseISO(id: String) async throws { isos[id] = nil }
    func clearAllServerBaseISOs() async throws { isos = [:] }

    func importLegacyBases(isos: [String: String], ancestors: [String: String]) async throws {
        for (id, iso) in isos where pages[id] != nil && self.isos[id] == nil { self.isos[id] = iso }
        for (id, html) in ancestors where pages[id] != nil && self.ancestors[id] == nil { self.ancestors[id] = html }
    }

    // MARK: Löschen & Zuordnung

    func deletePage(id: String) async throws {
        pages[id] = nil; outbox[id] = nil; isos[id] = nil; ancestors[id] = nil
    }

    @discardableResult
    func deletePageIfClean(id: String) async throws -> Bool {
        guard outbox[id] == nil else { return false }
        try await deletePage(id: id)
        return true
    }

    func pageIdsWithoutBook() async throws -> [String] { pages.values.filter { $0.bookId == nil }.map(\.id) }

    func assignBook(pageId: String, bookId: Int, chapterId: Int?) async throws {
        guard pages[pageId] != nil else { return }
        pages[pageId]?.bookId = bookId
        if let chapterId { pages[pageId]?.chapterId = chapterId }
    }

    func switchToCurrentServer() async throws {}
}

// MARK: - Kurzformen für Testdaten

extension ServerStamp {
    /// Stempel aus Epoch-ms; die ISO ist nur ein eindeutiger Platzhalter.
    static func test(_ millis: Double) -> ServerStamp { ServerStamp(iso: "iso-\(Int(millis))", millis: millis) }
}

@MainActor
extension LocalStore {
    func applyServerPage(id: String, html: String, pageName: String?, bookId: Int?, chapterId: Int?,
                         serverUpdatedAtMillis ms: Double) async throws {
        try await applyServerPage(ServerPage(id: id, html: html, pageName: pageName, bookId: bookId,
                                             chapterId: chapterId, stamp: .test(ms)))
    }

    func applyServerPageIfClean(id: String, html: String, pageName: String?, bookId: Int?, chapterId: Int?,
                                serverUpdatedAtMillis ms: Double) async throws -> Bool {
        try await applyServerPageIfClean(ServerPage(id: id, html: html, pageName: pageName, bookId: bookId,
                                                    chapterId: chapterId, stamp: .test(ms)))
    }
}
