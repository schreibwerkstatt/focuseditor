//
//  LocalStore.swift
//  schreibwerkstatt-focuseditor
//
//  Lokaler Spiegel der Seiten — das Fundament des Offline-Kerns: Datentypen und
//  Protokoll. Jeder Save geht ZUERST hierher (local-first), erst danach über die
//  Outbox an den Server (Sync/).
//
//  Zwei Implementierungen: `GRDBLocalStore` (SQLite, der Normalfall) und
//  `InMemoryLocalStore` (Ersatzspeicher, wenn sich die Datenbank nicht öffnen
//  lässt).
//
//  Die Push-Basis einer Seite (`SyncBase`: exakte Server-ISO + Merge-Ancestor)
//  liegt HIER und nicht im Sync-Zustand: nur so ändern sich Text, Outbox und
//  Basis in EINER Transaktion. Lägen sie getrennt, zeigte die Basis nach einem
//  Absturz oder Schreibfehler auf einen Stand, den der Spiegel nicht hat — und
//  der nächste Push überschriebe den Server ohne 409.
//

import Foundation

/// Eine Seite im lokalen Spiegel. `updatedAt` ist ein Epoch-Millis-Zeitstempel
/// (Double) — passt 1:1 zu `Date.now()` in der WebView und zur Sync-Basis.
nonisolated struct StoredPage: Codable, Equatable, Identifiable {
    var id: String
    var html: String
    /// Aus dem HTML abgeleiteter Anzeige-Fallback (erste Textzeile).
    var title: String?
    /// Server-seitiger Seitenname (autoritativ für die Anzeige im Picker).
    var pageName: String?
    /// Zugehöriges Buch — steuert Filterung im Picker und den buch-skopierten Pull.
    var bookId: Int?
    /// Zugehöriges Kapitel (für Gruppierung im Picker). Optional.
    var chapterId: Int?
    /// Letzte lokale Änderung (Epoch ms).
    var updatedAt: Double
    /// Server-Basis für den nächsten Push (`expected_updated_at`). `nil`, solange
    /// die Seite noch nie synchronisiert wurde. Wird beim Pull/erfolgreichen Push
    /// auf den Server-Stand gesetzt.
    var baseUpdatedAt: Double?
}

/// Eintrag der Schreib-Queue. Jeder lokale Save erzeugt (oder aktualisiert) einen
/// Outbox-Eintrag; die SyncEngine arbeitet ihn bei Konnektivität ab.
nonisolated struct OutboxEntry: Codable, Equatable {
    var pageId: String
    var html: String
    /// Server-Basis, gegen die gepusht wird (`expected_updated_at`).
    var baseUpdatedAt: Double?
    /// Wann der Eintrag lokal angelegt wurde (Epoch ms).
    var queuedAt: Double
    /// Save-Kennung dieses Stands (`save_id`, UUID v4) — neu je Eintrag, ein
    /// Retry DESSELBEN Eintrags behält sie. Daran erkennt der Server eine
    /// Wiederholung, deren erste Antwort unterwegs verloren ging (`replay`).
    var saveId: String = OutboxEntry.newSaveId()
    /// Kennungen gesendeter Pushs dieses Abschnitts ohne Antwort, älteste zuerst
    /// (`own_save_ids`). Enthält die eigene `saveId`, sobald sie gesendet wurde —
    /// ein ersetzender Eintrag erbt die Liste und damit auch sie. Nur die Outbox
    /// DIESES Geräts für DIESEN Abschnitt: fremde Kennungen kämen nie hinein.
    var sentUnconfirmedIds: [String] = []
}

// MARK: - Save-Kennungen (`save_id` / `own_save_ids`)
//
// Geht die Antwort eines Pushs verloren, hat der Server den Text trotzdem
// geschrieben, und der nächste Push läuft mit der alten Basis in ein 409 gegen
// den eigenen Stand. Mit den Kennungen erkennt der Server das selbst
// (`docs/clients.md` im Hauptrepo, «Save-Kennung»).
//
// Sicher ist das nur, weil ein Outbox-Eintrag den Editor-Stand dieses Geräts
// fortschreibt: was nach einem gesendeten Push entsteht, enthält dessen Text.
// Pushs mit Inhalt, den der Eintrag NICHT kennt (Auto-Merge, Konflikt-Auflösung),
// tragen darum bewusst keine Kennung — sonst überschriebe ein späterer Push nach
// verlorener Antwort die eingemergten fremden Absätze still.

