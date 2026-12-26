//
//  SyncEngine+Conflicts.swift
//  schreibwerkstatt-focuseditor
//
//  Manuelle Auflösung durch den Nutzer: Konflikt-Ansicht (lokal ⇄ Server),
//  „Meinen Stand behalten" / „Server-Stand übernehmen" (je nur für die
//  kollidierenden Absätze, per 3-Wege-Block-Merge) — und der verbindliche
//  Übernahme-Pfad für eine wiederhergestellte frühere Fassung. Ausgelagert aus
//  SyncEngine.swift (Zeilen-Guard); der automatische 409-Merge liegt im
//  Push-Pfad (SyncEngine+Push.swift).
//

import Foundation
import OSLog

extension SyncEngine {

    // MARK: - Konfliktliste

    func recordConflict(pageId: String, serverUpdatedAt: String?, serverEditorName: String?) async {
        // Während des Pushs lokal gelöscht → es gibt nichts mehr aufzulösen.
        guard let stored = (try? await store.page(id: pageId)) ?? nil else { return }
        let conflict = SyncConflict(pageId: pageId,
                                    pageName: stored.pageName ?? stored.title,
                                    serverUpdatedAt: serverUpdatedAt,
                                    serverEditorName: serverEditorName)
        if let idx = conflicts.firstIndex(where: { $0.pageId == pageId }) {
            conflicts[idx] = conflict
        } else {
            conflicts.append(conflict)
        }
    }

    /// Konflikt aufgelöst — der nächste Push nimmt die Seite wieder mit.
    func clearConflict(pageId: String) {
        conflicts.removeAll { $0.pageId == pageId }
    }

    /// Alles vergessen, was der Sync sich zu einer gelöschten Seite merkt. Ohne das
    /// bliebe ein Konflikt stehen, den niemand mehr auflösen kann.
    func forgetPage(_ pageId: String) {
        clearConflict(pageId: pageId)
        lockedUntil[pageId] = nil
        autoMergeRe409[pageId] = nil
        rejectedPushes[pageId] = nil
        missedPages.remove(pageId)
    }

    func refreshPendingCount() async {
        pendingCount = (try? await store.pendingCount()) ?? pendingCount
    }

    // MARK: - Ansicht

    /// Lokaler (ungepushter) + frischer Server-Stand eines Konflikts — Grundlage
    /// für die Nebeneinander-Ansicht der `ConflictResolutionView`. Lokal aus der
    /// Outbox (Fallback: Store), Server per Online-GET (wie `resolveConflict`).
    struct ConflictContents: Equatable {
        let localHtml: String
        let serverHtml: String
        let serverUpdatedAt: String?
    }

    enum ConflictLoad: Equatable {
        case contents(ConflictContents)
        /// Der Server kennt den Abschnitt nicht mehr (404) — es gibt nichts zu
        /// vergleichen, nur den lokalen Text zu retten oder zu verwerfen.
        case serverGone(localHtml: String)
        /// Server nicht erreichbar oder kein lokaler Stand (mehr).
        case failed
    }

    func conflictContents(pageId pid: String) async -> ConflictLoad {
        guard let localHtml = await localConflictHtml(pid) else { return .failed }
        do {
            let serverPage = try await pages.fetch(pid)
            return .contents(ConflictContents(localHtml: localHtml,
                                              serverHtml: serverPage.html ?? "",
                                              serverUpdatedAt: serverPage.updated_at))
        } catch let AuthError.server(status, _, _) where status == 404 {
            return .serverGone(localHtml: localHtml)
        } catch {
            return .failed
        }
    }

    private func localConflictHtml(_ pid: String) async -> String? {
        if let entry = (try? await store.outboxEntry(id: pid)) ?? nil { return entry.html }
        return ((try? await store.page(id: pid)) ?? nil)?.html
    }

    // MARK: - Abschnitt serverseitig gelöscht

