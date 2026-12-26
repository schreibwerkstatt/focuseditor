//
//  PageRevisionStore.swift
//  schreibwerkstatt-focuseditor
//
//  Frühere Fassungen der offenen Seite: Liste, Vorschau, Wiederherstellen
//  (`GET /content/pages/:id/revisions[/:rev]`, `POST …/:rev/restore`).
//
//  Warum das in diesen Client gehört, obwohl „nur der Schreibmodus": es ist der
//  Notausgang aus dem einen Datenverlust-Pfad, den die App nicht selbst
//  beherrscht. WebKits Undo-Stack fasst alles seit dem letzten Mausklick zu
//  EINEM Schritt zusammen (gemessen, s. CLAUDE.md) — ein versehentliches ⌘Z
//  nimmt unter Umständen einen ganzen Abschnitt weg, ⌘⇧Z holt ihn nur zurück,
//  solange nichts Neues getippt wurde, und der Autosave persistiert die Lücke
//  derweil still. Der `HistoryNoticeBanner` warnt davor; ohne die Revisionen
//  endete der Hinweis aber bei „öffne die Web-App".
//
//  Jeder erfolgreiche Save legt serverseitig eine Revision an (`page_revisions`,
//  Schreib-Hook in der content-store-Facade) — der Client legt keine an und
//  löscht keine; er liest und stellt wieder her.
//
//  ONLINE-ONLY, und das ist ehrlich so: die Revisionen liegen am Server, der
//  lokale Spiegel führt nur den aktuellen Stand. Offline zeigt die Ansicht
//  einen Hinweis statt einer leeren Liste.
//
//  Kein Bridge-Op — direkter Swift→Server-Call wie Lektorat und Schreibzeit.
//  Das Wiederherstellen geht über den Server (der schreibt die alte Fassung als
//  neue Revision zurück); der Client zieht danach den frischen Stand und lässt
//  die WebView neu laden.
//

import Foundation
import Observation
import os

// MARK: - Modelle

/// Eine Revision, wie die Liste sie liefert (ohne Body).
struct PageRevision: Identifiable, Decodable, Equatable {
    let id: Int
    let page_id: Int
    let chars: Int?
    let words: Int?
    /// Woher die Fassung stammt (`main`, `merge`, …) — Anzeige: `originLabel`.
    let source: String?
    let user_email: String?
    /// Gerät/Client, das gespeichert hat (Server-Label).
    let client: String?
    let created_at: String?
    let summary: String?
    /// Angeheftet (0/1, ab Vertrag api 2): die Retention löscht sie nie.
    let pinned: Int?
    /// Name einer angehefteten Revision (ab api 2), sonst null.
    let label: String?

    var isPinned: Bool { (pinned ?? 0) != 0 }