nonisolated extension OutboxEntry {
    /// Höchstzahl der `own_save_ids` je Push (Server-Vertrag); gespeichert wird
    /// eine mehr (die eigene). Ältere Kennungen fallen weg — trifft der Server
    /// dann keine mehr, bleibt der 409-Merge der Rückweg.
    static let maxOwnSaveIds = 16

    static func newSaveId() -> String { UUID().uuidString.lowercased() }

    /// Neuer Eintrag für einen lokalen Save. Ersetzt er einen älteren, erbt er
    /// dessen unbestätigte Kennungen (inkl. der `saveId`, falls schon gesendet),
    /// bekommt aber eine NEUE eigene `saveId` — es ist ein anderer Text.
    static func queued(pageId: String, html: String, baseUpdatedAt: Double?,
                       queuedAt: Double, replacing old: OutboxEntry?) -> OutboxEntry {
        OutboxEntry(pageId: pageId, html: html, baseUpdatedAt: baseUpdatedAt, queuedAt: queuedAt,
                    sentUnconfirmedIds: old?.sentUnconfirmedIds ?? [])
    }

    /// Die eigene `saveId` als gesendet vermerkt (vor dem Request, nicht danach:
    /// ersetzt ein Save den Eintrag während des PUT, muss der Nachfolger sie erben).
    func markingSent() -> OutboxEntry {
        var e = self
        if !e.sentUnconfirmedIds.contains(saveId) { e.sentUnconfirmedIds.append(saveId) }
        // +1: die eigene Kennung liegt mit in der Liste, geht aber als `save_id`.
        e.sentUnconfirmedIds = Array(e.sentUnconfirmedIds.suffix(Self.maxOwnSaveIds + 1))
        return e
    }

    func forgetting(_ ids: [String]) -> OutboxEntry {
        var e = self
        e.sentUnconfirmedIds.removeAll { ids.contains($0) }
        return e
    }

    /// `own_save_ids` für den Push: frühere unbestätigte Kennungen, älteste
    /// zuerst, höchstens 16. Die eigene `saveId` geht als `save_id` mit.
    var ownSaveIdsForPush: [String] {
        Array(sentUnconfirmedIds.filter { $0 != saveId }.suffix(Self.maxOwnSaveIds))
    }
}

// Eigenes Decoding: ein Snapshot/Datensatz von vor den Save-Kennungen hat beide
// Felder nicht — er bekommt eine frische Kennung statt am Decode zu scheitern
// (sonst lüde der JSON-Platzhalter-Spiegel die ganze Outbox nicht mehr).
nonisolated extension OutboxEntry {
    private enum CodingKeys: String, CodingKey {
        case pageId, html, baseUpdatedAt, queuedAt, saveId, sentUnconfirmedIds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pageId = try c.decode(String.self, forKey: .pageId)
        html = try c.decode(String.self, forKey: .html)
        baseUpdatedAt = try c.decodeIfPresent(Double.self, forKey: .baseUpdatedAt)
        queuedAt = try c.decode(Double.self, forKey: .queuedAt)
        let sid = try c.decodeIfPresent(String.self, forKey: .saveId) ?? ""
        saveId = sid.isEmpty ? Self.newSaveId() : sid
        sentUnconfirmedIds = try c.decodeIfPresent([String].self, forKey: .sentUnconfirmedIds) ?? []
    }
}

/// Server-Stempel eines Stands. `iso` geht unverändert als `expected_updated_at`
/// zurück (der Server vergleicht den String), `millis` ist die lokale Einheit.
nonisolated struct ServerStamp: Equatable, Sendable {
    var iso: String
    var millis: Double
}