    /// Rettet den lokalen Text eines serverseitig gelöschten Abschnitts als NEUEN
    /// Abschnitt (`POST /content/pages`) und räumt erst danach den alten lokal weg.
    /// `beforeRemoval` läuft unmittelbar vor dem Löschen: der Aufrufer schliesst
    /// dort den alten Abschnitt im Editor. Wirft, ohne lokal etwas zu verändern,
    /// wenn das Anlegen scheitert. Liefert die ID des neuen Abschnitts.
    func recreateGonePage(pageId pid: String, fallbackBookId: Int?,
                          beforeRemoval: (String) -> Void) async throws -> Int? {
        await editor?.flushDraftSave()
        return try await exclusively {
            guard let html = await localConflictHtml(pid) else { return nil }
            let old = try await store.page(id: pid)
            guard let bookId = old?.bookId ?? fallbackBookId else { return nil }
            let name = old?.pageName ?? old?.title ?? t("conflict.gone.recreatedName")

            let created: PushResponse
            do {
                created = try await pages.create(CreatePageRequest(book_id: bookId, chapter_id: old?.chapterId,
                                                                   name: name, html: html))
            } catch let AuthError.server(status, _, _) where status == 400 && old?.chapterId != nil {
                // Das Kapitel ist mit dem Abschnitt verschwunden → auf Buchebene anlegen.
                created = try await pages.create(CreatePageRequest(book_id: bookId, chapter_id: nil,
                                                                   name: name, html: html))
            }
            try ensureNotSuperseded()
            let newId = String(created.id)
            // Die Antwort trägt den Text, wie ihn der Server abgelegt hat.
            try await store.applyServerPage(ServerPage(
                id: newId, html: created.html ?? html, pageName: created.name ?? name,
                bookId: created.book_id ?? bookId, chapterId: created.chapter_id,
                stamp: ISOTime.stamp(created.updated_at, fallback: Date().timeIntervalSince1970 * 1000)))

            // Während des Anlegens weitergetippt? Dann gehört der jüngste Stand als
            // reguläre lokale Änderung in den neuen Abschnitt.
            await editor?.flushDraftSave()
            if let latest = await localConflictHtml(pid), latest != html {
                _ = try await store.save(id: newId, html: latest, baseUpdatedAt: nil)
            }
            beforeRemoval(pid)
            try await removeDiscarded(pid)
            log.info("Gelöschter Abschnitt \(pid, privacy: .public) als neuer Abschnitt \(newId, privacy: .public) angelegt")
            return created.id
        }
    }

    /// Verwirft den lokalen Stand eines serverseitig gelöschten Abschnitts samt
    /// Outbox-Eintrag und Konflikt. Nur auf ausdrückliche Nutzer-Wahl.
    func discardGonePage(pageId pid: String) async throws {
        try await exclusively { try await removeDiscarded(pid) }
    }

    private func removeDiscarded(_ pid: String) async throws {
        try await store.deletePage(id: pid)
        forgetPage(pid)
        lastError = nil
        await refreshPendingCount()
    }

    // MARK: - Auflösung

    /// Manuelle Konflikt-Auflösung aus der UI. Die Wahl betrifft NUR die
    /// kollidierenden Absätze: beide Varianten rechnen denselben 3-Wege-Block-
    /// Merge wie der Auto-Merge im Push-Pfad, damit Absätze, die nur EINE Seite
    /// geändert hat, nicht still verloren gehen.
    ///  • `keepLocal == true`: Kollisionen → lokal, Rest gemergt (`merged`),
    ///    gegen den frischen Server-`updated_at` gepusht.
    ///  • `keepLocal == false`: Kollisionen → Server, Rest gemergt
    ///    (`mergedRemote`). Bleibt dabei nichts Lokales übrig, wird der
    ///    Server-Stand schlicht übernommen (`adoptServerState`).
    /// Rückfall auf „alles oder nichts" (rohes Outbox-HTML erzwingen bzw.
    /// Server-Stand übernehmen) nur ohne Merge-Ancestor oder wenn der Merge
    /// wirft/in den Timeout läuft. Der Force-Push bleibt damit der Ausweg aus
    /// einem „klebrigen" Konflikt mit falscher Basis (z. B. nach Serverwechsel).
    /// Verworfen wird nur auf ausdrückliche Nutzer-Wahl (CLAUDE.md).
    ///
    /// `false` = nicht aufgelöst; der Konflikt bleibt, der Grund steht in
    /// `lastError`.
    @discardableResult
    func resolveConflict(pageId pid: String, keepLocal: Bool) async -> Bool {
        // Was noch nur im Editor steht, gehört zum lokalen Stand.
        await editor?.flushDraftSave()
        do {
            return try await exclusively {
                guard conflicts.contains(where: { $0.pageId == pid }) else { return true }
                try await resolve(pid, keepLocal: keepLocal)
                clearConflict(pageId: pid)
                rejectedPushes[pid] = nil
                lastError = nil
                await refreshPendingCount()
                return true
            }
        } catch SyncSuperseded.serverSwitch {
            return false
        } catch {
            lastError = error.userMessage
            log.error("Konflikt-Auflösung \(pid, privacy: .public) fehlgeschlagen: \(error.userMessage, privacy: .public)")
            return false
        }
    }

