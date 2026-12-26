//
//  SyncEngine+Push.swift
//  schreibwerkstatt-focuseditor
//
//  Push-Pfad der SyncEngine: drainiert die Outbox des LocalStore →
//  `PUT /content/pages/:id` mit `expected_updated_at` (exakte Server-ISO-Basis).
//  200 → Basis vorrücken; 409 → 3-Wege-Block-Merge (sonst Konflikt erfassen,
//  kein Last-Write-Wins); 404/423 → defensiv überspringen. Kern, State und
//  Konflikt-UI liegen in SyncEngine.swift; der Pull-Pfad in SyncEngine+Pull.swift.
//

import Foundation
import OSLog

extension SyncEngine {

    /// Repariert Seiten im Sync-Deadlock: Outbox-Eintrag vorhanden, aber keine
    /// `serverBaseISO` → Push überspringt ("noch nicht gepullt"), Pull überspringt
    /// (Outbox-Eintrag → Datenverlust-Schutz). Holt den Server-Stand dieser Seiten
    /// und setzt die Basis, damit der nächste Push gegen eine gültige Basis läuft.
    ///
    /// Läuft zu Beginn jedes `syncNow`-Durchlaufs VOR `pushOutbox()`. Idempotent:
    /// setzt nur, wenn noch keine Basis existiert. Seiten ohne Buch (Waisen) werden
    /// übersprungen — die erfasst der Push-Pfad als Konflikt.
    ///
    /// Datenverlust-Schutz: die Basis wird nur dann auf den aktuellen Server-Stand
    /// gesetzt, wenn der Server seit der Basis der LOKALEN Änderung unverändert ist
    /// (gleicher Stempel). Sonst — Server inzwischen bewegt, oder die lokale Basis
    /// ist unbekannt (verlorener/korrupter Sync-Zustand) — wäre „Basis = jetzt" ein
    /// stilles Last-Write-Wins über fremde Änderungen. Dann sofort der 3-Wege-Merge
    /// (kollisionsfrei → still, sonst Konflikt-UI). Ein 404 (Seite serverseitig
    /// weg) wird als sichtbarer Konflikt erfasst, statt jeden Tick neu zu fragen.
    func repairStalledSyncBases() async {
        let entries: [OutboxEntry]
        do {
            entries = try await store.pendingOutbox()
        } catch {
            log.error("repairStalledSyncBases: Outbox-Lesefehler: \(error.localizedDescription, privacy: .public)")
            return
        }
        for entry in entries {
            // Nur Seiten ohne Basis reparieren (idempotent).
            guard let base = try? await store.syncBase(id: entry.pageId), base.iso == nil else { continue }
            // Offener Konflikt → die UI entscheidet, kein erneuter Server-Abruf.
            if conflicts.contains(where: { $0.pageId == entry.pageId }) { continue }
            // Seite ohne Buch → Waise, wird vom Push-Pfad als Konflikt erfasst.
            guard let stored = try? await store.page(id: entry.pageId),
                  stored.bookId != nil else { continue }
            // Server-Stand holen.
            let resp: PushResponse
            do {
                resp = try await reachableSend { try await pages.fetch(entry.pageId) }
            } catch let AuthError.server(status, _, _) where status == 404 {
                await recordConflict(pageId: entry.pageId, serverUpdatedAt: nil, serverEditorName: nil)
                log.notice("Sync-Basis-Reparatur: Seite serverseitig weg (404), als Konflikt erfasst: \(entry.pageId, privacy: .public)")
                continue
            } catch {
                if isServerGone { return }
                continue
            }
            guard !isSuperseded, let html = resp.html else { continue }
            let localBase = entry.baseUpdatedAt ?? stored.baseUpdatedAt
            if let localBase, ISOTime.millis(resp.updated_at) == localBase {
                // Server seit der Basis der lokalen Änderung unverändert → gefahrlos.
                try? await store.setSyncBase(SyncBase(iso: resp.updated_at, ancestor: html), id: entry.pageId)
                log.info("Sync-Deadlock repariert (Basis nachgesetzt): \(entry.pageId, privacy: .public)")
            } else {
                // Server bewegt oder Basis unbekannt → mergen statt überschreiben.
                log.notice("Sync-Basis-Reparatur: Server-Stand weicht ab → Merge: \(entry.pageId, privacy: .public)")
                await resolveConflict(entry: entry, conflict: nil)
                if isServerGone { return }
            }
        }
    }