/// Server-Stand einer Seite, wie Pull, Nachladen und Anlegen ihn liefern. `nil`
/// bei Name/Buch/Kapitel lässt den vorhandenen Wert stehen.
nonisolated struct ServerPage: Equatable, Sendable {
    var id: String
    var html: String
    var pageName: String?
    var bookId: Int?
    var chapterId: Int?
    var stamp: ServerStamp
}

/// Basis des nächsten Pushs: exakte Server-ISO und das zugehörige Server-HTML
/// (gemeinsamer Vorfahr des 3-Wege-Merge bei 409). `iso == nil` = nicht pushbar,
/// `ancestor == nil` = kein 3-Wege-Merge möglich → Konflikt-UI.
nonisolated struct SyncBase: Codable, Equatable, Sendable {
    var iso: String?
    var ancestor: String?
}

/// Kopplungsschicht zum lokalen Speicher. Bridge, Sync und Shell sprechen nur
/// dieses Protokoll. Jede schreibende Methode ist EINE Transaktion.
@MainActor
protocol LocalStore: AnyObject {

    // MARK: Lesen

    /// Liefert eine Seite, oder `nil` wenn unbekannt.
    func page(id: String) async throws -> StoredPage?
    /// Seitenliste (ohne HTML-Body — schlanke Übersicht). `bookId == nil`
    /// liefert alle Seiten, sonst nur die des gewählten Buchs (Picker-Filter).
    func list(bookId: Int?) async throws -> [PageSummary]
    /// Volltextsuche über den lokal gespiegelten Seiten-INHALT (nicht nur den
    /// Namen) — speist die Inhaltstreffer des Pickers. Liefert die IDs passender
    /// Seiten nach Relevanz; `bookId` skopiert auf ein Buch. Nur lokal vorhandener
    /// Inhalt ist durchsuchbar (offline-first) — Seiten, deren Body noch nie
    /// gepullt wurde, sind (noch) nicht auffindbar. Leere/triviale Query → `[]`.
    func searchContent(query: String, bookId: Int?) async throws -> [String]
    /// Zählwerte (Zeichen/Wörter) der gespiegelten Seiten, `bookId` skopiert auf
    /// ein Buch. Schlüssel ist die Seiten-ID; enthalten sind NUR Seiten, deren
    /// Inhalt lokal vorliegt — eine nie gepullte Seite fehlt bewusst (der Picker
    /// zeigt dafür „—" statt einer erfundenen 0). Gerechnet wird beim Schreiben
    /// (s. `PageMetrics`), nicht beim Lesen: der Picker fragt das für ALLE Seiten
    /// des Buchs auf einmal ab.
    func pageStats(bookId: Int?) async throws -> [String: PageStats]

    // MARK: Outbox

    /// Schreibt eine Seite lokal UND legt einen Outbox-Eintrag an (local-first).
    /// Liefert die gespeicherte Seite mit neuem `updatedAt` zurück. Inhaltsgleich
    /// zum gespeicherten Stand → nichts geschrieben, die Seite unverändert zurück.
    func save(id: String, html: String, baseUpdatedAt: Double?) async throws -> StoredPage
    /// Übernimmt einen Text aus der Notablage (`TextRescue`): Seite, Outbox-Eintrag
    /// und die MITGEBRACHTE Basis, auch wenn der Spiegel schon eine jüngere hat —
    /// nur so merged der Push, statt den jüngeren Server-Stand zu überschreiben.
    /// No-op, wenn der Text überholt ist (`RescuedText.isObsolete`).
    func restore(_ text: RescuedText) async throws
    /// Noch nicht gepushte Einträge samt Text, älteste zuerst. Nur für den Push —
    /// wer bloss wissen will, OB etwas offen ist, fragt die schlanken Varianten.
    func pendingOutbox() async throws -> [OutboxEntry]
    func outboxEntry(id: String) async throws -> OutboxEntry?
    func pendingPageIds() async throws -> Set<String>
    func pendingCount() async throws -> Int