    /// Titel einer angehefteten, benannten Revision — sonst nil (dann Datum).
    var pinnedTitle: String? {
        guard isPinned, let label else { return nil }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var createdAt: Date? {
        guard let created_at else { return nil }
        return ISOTime.date(created_at)
    }

    /// Entstand die Fassung durch einen besonderen Vorgang (Restore, Merge, …)
    /// statt durch gewöhnliches Schreiben? Dann gehört die Herkunft immer in die
    /// Zeile, sonst reicht das Gerät (`client`).
    var hasSpecialOrigin: Bool {
        switch source {
        case "restore", "merge", "split", "offline", "review", "conflict",
             "import", "chat-apply", "lektorat-apply": return true
        default: return false
        }
    }

    /// Beschriftung der Herkunft wie in der Web-App; unbekannte Werte roh (der
    /// Server darf neue einführen), `nil` ohne Herkunft.
    var originLabel: String? {
        guard let source, !source.isEmpty else { return nil }
        switch source {
        case "restore": return t("revisions.source.restore")
        case "merge": return t("revisions.source.merge")
        case "split": return t("revisions.source.split")
        case "offline": return t("revisions.source.offline")
        case "review": return t("revisions.source.review")
        case "conflict": return t("revisions.source.conflict")
        case "import": return t("revisions.source.import")
        case "chat-apply": return t("revisions.source.chat")
        case "lektorat-apply": return t("revisions.source.lektorat")
        case "focus": return t("revisions.source.focus")
        case "main": return t("revisions.source.main")
        case "book": return t("revisions.source.book")
        case "macapp": return t("revisions.source.macapp")
        default: return source
        }
    }
}

/// Body von `POST …/revisions/:rev/restore` (ab Vertrag api 17, ältere Server
/// ignorieren ihn): der Stand, den der Nutzer vor sich hatte. Veraltet → `409`,
/// nichts geschrieben.
struct RevisionRestoreRequest: Encodable {
    let expected_updated_at: String
}

/// Antwort von `POST …/revisions/:rev/restore` — nur das Feld, das die App liest.
struct RevisionRestoreResponse: Decodable {
    /// `true` (ab Vertrag api 11): die Fassung entsprach schon dem gespeicherten
    /// Stand, der Server hat nichts geschrieben. Fehlt sonst.
    let unchanged: Bool?
}

struct RevisionListResponse: Decodable {
    let revisions: [PageRevision]
}

struct RevisionDetail: Decodable {
    let id: Int
    let body_html: String?
}

struct RevisionDetailResponse: Decodable {
    let revision: RevisionDetail
}

// MARK: - Store

@Observable
@MainActor
final class PageRevisionStore {

    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var revisions: [PageRevision] = []
    /// Seite, zu der die geladene Liste gehört — verhindert, dass eine spät
    /// eintreffende Antwort die Liste einer inzwischen anderen Seite überschreibt.
    private(set) var pageId: Int?
    /// Vorschautext der ausgewählten Revision (Klartext, keine Formatierung).
    private(set) var previewText: String?
    private(set) var previewRevisionId: Int?
    private(set) var isRestoring = false

    enum RestoreOutcome {
        case restored
        /// Die Fassung ist bereits der gespeicherte Stand — nichts geschrieben.
        case unchanged
        /// Inzwischen hat jemand anders gespeichert — nichts geschrieben. Der
        /// Nutzer entscheidet, `restore(force: true)` überschreibt.
        case conflict
        /// Die Seite hat einen offenen Sync-Konflikt: ihr lokaler Text liegt
        /// nirgends am Server und ginge beim Übernehmen verloren → gesperrt.
        case syncConflict
        case failed
    }

    private let api: APIClient
    /// Vorlauf vor dem Wiederherstellen: offenen Draft sichern + pushen (in
    /// `AppCore` auf `bridge.flushDraftSave()` + `sync.syncNow(manual:)`
    /// verdrahtet). Damit liegt der Stand, den die Wiederherstellung ersetzt,
    /// selbst als Revision am Server — und keine ungepushte lokale Änderung
    /// kann die Wiederherstellung danach per Merge wieder zurückdrehen.
    /// Liefert den Server-Stempel, den der Nutzer vor sich hatte
    /// (`SyncEngine.prepareRestore`), `nil` = unbekannt.
    private let prepare: (_ pageId: Int) async -> String?
    private let hasOpenConflict: (_ pageId: Int) -> Bool
    private let log = AppLog.revisions

    init(api: APIClient, prepare: @escaping (_ pageId: Int) async -> String? = { _ in nil },
         hasOpenConflict: @escaping (_ pageId: Int) -> Bool = { _ in false }) {
        self.api = api
        self.hasOpenConflict = hasOpenConflict
        self.prepare = prepare
    }

    // MARK: - Liste

