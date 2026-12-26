//
//  TextRescue.swift
//  schreibwerkstatt-focuseditor
//
//  Notablage für Text, den der Editor beim Verlassen eines Abschnitts nicht
//  sichern konnte (`handle.onSaveFailed`, Vertrag api 22). Der Editor hat ihn
//  danach nicht mehr, einen Neuversuch gibt es dort nicht.
//
//  Bewusst neben der Datenbank: an ihr ist der Save eben gescheitert. Je Abschnitt
//  eine JSON-Datei im Server-Namespace; lässt sich auch die nicht schreiben, bleibt
//  der Text im Speicher und ein Banner bietet ihn zum Kopieren an.
//
//  Zurück geht es über `LocalStore.restore`: Text, Outbox-Eintrag und die
//  MITGEBRACHTE Push-Basis in einer Transaktion. Hat sich der Server inzwischen
//  bewegt, läuft der Push damit in ein 409 und in den Merge, statt zu überschreiben.
//

import Foundation
import Observation
import OSLog

/// Ein nicht gesicherter Stand samt allem, was der spätere Push braucht.
nonisolated struct RescuedText: Codable, Equatable, Sendable {
    var pageId: String
    var html: String
    var name: String?
    var bookId: Int?
    var chapterId: Int?
    /// Basis, auf der der Text entstand. Leer, wenn unbekannt (Datenbank nicht
    /// lesbar) — dann entscheidet der Abgleich mit dem Server bzw. der Nutzer.
    var base = SyncBase()
    var baseUpdatedAt: Double?
    /// Save-Kennungen des Outbox-Eintrags, den dieser Text fortschreibt. Geht der
    /// noch raus, erkennt der Server den Nachfolger daran als eigenen.
    var ownSaveIds: [String] = []
    /// Epoch ms.
    var rescuedAt: Double

    /// Seitenzeile dieses Stands; Metadaten des Spiegels gewinnen.
    func page(over existing: StoredPage?, updatedAt: Double) -> StoredPage {
        StoredPage(id: pageId, html: html,
                   title: PageTitle.derive(from: html) ?? existing?.title,
                   pageName: existing?.pageName ?? name,
                   bookId: existing?.bookId ?? bookId,
                   chapterId: existing?.chapterId ?? chapterId,
                   updatedAt: updatedAt,
                   // Ohne ISO-Basis darf auch der Stempel keine behaupten (s. `setSyncBase`).
                   baseUpdatedAt: base.iso == nil ? nil : baseUpdatedAt)
    }

    func outboxEntry(replacing old: OutboxEntry?, queuedAt: Double) -> OutboxEntry {
        var entry = OutboxEntry.queued(pageId: pageId, html: html,
                                       baseUpdatedAt: base.iso == nil ? nil : baseUpdatedAt,
                                       queuedAt: queuedAt, replacing: old)
        let inherited = entry.sentUnconfirmedIds
        entry.sentUnconfirmedIds = ownSaveIds.filter { !inherited.contains($0) } + inherited
        return entry
    }

    /// Liegt im Spiegel schon dieser oder ein jüngerer lokaler Stand? (Etwa eine
    /// Datei, die sich nach der Übernahme nicht löschen liess.)
    func isObsolete(existing: StoredPage?, pending: OutboxEntry?) -> Bool {
        existing?.html == html || (pending.map { $0.queuedAt > rescuedAt } ?? false)
    }
}

@Observable
@MainActor
final class TextRescue {
    /// Noch nicht in den Spiegel übernommene Texte.
    private var entries: [String: RescuedText] = [:]
    /// Davon nur im Speicher, weil auch die Datei nicht zu schreiben war.
    private var unsafeIds: Set<String> = []
    /// Banner weggeklickt; der nächste Fehlschlag zeigt ihn wieder.
    private var noticeDismissed = false

    @ObservationIgnored private let store: any LocalStore
    /// `nil` = nur Speicher (Tests, Dev-Harness).
    @ObservationIgnored private var directory: URL?
    /// Ablegen, Übernehmen und Fortschreiben nacheinander: eine Übernahme, die
    /// noch läuft, dürfte einen jüngeren Save sonst wieder überschreiben.
    @ObservationIgnored private let gate = SerialGate()
    /// Text ist wieder im Spiegel und wartet auf den Push.
    @ObservationIgnored var onRestored: (() -> Void)?

    init(store: any LocalStore, directory: URL? = nil) {
        self.store = store
        self.directory = directory
        load()
    }

    var hasPending: Bool { !entries.isEmpty }
    var hasUnsafeText: Bool { !unsafeIds.isEmpty }
    /// Für den Banner: ein Text, der nur noch im Speicher liegt.
    var unsafeNotice: RescuedText? {
        noticeDismissed ? nil : unsafeIds.sorted().first.flatMap { entries[$0] }
    }

    func pending(_ pageId: String) -> RescuedText? { entries[pageId] }
    func dismissNotice() { noticeDismissed = true }