    /// Vermerkt die `saveId` des Eintrags als gesendet (`OutboxEntry.markingSent`)
    /// — VOR dem PUT. Liefert den aktualisierten Eintrag; `nil`, wenn er seit
    /// `queuedAt` ersetzt wurde (dann geht der Nachfolger beim nächsten Tick raus).
    func markSaveIdSent(pageId: String, queuedAt: Double) async throws -> OutboxEntry?
    /// Entfernt Kennungen aus den unbestätigten des AKTUELLEN Eintrags (egal ob
    /// inzwischen ersetzt — der Nachfolger hat sie geerbt): nach einem 4xx (der
    /// Server hat nicht geschrieben).
    func forgetSaveIds(_ ids: [String], pageId: String) async throws

    /// Quittiert einen erfolgreichen Push: der Server hält jetzt GENAU
    /// `entry.html` unter `stamp` → das wird die Basis. Der Outbox-Eintrag fällt
    /// weg, wenn er seit dem Senden unverändert ist.
    ///
    /// `false` = der Nutzer hat während des PUT weitergeschrieben. Der Nachfolger
    /// bleibt und verliert nur die bestätigten Save-Kennungen; die Basis rückt
    /// trotzdem vor, denn er schreibt `entry.html` fort. Bliebe sie alt, liefe der
    /// nächste Push in ein 409 gegen den eigenen Text — ein Konflikt mit sich selbst.
    @discardableResult
    func markPushed(_ entry: OutboxEntry, stamp: ServerStamp) async throws -> Bool

    /// Übernimmt das Ergebnis eines gepushten Merges: `html` wird Seiteninhalt und
    /// Basis, der Outbox-Eintrag fällt weg — nur, wenn er unverändert ist.
    ///
    /// `false` = inzwischen ein neuerer Save. Seite und Eintrag bleiben, der
    /// Ancestor wird `entry.html` (das schreibt der neue Eintrag fort), und die ISO
    /// bleibt ALT: der nächste Push läuft in ein 409 und merged nur noch die
    /// jüngsten Zeichen gegen den schon gemergten Server-Stand.
    @discardableResult
    func applyMergedPush(_ entry: OutboxEntry, html: String, stamp: ServerStamp) async throws -> Bool

    // MARK: Server-Stand übernehmen

    /// Schreibt einen Server-Stand samt Basis, OHNE Outbox-Eintrag (keine lokale
    /// Änderung) und OHNE Rücksicht auf eine offene Outbox. Nur für neue Seiten —
    /// der Pull nimmt `applyServerPageIfClean`.
    func applyServerPage(_ page: ServerPage) async throws
    /// Wie `applyServerPage`, aber NUR, wenn kein Outbox-Eintrag vorliegt.
    /// `false` = lokal ungepusht, nichts geschrieben (Push/409-Merge klärt es).
    @discardableResult
    func applyServerPageIfClean(_ page: ServerPage) async throws -> Bool
    /// „Server-Stand übernehmen": ersetzt die Seite und verwirft den Outbox-Eintrag
    /// `queuedAt` (`nil` = es lag keiner vor). `false`, wenn dort inzwischen ein
    /// anderer liegt — dann ist nichts geändert, der jüngere Text bleibt.
    func adoptServerPage(_ page: ServerPage, replacing queuedAt: Double?) async throws -> Bool
    /// Neuer Name nach einem Umbenennen am Server. Fasst den Text nie an. Der
    /// Rename hat `updated_at` bewegt: die Basis zieht nach, aber nur, wenn der
    /// Server-Text (`serverHtml`) noch unser Ancestor ist. Hat ihn inzwischen
    /// jemand geändert, bleibt sie alt → 409 und Merge statt Überschreiben.
    func renamePage(id: String, name: String, stamp: ServerStamp, serverHtml: String?) async throws

    // MARK: Push-Basis

    func syncBase(id: String) async throws -> SyncBase
    /// ISO-Basen mehrerer Seiten auf einmal (Echo-Erkennung im Pull).
    func serverBaseISOs(ids: [String]) async throws -> [String: String]
    /// Setzt ISO und Ancestor. No-op, wenn die Seite nicht im Spiegel liegt.
    func setSyncBase(_ base: SyncBase, id: String) async throws
    /// Verwirft nur die ISO (der Server kennt die Seite nicht mehr).
    func clearServerBaseISO(id: String) async throws
    /// Verwirft alle ISO-Basen (Voll-Pull, s. `SyncEngine.resetForFullPull`).
    func clearAllServerBaseISOs() async throws
    /// Einmal-Umzug aus dem alten Sync-Zustand (`SyncState`): trägt ISO bzw.
    /// Ancestor nach, wo die Seite noch keinen Wert hat.
    func importLegacyBases(isos: [String: String], ancestors: [String: String]) async throws