    private func resolve(_ pid: String, keepLocal: Bool) async throws {
        // Frischen Server-Stand holen — liefert die exakte `updated_at`-Basis,
        // die das Überschreiben (PUT) bzw. das Übernehmen braucht.
        let serverPage: PushResponse
        do {
            serverPage = try await pages.fetch(pid)
        } catch let AuthError.server(status, _, _) where status == 404 {
            // Seite inzwischen serverseitig weg (PUT kann nicht anlegen). Der
            // Konflikt bleibt stehen — löschte man nur die Anzeige, erfasste ihn der
            // nächste Sync sofort wieder. Beim erneuten Öffnen bietet das Sheet
            // `recreateGonePage`/`discardGonePage` an.
            try ensureNotSuperseded()
            try await store.clearServerBaseISO(id: pid)
            throw ResolutionError.serverGone
        }
        try ensureNotSuperseded()

        let entry = try await store.outboxEntry(id: pid)
        let serverHtml = serverPage.html ?? ""
        let outcome: MergeOutcome? = if let entry {
            await resolutionMerge(pageId: pid, local: entry.html, server: serverHtml)
        } else {
            nil
        }
        try ensureNotSuperseded()

        if keepLocal {
            guard let entry else {
                // Kein lokaler Outbox-Stand mehr (z. B. zwischenzeitlich quittiert)
                // → nichts zu erzwingen, nur Basis auf den Server stellen.
                try await store.setSyncBase(SyncBase(iso: serverPage.updated_at, ancestor: serverHtml), id: pid)
                return
            }
            try await pushResolution(html: outcome?.merged ?? entry.html, merged: outcome != nil,
                                     entry: entry, serverPage: serverPage)
        } else if let entry, let outcome, let remote = outcome.mergedRemote,
                  !outcome.remoteUnchanged, remote != serverHtml {
            // Lokale Änderungen ohne Kollision bleiben erhalten → pushen.
            try await pushResolution(html: remote, merged: true, entry: entry, serverPage: serverPage)
        } else {
            // Server-Stand übernehmen (nichts Lokales ohne Kollision übrig, oder
            // kein Merge möglich). Nutzer hat „Server übernehmen" gewählt → auch
            // eine dirty offene Seite wird ersetzt.
            try await adoptServerState(pageId: pid, serverPage: serverPage, entry: entry)
        }
        log.info("Konflikt aufgelöst (\(keepLocal ? "lokal" : "Server", privacy: .public), \(outcome != nil ? "gemergt" : "ganze Seite", privacy: .public)): \(pid, privacy: .public)")
    }

    enum ResolutionError: LocalizedError {
        case serverGone
        /// Während der Übernahme kam ein neuer lokaler Stand dazu.
        case changedMeanwhile

        var errorDescription: String? {
            switch self {
            case .serverGone: t("sync.conflict.serverGone")
            case .changedMeanwhile: t("sync.conflict.changedMeanwhile")
            }
        }
    }

    /// 3-Wege-Merge für die manuelle Auflösung. `nil` = kein Merge möglich
    /// (kein Editor, kein Merge-Ancestor, Merge wirft/Timeout) → der Aufrufer
    /// fällt auf das alte „alles oder nichts" zurück.
    private func resolutionMerge(pageId pid: String, local: String, server: String) async -> MergeOutcome? {
        guard let editor,
              let base = try? await store.serverBaseHtml(id: pid),
              !base.isEmpty else {
            log.notice("Konflikt-Auflösung \(pid, privacy: .public): kein Merge-Ancestor/Editor — ganze Seite")
            return nil
        }
        do {
            return try await editor.merge3(base: base, local: local, server: server)
        } catch {
            let detail = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                ?? error.localizedDescription
            log.notice("Konflikt-Auflösung \(pid, privacy: .public): Merge nicht verfügbar — ganze Seite: \(detail, privacy: .public)")
            return nil
        }
    }