    func pushOutbox() async throws {
        let entries = try await store.pendingOutbox()
        let now = Date()
        for entry in entries {
            // Selbstheilung: die 'default'-Platzhalter-Seite (Boot-Fallback bei
            // leerem/ungesynctem Buch) ist kein echter Datensatz — kein Buch,
            // keine Server-Basis. Frühere Builds persistierten sie und sie blieb
            // als nie-pushbarer „default"-Konflikt zurück. Solche Leichen hier
            // restlos tilgen (Store + Outbox + State + evtl. Konflikt), statt sie
            // erneut als Konflikt zu erfassen. (Prävention: WebAssets.savePage
            // speichert 'default' gar nicht mehr.)
            if entry.pageId == Self.placeholderPageId {
                try await store.deletePage(id: entry.pageId)
                clearConflict(pageId: entry.pageId)
                log.info("Platzhalter-Seite '\(entry.pageId, privacy: .public)' getilgt (kein echter Datensatz)")
                continue
            }

            // Unaufgelöste Konflikte nicht erneut blind pushen.
            if conflicts.contains(where: { $0.pageId == entry.pageId }) { continue }

            // Serverseitig gesperrte Seite (423) noch in der Backoff-Frist → diesen
            // Tick überspringen, statt erneut nutzlos zu pushen.
            if let until = lockedUntil[entry.pageId], until > now { continue }

            // Eben abgelehnt → noch nicht wieder. Das Problem besteht aber weiter
            // und gehört in die Status-Anzeige.
            if isWaitingAfterRejection(entry, now: now) {
                runIssues += 1
                continue
            }

            guard let base = try await store.serverBaseISO(id: entry.pageId) else {
                // Keine Server-Basis → PUT kann nur updaten, nicht anlegen
                // (Anlegen wäre POST /content/pages). Zwei Fälle unterscheiden:
                //   • Seite HAT ein Buch → sie ist nur noch nicht gepullt; der
                //     nächste Pull setzt die Basis, dann pusht sie. Still weiter.
                //   • Seite hat KEIN Buch → Waise (z. B. Rest eines früheren
                //     Servers): wird NIE gepullt (Pull ist buch-skopiert) und NIE
                //     gepusht → ihre lokalen Edits versickern lautlos. Darum als
                //     sichtbaren Konflikt erfassen (Toolbar-Indikator), statt sie
                //     ewig still zu überspringen. Lokaler Inhalt bleibt erhalten;
                //     der Konflikt-Guard oben verhindert nutzlose Re-Versuche.
                let storedBookId = ((try? await store.page(id: entry.pageId)) ?? nil)?.bookId
                if storedBookId == nil {
                    await recordConflict(pageId: entry.pageId, serverUpdatedAt: nil, serverEditorName: nil)
                    log.notice("Push-Sackgasse: Seite ohne Buch & ohne Server-Basis (Waise) als Konflikt erfasst: \(entry.pageId, privacy: .public)")
                } else {
                    log.info("Push übersprungen (keine Server-Basis, noch nicht gepullt): \(entry.pageId, privacy: .public)")
                }
                continue
            }

            do {
                guard let pushed = try await sendOutboxEntry(entry, base: base) else {
                    log.info("Push verschoben (Eintrag beim Senden ersetzt): \(entry.pageId, privacy: .public)")
                    continue
                }
                // Serverwechsel während des PUT → nichts mehr in den (neuen) Spiegel schreiben.
                try ensureNotSuperseded()
                try await confirmPush(pushed.entry, resp: pushed.resp)
            } catch let AuthError.server(status, _, body) where status == 409 {
                // Stale-Write → 3-Wege-Block-Merge versuchen, sonst Konflikt erfassen.
                let c = body.flatMap { try? APIClient.makeDecoder().decode(ConflictBody.self, from: $0) }
                await resolveConflict(entry: entry, conflict: c)
                if isServerGone { return }
            } catch let AuthError.server(status, _, body) where status == 423 {
                // Seite serverseitig gesperrt (Lektorat) — später erneut versuchen,
                // aber mit Backoff: bis zum Ablauf der Frist überspringt der Push
                // diese Seite (kein Dauer-PUT bei langem Lock). Lokaler Stand bleibt.
                // Das Lock-Ende aus dem 423-Body gilt nur als Obergrenze: die Sperre
                // läuft bis zu 30 min, wird meist aber viel früher freigegeben —
                // darum spätestens nach `lockRecheck` nachsehen. ⌘S prüft sofort
                // (`syncNow(manual:)` leert `lockedUntil`).
                let lock = body.flatMap { try? APIClient.makeDecoder().decode(LockBody.self, from: $0) }
                let until: Date
                if let expISO = lock?.expires_at, let exp = ISOTime.date(expISO), exp > now {
                    until = min(exp, now.addingTimeInterval(lockRecheck))
                } else {
                    until = now.addingTimeInterval(lockBackoff)
                }
                lockedUntil[entry.pageId] = until
                log.info("Seite gesperrt (423) bis \(until.timeIntervalSince1970, privacy: .public): \(entry.pageId, privacy: .public)")
            } catch let AuthError.server(status, _, _) where status == 404 {
                // Seite existiert serverseitig nicht mehr (PUT legt nicht an) —
                // Basis verwerfen, Inhalt aber lokal behalten (kein Datenverlust).
                // OHNE Server-Basis würde der Push die Seite ab jetzt STILL für
                // immer überspringen (Sackgasse). Darum als sichtbaren Konflikt
                // erfassen, damit der Nutzer es bemerkt; der Konflikt-Guard oben
                // verhindert zugleich nutzlose Re-Pushes.
                try await store.clearServerBaseISO(id: entry.pageId)
                await recordConflict(pageId: entry.pageId, serverUpdatedAt: nil, serverEditorName: nil)
                log.notice("Seite serverseitig nicht gefunden (404), als Konflikt erfasst: \(entry.pageId, privacy: .public)")
            } catch AuthError.unauthorized {
                // Session beendet → ganzen Sync abbrechen (kein blindes Weiterpushen).
                throw AuthError.unauthorized
            } catch SyncSuperseded.serverSwitch {
                throw SyncSuperseded.serverSwitch
            } catch {
                // Nur diesen Eintrag überspringen, die restliche Outbox nicht
                // blockieren. Ein Transport-Fehler ist Alltag (offline), ein
                // Server-Fehler (5xx, 413 …) dagegen ein Problem, das sich nicht
                // von selbst löst — der zählt für die Status-Anzeige und wird
                // mit wachsendem Abstand wiederholt.
                if case AuthError.server = error {
                    noteRejection(entry)
                }
                log.error("Push fehlgeschlagen \(entry.pageId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                if isServerGone { return }
            }
        }
    }

    /// Sendet einen Outbox-Eintrag als `PUT` gegen `base` — mit Save-Kennung:
    /// `save_id` wird VOR dem Request als gesendet vermerkt (ersetzt ein Save den
    /// Eintrag während des PUT, erbt der Nachfolger sie), `own_save_ids` trägt
    /// die früheren unbestätigten Pushs dieses Eintrags. Ein 4xx heisst „nicht
    /// geschrieben" → die Kennung ist erledigt; Netzfehler/5xx behalten sie (der
    /// Server hat vielleicht geschrieben). `nil` = Eintrag seit dem Lesen
    /// ersetzt, nichts gesendet.
    func sendOutboxEntry(_ entry: OutboxEntry, base: String) async throws
        -> (entry: OutboxEntry, resp: PushResponse)? {
        guard let sent = try await store.markSaveIdSent(pageId: entry.pageId, queuedAt: entry.queuedAt) else {
            return nil
        }
        let req = PushRequest(html: sent.html, expected_updated_at: base,
                              save_id: sent.saveId, own_save_ids: sent.ownSaveIdsForPush)
        do {
            let resp = try await reachableSend { try await pages.update(sent.pageId, req) }
            return (sent, resp)
        } catch {
            if case let AuthError.server(status, _, _) = error, (400..<500).contains(status) {
                try? await store.forgetSaveIds([sent.saveId], pageId: sent.pageId)
            }
            throw error
        }
    }

    /// 2xx eines Outbox-Pushs übernehmen — auch `save_match` `own`/`replay`: der
    /// Server hält `entry.html` unter `resp.updated_at`, dieser und alle früheren
    /// Pushs des Eintrags sind erledigt.
    func confirmPush(_ entry: OutboxEntry, resp: PushResponse) async throws {
        if let match = resp.save_match {
            log.info("Push per Save-Kennung erkannt (\(match, privacy: .public)): \(entry.pageId, privacy: .public)")
        }
        let acknowledged = try await store.markPushed(
            entry, stamp: ISOTime.stamp(resp.updated_at, fallback: entry.queuedAt))
        lockedUntil[entry.pageId] = nil
        rejectedPushes[entry.pageId] = nil
        if !acknowledged {
            log.info("Push nicht quittiert (Save während PUT), Basis vorgerückt: \(entry.pageId, privacy: .public)")
        }
    }

    /// 409-Auflösung per 3-Wege-Block-Merge in der WebView. Kollisionsfrei →
    /// gemergtes HTML mit der neuen Server-Basis erneut pushen; echte Block-
    /// Kollision → Konflikt erfassen (Editor-UI/Block-Merge). Läuft der Merge in
    /// der WebView nicht (kein Editor/Bundle, Zeitlimit), mergt der Server
    /// (`serverMergeFallback`). Verwirft NIE lokale Inhalte.
    func resolveConflict(entry: OutboxEntry, conflict c: ConflictBody?) async {
        let pid = entry.pageId
        // Ohne Ancestor kann der Merge nur 2-Wege und landet in der Konflikt-UI.
        let known = (try? await store.syncBase(id: pid)) ?? SyncBase()
        let base = known.ancestor

        // Weder WebView-Merge (kein Editor) noch Server-Merge (kein Ancestor bzw.
        // keine Basis) möglich → echter Konflikt für die UI, ohne Roundtrip.
        // Ausser es gibt eigene unbestätigte Pushs: dann erst nachsehen, ob der
        // Server-Stand einer davon ist (Sicherheitsnetz unten, braucht keinen Editor).
        if editor == nil && entry.sentUnconfirmedIds.isEmpty
            && (base == nil || known.iso == nil) {
            await recordConflict(pageId: pid,
                                 serverUpdatedAt: c?.server_updated_at,
                                 serverEditorName: c?.server_editor_name)
            log.notice("Konflikt \(pid, privacy: .public): kein Editor und kein Ancestor zum Mergen")
            return
        }

        // Aktuelles Server-HTML + neue Basis holen. Ein transienter Netzfehler hier
        // darf KEINEN klebrigen Konflikt setzen (würde die Seite bis Neustart vom
        // Sync ausschließen). Stattdessen still verschieben: Eintrag bleibt in der
        // Outbox ohne Konflikt-Flag, der nächste Push-Tick versucht es erneut.
        let serverPage: PushResponse
        do {
            serverPage = try await reachableSend { try await pages.fetch(pid) }
        } catch {
            log.notice("Konflikt-Merge für \(pid, privacy: .public) verschoben: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard !isSuperseded else { return }

        // Sicherheitsnetz: stammt der Server-Stand von einem eigenen Push, dessen
        // Antwort verloren ging (und der Server hat das beim PUT nicht selbst
        // erkannt, etwa weil der Push ohne Kennungen rausging), ist es kein
        // Konflikt — der Eintrag schreibt genau diesen Stand fort. Ohne Merge mit
        // dem Server-Stempel neu pushen. Nur EIGENE Kennungen zählen: ein Write
        // eines anderen Geräts setzt `last_save_id` auf null oder eine fremde.
        // Ohne Rücksicht auf die Schreibweise: der Server liefert `last_save_id`
        // immer kleingeschrieben, eine alte gespeicherte Kennung könnte gross sein.
        if let sid = serverPage.last_save_id?.lowercased(),
           entry.sentUnconfirmedIds.contains(where: { $0.lowercased() == sid }) {
            await pushOwnContinuation(entry, serverPage: serverPage)
            return
        }

        let serverHtml = serverPage.html ?? ""
        guard let editor else {
            await serverMergeFallback(entry: entry, base: known, conflict: c,
                                      serverPage: serverPage, reason: "kein Editor")
            return
        }
        let outcome: MergeOutcome
        do {
            outcome = try await editor.merge3(base: base, local: entry.html, server: serverHtml)
        } catch {
            guard !isSuperseded else { return }
            // Ursache mitloggen: ein JS-Fehler im Merge (WebKit legt die Exception-
            // Meldung in den userInfo) sieht sonst genauso aus wie „kein Editor".
            let detail = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                ?? error.localizedDescription
            await serverMergeFallback(entry: entry, base: known, conflict: c,
                                      serverPage: serverPage, reason: "Block-Merge nicht verfügbar: \(detail)")
            return
        }

        // Serverwechsel während des Merges → nichts dem neuen Server zuordnen.
        guard !isSuperseded else { return }

        guard outcome.conflictCount == 0 else {
            // Echte Block-Kollision → Konflikt-Modal des Editors.
            await recordConflict(pageId: pid,
                                 serverUpdatedAt: serverPage.updated_at,
                                 serverEditorName: c?.server_editor_name)
            log.notice("Block-Kollision bei \(pid, privacy: .public): \(outcome.conflictCount) Block/Blöcke — UI nötig")
            return
        }

        // Kollisionsfrei: gemergtes HTML mit der neuen Server-Basis erneut pushen.
        let req = PushRequest(html: outcome.merged, expected_updated_at: serverPage.updated_at)
        do {
            let resp = try await reachableSend { try await pages.update(pid, req) }
            guard !isSuperseded else { return }
            await adoptMergedPush(entry: entry, mergedHtml: outcome.merged, resp: resp)
            log.info("Auto-Merge gepusht: \(pid, privacy: .public)")
        } catch let AuthError.server(status, _, _) where status == 409 {
            await noteAutoMergeRace(pageId: pid, serverPage: serverPage, conflict: c)
        } catch {
            if case AuthError.server = error { noteRejection(entry) }
            log.error("Auto-Merge-Push fehlgeschlagen \(pid, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Rückfall, wenn der Block-Merge in der WebView nicht läuft (kein Editor, kein
    /// Bundle, Zeitlimit): der Server mergt selbst — `PUT` mit `base_html`
    /// (Ancestor) gegen die ALTE Basis. Nur ein veralteter Stempel löst den
    /// Server-Merge aus; mit dem aktuellen schriebe der PUT den lokalen Stand
    /// blind über die fremden Änderungen. Kollisionsfrei → 200 mit `merged` und
    /// dem gemergten `html`; echte Block-Kollision → 409, Konflikt-UI wie bisher.
    /// Ohne Ancestor bleibt nur die Konflikt-UI. Ein transienter Fehler setzt
    /// keinen klebrigen Konflikt — der nächste Tick läuft erneut hierher.
    private func serverMergeFallback(entry: OutboxEntry, base: SyncBase, conflict c: ConflictBody?,
                                     serverPage: PushResponse, reason: String) async {
        let pid = entry.pageId
        guard let ancestor = base.ancestor, let oldISO = base.iso else {
            await recordConflict(pageId: pid,
                                 serverUpdatedAt: serverPage.updated_at,
                                 serverEditorName: c?.server_editor_name)
            log.notice("Konflikt \(pid, privacy: .public): \(reason, privacy: .public), kein Ancestor für den Server-Merge")
            return
        }
        // Doppelte Block-IDs (WebKit klont sie beim Enter) hält der Merge für EINEN
        // Block und verlöre die übrigen Absätze still. In der WebView räumt
        // `_alignBlockIds` das vorher auf, der Server erst ab api 19 → sonst Konflikt-UI.
        if BlockIDs.hasDuplicates(entry.html) || BlockIDs.hasDuplicates(ancestor),
           await !serverAlignsBlockIds() {
            guard !isSuperseded else { return }
            await recordConflict(pageId: pid,
                                 serverUpdatedAt: serverPage.updated_at,
                                 serverEditorName: c?.server_editor_name)
            log.notice("Konflikt \(pid, privacy: .public): \(reason, privacy: .public), doppelte Block-IDs")
            return
        }
        guard !isSuperseded else { return }
        let req = PushRequest(html: entry.html, expected_updated_at: oldISO, base_html: ancestor)
        do {
            let resp = try await reachableSend { try await pages.update(pid, req) }
            guard !isSuperseded else { return }
            await adoptMergedPush(entry: entry, mergedHtml: resp.html ?? entry.html, resp: resp)
            log.info("Server-Merge übernommen (\(reason, privacy: .public)): \(pid, privacy: .public)")
        } catch let AuthError.server(status, _, body) where status == 409 {
            // Nur `merge_conflicts` ist eine echte Block-Kollision. Ein 409 ohne
            // ist ein verlorenes Rennen (ein anderes Gerät schrieb dazwischen) —
            // wie im WebView-Pfad still neu versuchen statt sofort das Sheet.
            let body409 = body.flatMap { try? APIClient.makeDecoder().decode(ConflictBody.self, from: $0) }
            if body409?.merge_conflicts?.isEmpty == false {
                autoMergeRe409[pid] = nil
                await recordConflict(pageId: pid,
                                     serverUpdatedAt: body409?.server_updated_at ?? serverPage.updated_at,
                                     serverEditorName: body409?.server_editor_name ?? c?.server_editor_name)
                log.notice("Server-Merge \(pid, privacy: .public): Block-Kollision — Konflikt offen")
            } else {
                await noteAutoMergeRace(pageId: pid, serverPage: serverPage, conflict: c)
            }
        } catch {
            if case AuthError.server = error { noteRejection(entry) }
            log.error("Server-Merge-Push fehlgeschlagen \(pid, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Macht der Server-Merge doppelte Block-IDs selbst eindeutig? Ohne Antwort: nein.
    private func serverAlignsBlockIds() async -> Bool {
        let config = try? await api.send("/config", decode: ConfigDTO.self)
        return (config?.clientContract?.api ?? 0) >= 19
    }

    /// Merge-Push verlor das Rennen (erneut 409 ohne Block-Kollision). Begrenzt
    /// oft still neu versuchen; danach als SICHTBAREN Konflikt erfassen, statt
    /// jeden Tick einen vollen Merge-Roundtrip zu fahren, der nie konvergiert
    /// (Live-Lock-Schutz). Geteilt von WebView-Merge und Server-Merge-Rückfall.
    private func noteAutoMergeRace(pageId pid: String, serverPage: PushResponse,
                                   conflict c: ConflictBody?) async {
        let n = (autoMergeRe409[pid] ?? 0) + 1
        autoMergeRe409[pid] = n
        if n >= maxAutoMergeRetries {
            autoMergeRe409[pid] = nil
            await recordConflict(pageId: pid,
                                 serverUpdatedAt: serverPage.updated_at,
                                 serverEditorName: c?.server_editor_name)
            log.notice("Auto-Merge \(pid, privacy: .public): \(n, privacy: .public)× erneut 409 — als sichtbaren Konflikt erfasst")
        } else {
            log.notice("Auto-Merge verlor das Rennen (erneut 409, \(n, privacy: .public)/\(self.maxAutoMergeRetries, privacy: .public)): \(pid, privacy: .public)")
        }
    }

    /// Gemergten Stand eines erfolgreichen Merge-Pushs übernehmen (Merge in der
    /// WebView oder auf dem Server): Seitenzeile + Outbox, Basis, offene Seite.
    private func adoptMergedPush(entry: OutboxEntry, mergedHtml: String, resp: PushResponse) async {
        let pid = entry.pageId
        // Lehnt der Editor den Reload unten ab (inzwischen getippt), schreibt sein
        // DOM `entry.html` fort — das wird dann der Ancestor, die ISO-Basis bleibt
        // alt. Mit dem ÄLTEREN Ancestor sähe der nächste Merge den eigenen, schon
        // gepushten Text als fremde Änderung: Konflikt gegen sich selbst.
        let previous = SyncBase(iso: try? await store.serverBaseISO(id: pid), ancestor: entry.html)
        let stamp = ISOTime.stamp(resp.updated_at, fallback: entry.queuedAt)
        do {
            // Schlägt der Write fehl, bleibt auch die Basis alt: der nächste Tick
            // merged idempotent erneut.
            guard try await store.applyMergedPush(entry, html: mergedHtml, stamp: stamp) else {
                log.notice("Auto-Merge: Save während PUT — Ancestor fortgeschrieben, Retry: \(pid, privacy: .public)")
                return
            }
        } catch {
            log.error("Auto-Merge lokal persistieren fehlgeschlagen \(pid, privacy: .public): \(error.localizedDescription, privacy: .public) — Retry beim nächsten Tick")
            return
        }
        autoMergeRe409[pid] = nil   // erfolgreich konvergiert → Re-Zähler zurücksetzen
        rejectedPushes[pid] = nil
        clearConflict(pageId: pid)
        // Offene, saubere Seite still mit dem Merge-Ergebnis aktualisieren
        // (lehnt der Editor ab, wird die Basis zurückgedreht).
        await reloadOpenPageOrRevertBase(pid, html: mergedHtml, ms: stamp.millis, previous: previous)
    }

    /// Sicherheitsnetz-Push aus `resolveConflict`: der Server hält einen eigenen
    /// früheren Stand dieses Eintrags → den Eintrag unverändert gegen den
    /// aktuellen Server-Stempel pushen. Scheitert das (erneutes Rennen, offline),
    /// bleibt der Eintrag liegen; der nächste Tick entscheidet neu.
    private func pushOwnContinuation(_ entry: OutboxEntry, serverPage: PushResponse) async {
        let pid = entry.pageId
        log.notice("409 gegen eigenen Push (Antwort verloren) — ohne Merge neu gepusht: \(pid, privacy: .public)")
        do {
            guard let pushed = try await sendOutboxEntry(entry, base: serverPage.updated_at) else { return }
            guard !isSuperseded else { return }
            try await confirmPush(pushed.entry, resp: pushed.resp)
            clearConflict(pageId: pid)
        } catch {
            log.notice("Push nach eigenem 409 fehlgeschlagen \(pid, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
