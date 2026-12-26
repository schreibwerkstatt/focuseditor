//
//  PageAdminController.swift
//  schreibwerkstatt-focuseditor
//
//  Seiten anlegen, umbenennen, löschen — die drei Schritte, für die man bisher
//  in die Web-App wechseln musste.
//
//  Warum das nicht über den Sync läuft: der Push kennt nur `PUT
//  /content/pages/:id` und der ist UPDATE-ONLY (404, wenn die Seite nicht
//  existiert). Eine neue Seite entsteht ausschliesslich über `POST
//  /content/pages` — und damit ONLINE. Das ist eine bewusste Grenze und keine
//  Bequemlichkeit: eine offline angelegte Seite hätte keine echte ID, müsste
//  mit einer Platzhalter-ID durch Outbox, Recents, `lastOpenPage` und den
//  Editor-Glue wandern und beim ersten Sync überall umgeschrieben werden. Diese
//  ID-Umschreibung ist genau die Sorte Zustand, in der Datenverlust entsteht.
//  Also: neue Seiten brauchen Netz, SCHREIBEN nie.
//
//  Nach jedem Server-Erfolg wird der lokale Spiegel sofort nachgezogen
//  (`applyServerPage` / `deletePage`), damit Picker und Editor nicht bis zum
//  nächsten Poll-Tick hinterherhinken.
//
//  Umbenennen ist ein `PUT` mit `{ name }` OHNE `expected_updated_at`: der
//  Server behandelt reine Renames getrennt vom Body (der letzte Text-Autor
//  bleibt stehen), und ein Concurrency-Guard auf einen Namen wäre eine
//  Konfliktquelle ohne Nutzen. Die Antwort trägt das neue `updated_at`;
//  `LocalStore.renamePage` übernimmt Namen und Basis in einer Transaktion, sonst
//  liefe der nächste Body-Push in einen 409. Der lokale Text bleibt unberührt.
//

import Foundation
import Observation
import os

@Observable
@MainActor
final class PageAdminController {

    enum Phase: Equatable {
        case idle
        case working
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// Fehler beim Löschen. Getrennt von `phase`, weil das Löschen aus einem
    /// Alert startet, der sofort schliesst — die Meldung gehört in den
    /// Bannerstapel über der Schreibfläche, nicht in den nächsten Dialog.
    private(set) var deleteError: String?

    private let store: any LocalStore
    private let library: LibraryStore
    private let pagesAPI: PagesAPI
    /// Seite ist lokal gelöscht → der Sync vergisst Konflikt und Sperren dazu.
    private let onDeleted: (String) -> Void
    private let log = AppLog.pageAdmin

    init(api: APIClient, store: any LocalStore, library: LibraryStore,
         onDeleted: @escaping (String) -> Void) {
        self.pagesAPI = PagesAPI(api: api)
        self.store = store
        self.library = library
        self.onDeleted = onDeleted
    }

    /// Alte Fehlermeldung verwerfen (beim Öffnen eines Dialogs) — nie während
    /// ein Aufruf läuft.
    func dismissError() {
        if case .failed = phase { phase = .idle }
    }

    func dismissDeleteError() { deleteError = nil }

    // MARK: - Anlegen

    /// Legt im aktiven Buch eine Seite an und öffnet sie. `chapterId` hängt sie
    /// in ein Kapitel; ohne landet sie auf Buchebene.
    ///
    /// Der Server hängt sie ans Ende des Buchs (`position = MAX + 1`) — dieselbe
    /// Stelle wie in der Web-App, kein eigenes Sortier-Modell im Client.
    func createPage(named name: String, chapterId: Int? = nil) async {
        // ⏎ im Textfeld umgeht die Sperre des Knopfs — darum hier: ein
        // zweiter Aufruf während des ersten legte sonst zwei Abschnitte an.
        guard phase != .working else { return }
        guard let bookId = library.activeBookId else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        phase = .working
        do {
            let created = try await pagesAPI.create(CreatePageRequest(book_id: bookId,
                                                                      chapter_id: chapterId,
                                                                      name: trimmed))
            // Sofort in den Spiegel — mit Server-Basis, damit der erste Save der
            // neuen Seite regulär pusht statt in „ohne Basis, nicht pushbar" zu
            // laufen.
            try await store.applyServerPage(ServerPage(
                id: String(created.id), html: created.html ?? "<p><br></p>",
                pageName: created.name ?? trimmed, bookId: created.book_id ?? bookId,
                chapterId: created.chapter_id ?? chapterId,
                stamp: ISOTime.stamp(created.updated_at, fallback: Date().timeIntervalSince1970 * 1000)))
            phase = .idle
            await library.refreshPages()
            // Erst nach dem Refresh öffnen: `openPage` erwartet die Zeile in der
            // aktuellen Seitenliste (Titel + Kapitelname der Toolbar hängen dran).
            if let row = library.pages.first(where: { $0.id == created.id }) {
                library.openPage(row)
            }
            log.info("Seite angelegt: \(created.id, privacy: .public)")
        } catch {
            phase = .failed(Self.message(for: error, fallbackKey: "pageadmin.error.create"))
            log.error("Seite anlegen fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Umbenennen

    func renamePage(id: Int, to name: String) async {
        guard phase != .working else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        phase = .working
        do {
            let updated = try await pagesAPI.rename(String(id), to: trimmed)
            try await store.renamePage(id: String(id), name: trimmed,
                                       stamp: ISOTime.stamp(updated.updated_at, fallback: Date().timeIntervalSince1970 * 1000),
                                       serverHtml: updated.html)
            phase = .idle
            await library.refreshPages()
            log.info("Seite umbenannt: \(id, privacy: .public)")
        } catch {
            phase = .failed(Self.message(for: error, fallbackKey: "pageadmin.error.rename"))
            log.error("Umbenennen fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Löschen

    /// Löscht die Seite am Server (Papierkorb) und danach lokal. Reihenfolge
    /// zählt: schlägt der Server fehl, bleibt der lokale Stand unangetastet —
    /// „Datenverlust-Schutz vor allem". Umgekehrt wäre der Text weg, während
    /// die Seite serverseitig weiterlebt.
    func deletePage(id: Int) async {
        guard phase != .working else { return }
        phase = .working
        deleteError = nil
        do {
            try await pagesAPI.delete(String(id))
            // Späte Saves (Close-Handler des Editors) verwerfen, BEVOR lokal
            // gelöscht wird — sonst entstünde die Seite danach neu.
            library.forgetDeletedPage(id: id)
            try await store.deletePage(id: String(id))
            onDeleted(String(id))
            phase = .idle
            await library.refreshPages()
            log.info("Seite gelöscht: \(id, privacy: .public)")
        } catch {
            phase = .idle
            deleteError = Self.message(for: error, fallbackKey: "pageadmin.error.delete")
            log.error("Löschen fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Fehlertexte

    /// Server-Fehlercodes auf verständliche Sätze abbilden. Alles Unbekannte
    /// bekommt den generischen Text der Aktion — eine rohe Statuszeile hilft
    /// dem Schreibenden nicht.
    static func message(for error: Error, fallbackKey: String) -> String {
        error.userMessage(forbidden: t("pageadmin.error.forbidden"), notFound: t("pageadmin.error.notFound"),
                          locked: t("pageadmin.error.locked"), otherwise: t(fallbackKey))
    }
}