    func load(pageId: Int) async {
        self.pageId = pageId
        previewText = nil
        previewRevisionId = nil
        phase = .loading
        do {
            let response = try await api.send("/content/pages/\(pageId)/revisions?limit=100",
                                              decode: RevisionListResponse.self)
            // Antwort einer inzwischen geschlossenen/gewechselten Seite verwerfen.
            guard self.pageId == pageId else { return }
            revisions = response.revisions
            phase = .loaded
        } catch {
            guard self.pageId == pageId else { return }
            revisions = []
            phase = .failed(Self.message(for: error))
            log.error("Revisionen laden fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Vorschau

    /// Holt den Body einer Revision und zeigt ihn als Klartext. Bewusst kein
    /// gerendertes HTML: die Vorschau soll beim Wiedererkennen helfen („war das
    /// der Absatz?"), nicht ein zweiter Editor sein.
    func loadPreview(revisionId: Int) async {
        guard let pageId else { return }
        previewRevisionId = revisionId
        previewText = nil
        do {
            let response = try await api.send("/content/pages/\(pageId)/revisions/\(revisionId)",
                                              decode: RevisionDetailResponse.self)
            guard previewRevisionId == revisionId else { return }   // inzwischen weitergeklickt
            let html = response.revision.body_html ?? ""
            previewText = PageText.plain(html: html, pageName: nil)
        } catch {
            guard previewRevisionId == revisionId else { return }
            previewText = t("revisions.previewFailed")
            log.error("Revisions-Vorschau fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Wiederherstellen

    /// Stellt die Revision serverseitig wieder her. Ausser bei `.failed` zieht
    /// der Aufrufer danach den frischen Stand (Sync) und lädt die offene Seite
    /// neu — auch bei `.unchanged`: der lokale Stand kann trotzdem abweichen
    /// (Vorlauf-Push am Lock oder Konflikt gescheitert).
    ///
    /// Der Server schreibt die alte Fassung als NEUE Revision zurück; nichts
    /// geht dabei verloren, auch der überschriebene Stand bleibt als Revision
    /// erhalten. Wiederherstellen ist damit selbst widerrufbar.
    ///
    /// Der mitgeschickte Stempel verhindert, dass eine fremde Änderung, die der
    /// Nutzer nie gesehen hat, still ersetzt wird (`.conflict`); `force` lässt ihn
    /// nach der Rückfrage weg.
    func restore(revisionId: Int, force: Bool = false) async -> RestoreOutcome {
        guard let pageId, !isRestoring else { return .failed }
        isRestoring = true
        defer { isRestoring = false }
        let seen = await prepare(pageId)
        // Erst NACH dem Vorlauf prüfen: sein Push kann den Konflikt eben erst
        // aufgedeckt haben. Gilt auch für `force`.
        guard !hasOpenConflict(pageId) else {
            log.notice("Wiederherstellen gesperrt: Seite \(pageId, privacy: .public) hat einen offenen Konflikt")
            return .syncConflict
        }
        let body = force ? nil : seen.map(RevisionRestoreRequest.init(expected_updated_at:))
        do {
            let response = try await api.send("/content/pages/\(pageId)/revisions/\(revisionId)/restore",
                                              method: .POST, body: body,
                                              decode: RevisionRestoreResponse.self)
            let unchanged = response.unchanged == true
            log.info("Revision \(revisionId, privacy: .public) für Seite \(pageId, privacy: .public) wiederhergestellt (unverändert: \(unchanged, privacy: .public))")
            return unchanged ? .unchanged : .restored
        } catch let AuthError.server(status, _, _) where status == 409 {
            log.notice("Wiederherstellen: Seite \(pageId, privacy: .public) inzwischen geändert (409) — Rückfrage")
            return .conflict
        } catch {
            phase = .failed(Self.message(for: error))
            log.error("Wiederherstellen fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
    }

    /// Beim Schliessen des Sheets — die nächste Öffnung soll frisch laden.
    func reset() {
        phase = .idle
        revisions = []
        pageId = nil
        previewText = nil
        previewRevisionId = nil
    }

    // MARK: - Fehlertexte

    static func message(for error: Error) -> String {
        error.userMessage(offline: t("revisions.error.offline"), forbidden: t("revisions.error.forbidden"),
                          notFound: t("revisions.error.notFound"), locked: t("pageadmin.error.locked"),
                          otherwise: t("revisions.error.generic"))
    }
}
