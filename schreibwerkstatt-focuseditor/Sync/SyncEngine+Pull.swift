//
//  SyncEngine+Pull.swift
//  schreibwerkstatt-focuseditor
//
//  Pull- und Delete-Reconcile-Pfad der SyncEngine. Pull: je Buch
//  `GET /content/books/:id/sync` mit Keyset-Cursor, bis `has_more=false`.
//  Server-Seiten landen im Store — ABER niemals über lokal ungepushte
//  Änderungen (die löst der Push/Merge auf). Löschungen kommen mit demselben
//  Aufruf (`deleted[]`); das gedrosselte Delete-Reconcile gegen den Buch-Tree
//  bleibt als Netz für alles, was dort fehlt (Voll-Pull, gedeckelte Liste,
//  in ein anderes Buch verschobene Seiten, ältere Server). Kern, State und
//  Konflikt-UI liegen in SyncEngine.swift; der Push-Pfad in SyncEngine+Push.swift.
//

import Foundation
import OSLog

extension SyncEngine {

    // MARK: - Pull

    func pullDeltas() async throws {
        // Bücherliste auffrischen: beim ersten Mal (leer) zwingend, danach
        // gedrosselt — sonst würden in der Web-App neu angelegte Bücher nie
        // gepullt.
        let booksDue: Bool = {
            guard let last = lastBooksRefreshAt else { return true }
            return Date().timeIntervalSince(last) >= booksRefreshInterval
        }()
        if stateStore.state.bookIds.isEmpty || booksDue {
            let books = try await reachableSend {
                try await api.send("/content/books", method: .GET, decode: [BookDTO].self)
            }
            lastBooksRefreshAt = Date()
            let ids = books.map(\.id)
            // `GET /content/books` ist AUTORITATIV: die vollständige Liste der für
            // diesen User zugänglichen Bücher. Buch-IDs, die nicht (mehr) darin
            // stehen — etwa von einem anderen Server (Namespace-Altlast) oder nach
            // Zugriffsentzug —, werden NICHT gepollt; sonst läuft jeder Tick in ein
            // `NO_BOOK_ACCESS` (Server-Log-Flut). Darum die bekannte Liste auf den
            // Server-Bestand kürzen, statt sie nur zu vereinigen. Schutz gegen eine
            // transient leere Antwort: nur kürzen, wenn die Liste nicht leer ist
            // (eine echte leere Antwort lässt der nächste Tick erneut prüfen).
            if ids.isEmpty {
                log.notice("Bücherliste leer — Buch-IDs unverändert gelassen (kein Prune)")
            } else {
                let valid = Set(ids)
                let dropped = stateStore.state.bookIds.filter { !valid.contains($0) }
                stateStore.mutate { state in
                    // Cursor verschwundener Bücher mit aufräumen (kein toter Ballast).
                    for id in dropped { state.cursors[id] = nil }
                    state.bookIds = ids   // Server-Reihenfolge, autoritativ (gekürzt)
                }
                if !dropped.isEmpty {
                    log.info("Buch-IDs gekürzt: \(dropped.map(String.init).joined(separator: ","), privacy: .public) nicht (mehr) zugänglich")
                }
            }
        }

        try ensureNotSuperseded()
        for bookId in stateStore.state.bookIds {
            do {
                try await pullBook(bookId)
            } catch AuthError.unauthorized {
                // Session beendet → ganzen Sync abbrechen.
                throw AuthError.unauthorized
            } catch SyncSuperseded.serverSwitch {
                throw SyncSuperseded.serverSwitch
            } catch {
                // Netzfehler/Timeout bei einem Buch blockiert die restlichen nicht.
                // Server-Fehler zählen für die Status-Anzeige (s. `runIssues`).
                if case AuthError.server = error { runIssues += 1 }
                log.error("Pull Buch \(bookId) fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                if isServerGone { return }
            }
        }
    }

    private func pullBook(_ bookId: Int) async throws {
        var cursor = stateStore.state.cursors[bookId] ?? SyncCursorDTO(since: nil, since_id: 0)

        // Harte Obergrenze gegen ein endloses Paging bei fehlerhaftem Server-
        // Cursor (oszillierend/nicht-monoton). Bei 200 Seiten/Page deckt das
        // sehr große Bücher ab; wird sie erreicht, beim nächsten Tick weiter.
        let maxPages = 500
        var pageCount = 0

        while true {
            pageCount += 1
            if pageCount > maxPages {
                log.notice("Pull Buch \(bookId, privacy: .public): Paging-Limit (\(maxPages, privacy: .public)) erreicht — beim nächsten Tick weiter")
                break
            }
            let resp = try await reachableSend {
                try await api.send(syncPath(bookId: bookId, cursor: cursor),
                                   method: .GET,
                                   decode: BookSyncResponse.self)
            }
            // Serverwechsel während des GET → weder Seiten noch Cursor in den
            // Zustand des NEUEN Servers schreiben.
            try ensureNotSuperseded()

            try await applyPulledPages(resp.pages, bookId: bookId)
            try await applyDeletions(resp, bookId: bookId)

            // Cursor vorrücken + persistieren (robust gegen Abbruch mittendrin).
            try ensureNotSuperseded()
            let previous = cursor
            stateStore.mutate { $0.cursors[bookId] = resp.cursor }

            // Schutz gegen Endlosschleife, falls der Cursor nicht vorrückt.
            if !resp.has_more || resp.pages.isEmpty { break }
            // Server meldet `has_more`, liefert aber denselben Cursor zurück
            // (Server-Bug) → nicht ewig pagen, beim nächsten Tick neu ansetzen.
            if resp.cursor == previous {
                log.notice("Pull Buch \(bookId, privacy: .public): Cursor rückt nicht vor — Schleife abgebrochen")
                break
            }
            cursor = resp.cursor
        }
    }

    private func applyPulledPages(_ pulled: [SyncPageDTO], bookId: Int) async throws {
        guard !pulled.isEmpty else { return }
        let known = try await store.serverBaseISOs(ids: pulled.map { String($0.page_id) })
        for p in pulled {
            try ensureNotSuperseded()
            let pid = String(p.page_id)
            // Ohne lesbares `updated_at` gibt es keine gültige Konflikt-Basis (PUT
            // braucht den exakten ISO-String). Der Cursor rückt trotzdem darüber
            // hinweg — die Seite kommt mit ihrer nächsten Änderung wieder (ein
            // Server-Datenfehler, kein Netzproblem).
            guard let stamp = p.updated_at.flatMap(ISOTime.stamp) else {
                log.notice("Pull übersprungen (updated_at fehlt/unlesbar): \(pid, privacy: .public)")
                continue
            }
            // Echo des eigenen, eben gepushten Edits: `/sync` liefert bewusst auch
            // eigene Edits zurück, und nach dem Push steht unsere Basis bereits auf
            // genau diesem Stempel. NICHT erneut übernehmen und vor allem die offene
            // Seite NICHT neu laden — sonst flackert nach jedem Auto-Save die
            // Live-Statistik (Wortzahl/„heute"). Fremd-Edits tragen einen anderen.
            if known[pid] == stamp.iso { continue }
            let page = ServerPage(id: pid, html: p.html ?? "", pageName: p.page_name,
                                  bookId: bookId, chapterId: p.chapter_id, stamp: stamp)
            if try await !applyPulled(page) {
                missedPages.insert(pid)
                log.notice("Pull übersprungen (lokale Änderung offen): \(pid, privacy: .public)")
            }
        }
    }

    /// Übernimmt einen gezogenen Server-Stand, wenn lokal nichts offen ist — weder
    /// in der Outbox (Prüfung und Write in einer Transaktion) noch als ungesicherter
    /// Text im Editor. `false` = übersprungen, die Basis bleibt alt: der nächste
    /// Push läuft bewusst in ein 409 und löst per Block-Merge auf.
    private func applyPulled(_ page: ServerPage) async throws -> Bool {
        guard !isDirtyInEditor(page.id) else { return false }
        let previous = editor?.openPageId == page.id ? try await store.syncBase(id: page.id) : nil
        guard try await store.applyServerPageIfClean(page) else { return false }
        missedPages.remove(page.id)
        // Saubere, offene Seite still in der WebView neu laden; lehnt der Editor ab
        // (inzwischen getippt), Basis zurückdrehen.
        if let previous {
            await reloadOpenPageOrRevertBase(page.id, html: page.html, ms: page.stamp.millis, previous: previous)
        }
        return true
    }

    private func isDirtyInEditor(_ pid: String) -> Bool {
        editor?.openPageId == pid && (editor?.isDirty(pid) ?? false)
    }

    // MARK: - Einzelne Seiten

    /// Gezielter Pull beim ÖFFNEN einer Seite: holt sofort ihren frischen
    /// Server-Stand, statt aufs Poll-Intervall zu warten — unabhängig von Pause/
    /// manuellem Modus (Öffnen ist eine bewusste Nutzeraktion). Gleiche Regeln wie
    /// der Buch-Pull. Best-effort und still. Läuft schon ein Durchlauf, erfasst der
    /// die Seite ohnehin.
    func pullPage(pageId pid: String) async {
        guard canStartSinglePull else { return }
        try? await exclusively { await pullSinglePage(pid) }
    }

    /// Holt Seiten nach, die der Pull wegen einer lokalen Änderung übersprungen hat
    /// und die inzwischen sauber sind.
    func catchUpMissedPages() async throws {
        for pid in missedPages.sorted() {
            guard try await store.outboxEntry(id: pid) == nil, !isDirtyInEditor(pid) else { continue }
            await pullSinglePage(pid)
            try ensureCanContinue()
        }
    }

    private func pullSinglePage(_ pid: String) async {
        do {
            guard try await store.outboxEntry(id: pid) == nil, !isDirtyInEditor(pid) else { return }
            let resp = try await reachableSend { try await pages.fetch(pid) }
            try ensureNotSuperseded()
            // `book_id`/`chapter_id` fehlen hier ggf. — nil lässt den vorhandenen
            // Wert stehen, der Reconcile-Backfill trägt ihn sonst nach.
            guard let page = resp.serverPage,
                  try await store.serverBaseISO(id: pid) != page.stamp.iso else {
                missedPages.remove(pid)
                return
            }
            if try await !applyPulled(page) { missedPages.insert(pid) }
        } catch let AuthError.server(status, _, _) where status == 404 {
            // Die Löschung selbst kommt über `deleted[]` bzw. den Tree-Abgleich.
            missedPages.remove(pid)
        } catch {
            // 401 beendet die Session ohnehin im APIClient.
            log.info("Einzel-Pull \(pid, privacy: .public) übersprungen: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Übernimmt die vom Server gemeldeten Löschungen (`deleted[]`). Der Server
    /// wiederholt sie, solange der Cursor nicht weiterrückt → idempotent, und nur
    /// für Seiten, die lokal in GENAU diesem Buch liegen.
    private func applyDeletions(_ resp: BookSyncResponse, bookId: Int) async throws {
        for d in resp.deleted ?? [] {
            let pid = String(d.page_id)
            try ensureNotSuperseded()
            guard let local = try await store.page(id: pid), local.bookId == bookId else { continue }
            // Lokaler Server-Stand jünger als die Löschung → die Meldung ist überholt.
            if let deletedAt = d.deleted_at.flatMap(ISOTime.millis),
               let base = local.baseUpdatedAt, base > deletedAt { continue }
            try await removeGonePage(pid, reason: "deleted")
        }
        // Gedeckelte Liste (`deleted_has_more`): den Rest holt der Tree-Abgleich.
    }

    /// Entfernt eine serverseitig verschwundene Seite lokal — aber nie, solange
    /// sie im Editor offen ist (der Text stünde sonst ohne Zeile im Spiegel, und
    /// der nächste Save legte sie als Waise neu an) oder eine lokale Änderung
    /// ungepusht ist. Beides endet beim nächsten Push als sichtbarer Konflikt
    /// (404) bzw. wird nach dem Schliessen vom Tree-Abgleich nachgeholt.
    private func removeGonePage(_ pid: String, reason: String) async throws {
        if editor?.openPageId == pid {
            log.notice("Löschung (\(reason, privacy: .public)): \(pid, privacy: .public) im Editor offen — behalten")
            return
        }
        // Die Outbox-Prüfung läuft in DERSELBEN Transaktion wie das Löschen — eine
        // vorab gelesene Liste veraltete über die awaits hinweg, und ein Save, der
        // dazwischen einging, wäre samt Outbox-Eintrag mit gelöscht worden.
        guard try await store.deletePageIfClean(id: pid) else {
            log.notice("Löschung (\(reason, privacy: .public)): \(pid, privacy: .public) hat offene Outbox — behalten")
            return
        }
        forgetPage(pid)
        log.info("Lokale Seite \(pid, privacy: .public) entfernt (serverseitig gelöscht, \(reason, privacy: .public))")
    }

    /// Baut `/content/books/:id/sync?…` mit korrekt kodiertem Cursor.
    private func syncPath(bookId: Int, cursor: SyncCursorDTO) -> String {
        var path = "/content/books/\(bookId)/sync?limit=200"
        if let since = cursor.since,
           let encoded = since.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&since=\(encoded)&since_id=\(cursor.since_id)"
        }
        return path
    }

    /// Cursor verwerfen → der nächste Tick zieht jedes Buch voll und stellt die
    /// Basen neu fest (der Aufrufer hat sie im Spiegel geleert); Seiten mit offener Outbox klärt
    /// `repairStalledSyncBases` (Basis nur bei unverändertem Server, sonst Merge).
    func resetForFullPull() {
        stateStore.mutate {
            $0.cursors = [:]
            $0.legacyBaseISO = [:]
        }
    }

    // MARK: - Delete-Reconcile

    /// Entfernt lokal Seiten, die der Server nicht mehr kennt — das Netz hinter
    /// `applyDeletions`; der Soll-Bestand kommt aus dem Buch-Tree.
    /// Gedrosselt (≤ 1×/`reconcileInterval`), da je Buch ein Tree-Fetch anfällt.
    func reconcileDeletesIfDue() async {
        let now = Date()
        if let last = lastReconcileAt, now.timeIntervalSince(last) < reconcileInterval { return }
        lastReconcileAt = now

        // Verwaiste Seiten (bookId == nil) einmal ermitteln — der Buch-Abgleich
        // unten trägt ihr Buch nach, sobald ein Tree sie als seine Seite ausweist.
        let orphans = Set((try? await store.pageIdsWithoutBook()) ?? [])

        for bookId in stateStore.state.bookIds {
            do {
                try await reconcileBookDeletes(bookId, orphans: orphans)
            } catch {
                // Ein Tree-Fehler (offline/Serverproblem) darf die anderen Bücher
                // nicht blockieren und nichts löschen — beim nächsten Mal erneut.
                log.notice("Reconcile Buch \(bookId, privacy: .public) übersprungen: \(error.localizedDescription, privacy: .public)")
                if isServerGone { return }
            }
        }
    }

    private func reconcileBookDeletes(_ bookId: Int, orphans: Set<String>) async throws {
        // Bestand VOR dem Tree-Abruf: eine Seite, die lokal erst danach entsteht
        // (z. B. „Neuer Abschnitt" während des Abrufs), kann der Tree noch gar nicht
        // kennen — sie würde sonst sofort wieder gelöscht. Über die IDs statt über
        // Zeitstempel: Server- und Mac-Uhr gehen nicht gleich.
        let knownBefore = Set(try await store.list(bookId: bookId).map(\.id)).union(orphans)
        // Buch-Tree EINMAL holen → Soll-IDs (Delete-Reconcile) + Kapitel-Zuordnung
        // (Waisen-Backfill) aus derselben Antwort.
        let treePages = ContentAPI.flattenTreePages(
            try await reachableSend { try await content.tree(bookId: bookId) })
        guard !isSuperseded else { return }
        // Soll: alle Seiten, die der Server-Tree für das Buch kennt.
        let soll = Set(treePages.map { String($0.id) })

        // Datenverlust-Schutz: Ein leerer Tree ist verdächtig (transienter
        // Server-200 mit leerem Array, halb-deployter Endpoint, frische Buch-ID)
        // und würde JEDE lokale, saubere Seite löschen — die der cursor-
        // inkrementelle Pull NICHT von selbst zurückbringt. In dem Fall lieber
        // nichts tun und beim nächsten Lauf erneut prüfen.
        guard !soll.isEmpty else {
            log.notice("Reconcile Buch \(bookId, privacy: .public) übersprungen: leerer Server-Tree")
            return
        }

        // Waisen-Backfill: Seiten ohne Buch, die dieser Tree als seine ausweist,
        // ihr Buch (+ Kapitel) nachtragen. Reine Metadaten — kein Datenverlust,
        // greift auch bei dirty/ungepushten Seiten, die der Pull überspringt.
        // (Ursache: `/content/pages/:id` im Bridge-Nachladen liefert kein book_id.)
        if !orphans.isEmpty {
            let chapterOf = Dictionary(treePages.map { (String($0.id), $0.chapterId) },
                                       uniquingKeysWith: { first, _ in first })
            for pid in orphans where soll.contains(pid) {
                try await store.assignBook(pageId: pid, bookId: bookId, chapterId: chapterOf[pid] ?? nil)
                log.info("Reconcile: verwaiste Seite \(pid, privacy: .public) Buch \(bookId, privacy: .public) zugeordnet")
            }
        }

        // Ist: lokal gespiegelte Seiten dieses Buchs (nach dem Backfill, damit
        // eben zugeordnete Waisen mit erfasst sind).
        let ist = try await store.list(bookId: bookId)
        guard !ist.isEmpty else { return }

        for pid in ist.map(\.id) where knownBefore.contains(pid) && !soll.contains(pid) {
            try await removeGonePage(pid, reason: "tree")
        }
    }

    // MARK: - Offene Seite neu laden

    /// Nach Übernahme eines Server-Stands (Basis + Ancestor schon vorgerückt):
    /// die offene Seite still neu laden. Swifts Sicht „offen + sauber" ist über
    /// die IPC immer etwas alt — der Editor prüft darum selbst und lehnt ab, wenn
    /// inzwischen getippt wurde. Dann (oder wenn inzwischen ein Save in der
    /// Outbox liegt, der noch auf dem ALTEN Stand beruht) die Basis zurückdrehen:
    /// der nächste Push läuft so in ein 409 und merged die Server-Änderung ein,
    /// statt sie ohne Merge zu überschreiben. Zurückdrehen ist immer sicher —
    /// schlimmstenfalls kostet es einen Merge-Roundtrip oder einen erneuten Pull.
    func reloadOpenPageOrRevertBase(_ pid: String, html: String, ms: Double,
                                    previous: SyncBase) async {
        var declined = false
        if let editor, editor.openPageId == pid {
            declined = !(await editor.reloadPage(pageId: pid, html: html,
                                                 baseUpdatedAt: ms, force: false))
        }
        let savedMeanwhile = ((try? await store.outboxEntry(id: pid)) ?? nil) != nil
        guard declined || savedMeanwhile else { return }
        try? await store.setSyncBase(previous, id: pid)
        missedPages.insert(pid)
        log.notice("Reload der offenen Seite abgelehnt/überholt — Basis zurückgedreht: \(pid, privacy: .public)")
    }
}