    // MARK: Löschen & Zuordnung

    /// Entfernt eine Seite samt Basis und Outbox-Eintrag. Der Aufrufer stellt
    /// sicher, dass keine ungepushte Änderung verloren geht.
    func deletePage(id: String) async throws
    /// Wie `deletePage`, aber nur ohne Outbox-Eintrag. `false` = nichts gelöscht.
    @discardableResult
    func deletePageIfClean(id: String) async throws -> Bool

    /// IDs aller Seiten ohne Buch-Zuordnung (`bookId == nil`). So eine Seite
    /// entsteht z. B. übers Einzelseiten-Nachladen der Bridge (`/content/pages/:id`
    /// liefert kein book_id, anders als der Sync-Pull) und wäre ohne Buch für den
    /// buch-skopierten Pull/Picker unsichtbar. Der Delete-Reconcile gleicht sie
    /// gegen die Buch-Trees ab und trägt das Buch via `assignBook` nach.
    func pageIdsWithoutBook() async throws -> [String]
    /// Trägt einer bereits gespiegelten Seite ihr Buch (+ optional Kapitel) nach —
    /// reine Metadaten-Korrektur, auch bei ungepushten Seiten gefahrlos.
    /// No-op, wenn die Seite (noch) nicht im Spiegel liegt.
    func assignBook(pageId: String, bookId: Int, chapterId: Int?) async throws

    /// Wechselt den persistenten Spiegel auf den aktuell konfigurierten Server
    /// (Per-Server-Namespace). In-Place: die Objekt-Identität bleibt erhalten,
    /// nur die zugrundeliegende Datei wechselt — bestehende Referenzen (z. B. die
    /// Bridge) bleiben gültig. So pollt der Sync nach einem Server-Wechsel nicht
    /// mehr die Buch-IDs des alten Servers.
    func switchToCurrentServer() async throws
}

extension LocalStore {
    /// Merge-Ancestor allein (s. `SyncBase`).
    func serverBaseHtml(id: String) async throws -> String? { try await syncBase(id: id).ancestor }
    func serverBaseISO(id: String) async throws -> String? { try await syncBase(id: id).iso }
}

/// Schlanke Listenzeile (kein HTML-Body).
nonisolated struct PageSummary: Codable, Equatable, Identifiable {
    var id: String
    var title: String?
    var pageName: String?
    var bookId: Int?
    var chapterId: Int?
    var updatedAt: Double

    /// Bevorzugter Anzeigename: Server-Seitenname, sonst HTML-Ableitung.
    var displayName: String { pageName ?? title ?? t("picker.untitled") }
}

// MARK: - Ersatzspeicher (In-Memory + JSON-Snapshot)

/// Dateiinhalt des Ersatzspeichers.
nonisolated struct FallbackSnapshot: Codable {
    static let filename = "localstore.json"

    var pages: [StoredPage]
    var outbox: [OutboxEntry]
    /// Merge-Ancestor der Seiten mit offener Outbox (fehlt in Alt-Dateien).
    var ancestors: [String: String]?
    /// ISO-Basen aller Seiten (fehlt in Dateien von vor dem Umzug in den Spiegel —
    /// dann kommen sie aus dem Sync-Zustand, s. `importLegacyBases`).
    var baseISOs: [String: String]?

    static func load(from url: URL) -> FallbackSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FallbackSnapshot.self, from: data)
    }

    func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// Datei auf diesen Rest kürzen; ohne offene Outbox ganz entfernen (alles
    /// andere ist Server-Stand).
    func replace(at url: URL) throws {
        if outbox.isEmpty {
            try FileManager.default.removeItem(at: url)
        } else {
            try write(to: url)
        }
    }
}