    /// Pusht den aufgelösten Stand gegen den frischen Server-`updated_at`.
    /// `merged == false` ist der Force-Push des rohen Outbox-HTML (Rückfall):
    /// Spiegel und Editor tragen diesen Stand schon. `merged == true`: das
    /// gepushte HTML enthält auch Server-Absätze → in den Spiegel schreiben und
    /// die offene Seite neu laden.
    private func pushResolution(html: String, merged: Bool,
                                entry: OutboxEntry, serverPage: PushResponse) async throws {
        let pid = entry.pageId
        let resp = try await pages.update(pid, PushRequest(html: html, expected_updated_at: serverPage.updated_at))
        try ensureNotSuperseded()
        let stamp = ISOTime.stamp(resp.updated_at, fallback: entry.queuedAt)
        guard merged else {
            try await store.markPushed(entry, stamp: stamp)
            return
        }
        // `false` = Save während des PUT; dessen Basis hat der Store gesetzt.
        guard try await store.applyMergedPush(entry, html: html, stamp: stamp) else { return }
        // Der Editor trägt noch `entry.html`. Lehnt er den Reload ab (inzwischen
        // getippt) oder liegt schon ein neuer Save vor, wird `entry.html` der
        // Ancestor und die ISO-Basis bleibt alt → der nächste Push merged nur die
        // jüngsten Zeichen ein.
        await reloadOpenPageOrRevertBase(pid, html: html, ms: stamp.millis,
                                         previous: SyncBase(iso: serverPage.updated_at, ancestor: entry.html))
    }

    /// Vorlauf einer Wiederherstellung: Draft sichern (`flush`), pushen — und den
    /// Server-Stempel liefern, den der Nutzer beim Bestätigen vor sich hatte
    /// (`expected_updated_at` am Restore).
    ///
    /// Der Durchlauf selbst bewegt die Basis: durch den eigenen Push (gehört zum
    /// gesehenen Stand → neuer Stempel) oder durch eine fremde Änderung, die der
    /// Pull bzw. Merge eben erst hereinholt (nie gesehen → alter Stempel, der
    /// Server antwortet 409 und der Nutzer wird gefragt). Unterscheidbar am
    /// Ancestor: nach einem reinen eigenen Push ist er genau das gepushte HTML.
    func prepareRestore(pageId pid: String, flush: () async -> Void) async -> String? {
        let seen = try? await store.serverBaseISO(id: pid)
        await flush()
        let own = (try? await store.outboxEntry(id: pid)) ?? nil
        await syncNow(manual: true)
        let now = (try? await store.syncBase(id: pid)) ?? SyncBase()
        guard let seen else { return now.iso }
        guard let own, now.ancestor == own.html else { return seen }
        return now.iso ?? seen
    }

    /// Nach einer serverseitig wiederhergestellten früheren Fassung: den
    /// Server-Stand der Seite VERBINDLICH übernehmen — wie „Server übernehmen"
    /// im Konflikt. Ein gewöhnlicher Pull reicht nicht: er überspringt eine Seite
    /// mit Outbox-Eintrag oder dirty Editor, und genau dann (etwa nach dem
    /// versehentlichen ⌘Z, das die Wiederherstellung auslöste) pushte der alte
    /// lokale Stand die Wiederherstellung per Merge wieder weg. Der Aufrufer hat
    /// vorher gesichert und synchronisiert (`PageRevisionStore.prepare`), damit
    /// der verworfene lokale Stand selbst als Revision am Server liegt.
    @discardableResult
    func adoptServerStateAfterRestore(pageId pid: String) async -> Bool {
        do {
            try await exclusively {
                let serverPage = try await pages.fetch(pid)
                try ensureNotSuperseded()
                let entry = try await store.outboxEntry(id: pid)
                try await adoptServerState(pageId: pid, serverPage: serverPage, entry: entry)
                clearConflict(pageId: pid)
                lastError = nil
                await refreshPendingCount()
            }
            return true
        } catch {
            // Der Pull holt die Seite nach, sobald lokal nichts mehr offen ist.
            missedPages.insert(pid)
            log.notice("Restore-Übernahme \(pid, privacy: .public) fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Server-Stand samt Basis übernehmen, den Outbox-Eintrag verwerfen und die
    /// offene Seite — auch dirty — neu laden. Der Store macht das in EINER
    /// Transaktion und nur, wenn seit dem Lesen kein neuer Save dazukam.
    private func adoptServerState(pageId pid: String, serverPage: PushResponse,
                                  entry: OutboxEntry?) async throws {
        let page = ServerPage(id: pid, html: serverPage.html ?? "",
                              stamp: ISOTime.stamp(serverPage.updated_at,
                                                   fallback: Date().timeIntervalSince1970 * 1000))
        guard try await store.adoptServerPage(page, replacing: entry?.queuedAt) else {
            throw ResolutionError.changedMeanwhile
        }
        if editor?.openPageId == pid {
            await editor?.reloadPage(pageId: pid, html: page.html, baseUpdatedAt: page.stamp.millis, force: true)
        }
    }
}