    /// Legt den Text ab und versucht gleich die Übernahme (der Save kann an etwas
    /// Vorübergehendem gescheitert sein). `true` = liegt dauerhaft auf der Platte.
    @discardableResult
    func keep(pageId: String, name: String?, html: String) async -> Bool {
        await gate.acquire()
        defer { gate.release() }
        // Liegt schon einer, schreibt der neue ihn fort und behält dessen Basis:
        // der Spiegel kann inzwischen einen jüngeren Server-Stand haben.
        var text: RescuedText
        if let earlier = entries[pageId] {
            text = earlier
            text.html = html
            text.rescuedAt = Self.nowMillis()
        } else {
            text = await fresh(pageId: pageId, name: name, html: html)
        }
        entries[pageId] = text
        write(text)
        await takeOver(pageId)
        return !unsafeIds.contains(pageId)
    }

    /// Übernimmt den Text eines Abschnitts in den Spiegel, falls einer wartet.
    func restore(_ pageId: String) async {
        guard entries[pageId] != nil else { return }
        await gate.acquire()
        defer { gate.release() }
        await takeOver(pageId)
    }

    func restoreAll() async {
        for pageId in entries.keys.sorted() { await restore(pageId) }
    }

    /// Save eines Abschnitts, dessen abgelegter Text noch wartet. Der Editor hat
    /// ihn beim Laden bekommen, `html` schreibt ihn also fort. `false` = es wartet
    /// keiner, der Aufrufer speichert normal.
    func saveContinuation(pageId: String, html: String) async throws -> Bool {
        guard entries[pageId] != nil else { return false }
        await gate.acquire()
        defer { gate.release() }
        guard var text = entries[pageId] else { return false }
        text.html = html
        text.rescuedAt = Self.nowMillis()
        try await store.restore(text)
        remove(pageId)
        return true
    }

    /// Anderer Server: Datenbank (`switchStore`) und Ablage zusammen umhängen. Im
    /// Tor, sonst schriebe eine wartende Übernahme Text des alten Servers in die
    /// Datenbank des neuen — bei gleicher ID in einen fremden Abschnitt.
    func rebind(to directory: URL, switchStore: () async throws -> Void) async throws {
        await gate.acquire()
        defer { gate.release() }
        try await switchStore()
        for pageId in unsafeIds { entries[pageId].map(write) }
        entries = [:]
        unsafeIds = []
        self.directory = directory
        load()
    }

    /// Nur, wenn die lokalen Inhalte bewusst verworfen werden (Konto gelöscht,
    /// Spiegel zurückgesetzt).
    func discardAll() async {
        await gate.acquire()
        defer { gate.release() }
        for pageId in entries.keys { remove(pageId) }
    }

    // MARK: - Intern

    private func fresh(pageId: String, name: String?, html: String) async -> RescuedText {
        let page = (try? await store.page(id: pageId)) ?? nil
        let pending = (try? await store.outboxEntry(id: pageId)) ?? nil
        return RescuedText(pageId: pageId, html: html, name: page?.pageName ?? name,
                           bookId: page?.bookId, chapterId: page?.chapterId,
                           base: (try? await store.syncBase(id: pageId)) ?? SyncBase(),
                           baseUpdatedAt: page?.baseUpdatedAt,
                           ownSaveIds: pending.map { $0.sentUnconfirmedIds.filter { id in id != pending?.saveId } + [$0.saveId] } ?? [],
                           rescuedAt: Self.nowMillis())
    }

    /// Nur im Tor aufrufen.
    private func takeOver(_ pageId: String) async {
        guard let text = entries[pageId] else { return }
        do {
            try await store.restore(text)
        } catch {
            AppLog.store.error("Abgelegter Text noch nicht übernommen \(pageId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }
        remove(pageId)
        AppLog.store.notice("Abgelegter Text übernommen: \(pageId, privacy: .public)")
        onRestored?()
    }

    private func file(_ pageId: String) -> URL? {
        directory?.appendingPathComponent("\(pageId).json")
    }

    private func write(_ text: RescuedText) {
        do {
            guard let directory, let file = file(text.pageId) else { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(text).write(to: file, options: .atomic)
            unsafeIds.remove(text.pageId)
        } catch {
            AppLog.store.error("Notablage nicht schreibbar \(text.pageId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            unsafeIds.insert(text.pageId)
            noticeDismissed = false
        }
    }

    private func remove(_ pageId: String) {
        entries[pageId] = nil
        unsafeIds.remove(pageId)
        if let file = file(pageId) { try? FileManager.default.removeItem(at: file) }
    }

    private func load() {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        for file in files where file.pathExtension == "json" {
            do {
                let text = try JSONDecoder().decode(RescuedText.self, from: Data(contentsOf: file))
                entries[text.pageId] = text
            } catch {
                AppLog.store.error("Notablage nicht lesbar \(file.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func nowMillis() -> Double { Date().timeIntervalSince1970 * 1000 }
}

extension AppSupport {
    /// Notablage des aktuell konfigurierten Servers. Liegt in dessen Namespace,
    /// `LocalDataPurge` nimmt sie also mit.
    static func rescueDir() -> URL { serverDir().appendingPathComponent("rescue", isDirectory: true) }
}
