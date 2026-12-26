//
//  SyncEngine.swift
//  schreibwerkstatt-focuseditor
//
//  Sync-Engine auf dem Auth-`APIClient`: Push der Outbox, Pull der Deltas,
//  Abgleich der Löschungen. Getrieben vom Poll-Takt (`SyncCadence`: ~5 s aktiv,
//  60 s im Hintergrund), von lokalen Saves, vom Netz (Reachability) und von ⌘S.
//
//  Datenverlust-Schutz (CLAUDE.md): Es wird nie automatisch verworfen oder
//  ohne Merge überschrieben. Bei Auth-Fehlern (401) beendet der APIClient die
//  Session; lokale Inhalte bleiben.
//
//  Durchläufe und manuelle Konflikt-Aktionen laufen nacheinander durch EIN Tor
//  (`exclusively`). Aufteilung: diese Datei hält State, Lifecycle/Polling und den
//  Durchlauf (`syncNow`); Push in +Push, Pull/Löschungen in +Pull, Konflikte in
//  +Conflicts, Verhalten bei Netz- und Server-Fehlern in +Failures.
//

import Foundation
import Observation
import OSLog

@Observable
@MainActor
final class SyncEngine {

    enum Status: Equatable {
        case idle               // bereit, nichts zu tun
        case syncing            // Push/Pull läuft
        case offline            // kein Netz (Reachability-Pfad nicht erreichbar)
        case serverUnreachable  // Netz da, aber der Server antwortet nicht
                                // (Verbindung abgelehnt/Timeout) — Server gekappt o. Ä.
    }

    /// Seiten-ID der UI-Platzhalter-Seite („Neue Seite", Boot-Fallback bei
    /// leerem/ungesynctem Buch). Kein echter Datensatz — wird nie gepusht und
    /// beim Push-Tick getilgt, falls sie aus einem früheren Build zurückblieb.
    /// Muss mit dem Boot-Fallback in WebAssets.indexHTML übereinstimmen.
    static let placeholderPageId = "default"

    private(set) var status: Status = .idle
    // Ohne `private(set)`: die Konflikt-Auflösung liegt in
    // SyncEngine+Conflicts.swift und muss sie setzen (s. Hinweis unten).
    var lastSyncedAt: Date?
    var lastError: String?
    /// Jede Änderung geht in den persistierten Zustand — ein Neustart darf eine
    /// Konflikt-Markierung nicht verlieren, sonst liefe die Seite wieder ins 409.
    var conflicts: [SyncConflict] = [] {
        didSet {
            guard conflicts != stateStore.state.conflicts else { return }
            stateStore.mutate { $0.conflicts = conflicts }
        }
    }
    /// Anzahl lokal noch nicht gepushter Seiten (Outbox) — für die Status-UI.
    var pendingCount: Int = 0
    /// Netzlage, gespiegelt aus dem `Reachability`-Monitor. Die UI hängt an der
    /// SyncEngine (nicht am Monitor selbst) — sonst bräuchte jede Ansicht, die
    /// nur „ist Netz da" wissen will, ein zweites Objekt. Bekannt
    /// flaky bei VPN/Captive-Portal, darum nur für HINWEISE benutzen, nie um
    /// eine Aktion zu sperren (der echte Request klärt es ohnehin).
    private(set) var isOnline: Bool = false

    /// Poll-Kadenz (persistiert). Änderung startet den Loop passend neu.
    var pollMode: SyncPollMode {
        didSet {
            guard pollMode != oldValue else { return }
            UserDefaults.standard.set(pollMode.rawValue, forKey: SyncPollMode.storageKey)
            restartPolling()
        }
    }

    /// Transientes Pausieren des Auto-Polls (nur diese Sitzung). Manueller Sync
    /// bleibt möglich; Pushes gehen so beim nächsten manuellen Tick raus.
    var isPaused: Bool = false {
        didSet {
            guard isPaused != oldValue else { return }
            restartPolling()
        }
    }

    // Hinweis: Mehrere Member sind `internal` (kein `private`), weil der Push- und
    // der Pull-Pfad in eigene Dateien ausgelagert sind (SyncEngine+Push.swift,
    // SyncEngine+Pull.swift). `private` ist in Swift dateiweit — diese Extensions
    // brauchen Zugriff auf den geteilten Engine-State. Single-Module: nichts
    // außerhalb referenziert SyncEngine, die Kapselung bleibt praktisch erhalten.
    let api: APIClient
    let content: ContentAPI
    let store: any LocalStore
    var pages: PagesAPI { PagesAPI(api: api) }
    private let reachability: Reachability
    let stateStore: SyncStateStore
    /// Editor-Kopplung (Open-Page-Reload, Block-Merge). Schwach: AppCore besitzt
    /// die Bridge. `nil` solange keine WebView läuft → Merge fällt auf Konflikt zurück.
    @ObservationIgnored weak var editor: EditorCoordinating?
    /// Liefert, ob synchronisiert werden darf (z. B. nur bei `signedIn`).
    private let shouldSync: () -> Bool
    let log = AppLog.sync

    /// Signal „Server in dieser Sitzung erreicht" — feuert am Ende JEDES
    /// erfolgreichen `syncNow`-Durchlaufs (jede HTTP-Antwort, egal welcher
    /// Status, beweist schon Erreichbarkeit). Treibt das verzögerte Nachziehen
    /// der LanguageTool-Initialisierung (Boot war offline → Spellcheck nie
    /// mounted; nachfolgende Konnektivität holt das nach). Bewusst einschüssig
    /// pro Tick ohne eigenes Flag: die Empfänger (`AppCore` →
    /// `bridge.pushDeferredSpellcheckInit`) sind idempotent (JS-Guard
    /// `if (window.__spellcheck) return`; Swift-Flag `spellcheckDeferredDone`
    /// verhindert Retry-Spam).
    @ObservationIgnored var onServerReached: (@MainActor () -> Void)?

    /// Aktive Poll-Periode (`nil` = manuell/pausiert, kein Loop); im Hintergrund
    /// gedrosselt (`SyncCadence`).
    private var pollInterval: Duration? {
        SyncCadence.interval(mode: pollMode, isPaused: isPaused, isActive: isActive)
    }
    /// Läuft der automatische Sync? (Modus ≠ manuell + nicht pausiert — im
    /// aktiven Fenster wie im Hintergrund.)
    private var autoPollEnabled: Bool { SyncCadence.autoEnabled(mode: pollMode, isPaused: isPaused) }
    /// Delete-Reconcile ist teurer (ein Tree-Fetch je Buch) → seltener als der
    /// Poll. Mindestabstand zwischen zwei Reconcile-Durchläufen.
    let reconcileInterval: TimeInterval = 60
    @ObservationIgnored var lastReconcileAt: Date?
    /// Die Bücherliste wird (anders als früher) nicht nur einmal gebootstrappt,
    /// sondern gedrosselt aufgefrischt — sonst würden in der Web-App neu
    /// angelegte Bücher nie gepullt. Gleiche Kadenz wie der Reconcile.
    let booksRefreshInterval: TimeInterval = 60
    @ObservationIgnored var lastBooksRefreshAt: Date?
    /// Serverseitig gesperrte Seiten (423 PAGE_LOCKED): nicht bei jedem Tick
    /// erneut pushen, sondern bis zum Ablauf der Sperrfrist überspringen
    /// (vermeidet Dauer-PUTs + Log-Spam bei langem Lektorats-Lock).
    let lockBackoff: TimeInterval = 60
    /// Längste Wartezeit bis zum nächsten Versuch, auch wenn die Sperre laut
    /// Server länger läuft (sie wird oft vorzeitig freigegeben).
    let lockRecheck: TimeInterval = 120
    @ObservationIgnored var lockedUntil: [String: Date] = [:]
    /// Wie oft ein Auto-Merge in Folge erneut am 409-Rennen scheitern darf, bevor
    /// die Seite als SICHTBARER Konflikt erfasst wird (statt jeden Tick einen
    /// vollen Merge-Roundtrip zu fahren, der nie konvergiert → Live-Lock-Schutz).
    let maxAutoMergeRetries = 3
    @ObservationIgnored var autoMergeRe409: [String: Int] = [:]

    /// Lässt Durchläufe und manuelle Konflikt-Aktionen nacheinander ein.
    private let gate = SerialGate()
    /// Sitzungs-Generation des Spiegels. Zählt bei jedem Server-Wechsel/Spiegel-
    /// Reset hoch; was noch unter der alten Generation läuft oder wartet, darf
    /// danach NICHTS mehr schreiben (s. `ensureNotSuperseded`).
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var runGeneration = 0
    /// Ist die laufende Arbeit von einem Server-Wechsel überholt?
    var isSuperseded: Bool { runGeneration != generation }
    /// Server-Fehler (kein Transport-Fehler) im laufenden Durchlauf, die nur
    /// geloggt und übersprungen wurden — damit die Status-Anzeige nicht
    /// „synchronisiert" behauptet, während eine Seite dauerhaft scheitert.
    @ObservationIgnored var runIssues = 0
    /// Netzfehler im laufenden Durchlauf bzw. seit der letzten Server-Antwort
    /// (s. SyncEngine+Failures.swift).
    @ObservationIgnored var sawTransportError = false
    @ObservationIgnored var transportStrikes = 0
    @ObservationIgnored var lastTransportError: Error?
    /// Vom Server abgelehnte Pushs mit Wartezeit bis zum nächsten Versuch.
    @ObservationIgnored var rejectedPushes: [String: RejectedPush] = [:]
    /// Vom Pull übersprungene Seiten (lokale Änderung offen). Der Cursor ist über
    /// sie hinweg — ohne diese Liste kämen sie erst mit ihrer nächsten
    /// Server-Änderung wieder (s. `catchUpMissedPages`).
    @ObservationIgnored var missedPages: Set<String> = []
    /// Während eines Server-Wechsels — und danach, falls sich der Store nicht
    /// umhängen liess — wird nicht synchronisiert.
    @ObservationIgnored private var halted = false
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// Entprellter Push-Tick nach einem lokalen Save (`noteLocalSave`).
    @ObservationIgnored private var saveSyncTask: Task<Void, Never>?
    /// Ein Auto-Tick kam, während ein Durchlauf lief → danach noch einmal laufen,
    /// sonst wartete ein frischer Save bis zum nächsten Poll-Tick.
    @ObservationIgnored private var syncAgainAfterRun = false
    /// Wurde der Server im laufenden Sync-Durchlauf (transport-seitig) erreicht?
    /// Jede HTTP-Antwort (auch 4xx/5xx/401) zählt als erreichbar, nur ein echter
    /// Transport-Fehler (`AuthError.network`: Verbindung abgelehnt/Timeout/TLS)
    /// lässt das Flag false — daraus leitet `syncNow()` `.serverUnreachable` ab,
    /// unterscheidet also „Server weg" von „kein Netz" (`.offline`).
    @ObservationIgnored var serverReachedThisRun = false

    init(api: APIClient,
         content: ContentAPI,
         store: any LocalStore,
         reachability: Reachability? = nil,
         stateFilename: String = SyncStateStore.defaultFilename,
         shouldSync: @escaping () -> Bool) {
        self.api = api
        self.content = content
        self.store = store
        self.reachability = reachability ?? Reachability()
        self.shouldSync = shouldSync
        self.stateStore = SyncStateStore(filename: stateFilename)
        self.pollMode = SyncPollMode.current
        self.conflicts = stateStore.state.conflicts
    }

    // MARK: - Lifecycle

    /// Startet die Reachability-Beobachtung. Den Poll-Takt (aktiv vs. Hintergrund)
    /// setzt die Scene-Phase über `setActive(_:)`.
    func start() {
        reachability.onChange = { [weak self] online in
            guard let self else { return }
            self.isOnline = online
            if online {
                // Netz wieder da: noch NICHT blind auf `.idle` — ob der Server
                // antwortet, klärt erst der folgende Tick (sonst „grün", obwohl
                // der Server weg ist). Mit Auto-Poll sofort ein Tick; sonst den
                // bisherigen Stand halten (der nächste manuelle Sync prüft).
                if self.autoPollEnabled { self.requestSync() }
            } else {
                self.status = .offline
            }
        }
        reachability.start()
        isOnline = reachability.isOnline
        // Loop gleich hier starten, nicht erst beim ersten `setActive(true)`:
        // startet die App im Hintergrund (Anmeldeobjekt, `open -g`), meldet die
        // Scene-Phase zuerst „nicht aktiv" — das ist kein Wechsel, und ohne
        // diesen Aufruf liefe bis zum ersten Aktivieren gar kein Poll.
        startPolling()
    }

    /// Einmal-Umzug der Push-Basen aus dem alten Sync-Zustand in den Spiegel. Läuft
    /// vor jeder Arbeit im Tor und wirft bei einem Fehler: ohne die Basen hielte
    /// der Push jede offene Seite für nie synchronisiert.
    func migrateLegacyBases() async throws {
        let isos = stateStore.state.legacyBaseISO
        let ancestors = stateStore.state.legacyServerBaseHtml
        guard !isos.isEmpty || !ancestors.isEmpty else { return }
        try await store.importLegacyBases(isos: isos, ancestors: ancestors)
        try ensureNotSuperseded()
        stateStore.mutate {
            $0.legacyBaseISO = [:]
            $0.legacyServerBaseHtml = [:]
        }
        log.notice("Push-Basen umgezogen: \(isos.count, privacy: .public) ISO, \(ancestors.count, privacy: .public) Ancestor")
    }

    func stop() {
        stopPolling()
        reachability.stop()
    }

    /// Hält den Sync VOR einem Server-Wechsel an: stoppt den Poll-Loop und wartet
    /// (gedeckelt) auf das Ende eines laufenden Durchlaufs. Ohne das könnte ein
    /// in-flight DB-Write (`await store.…` ist suspendiert) noch in die ALTE
    /// Namespace-DB committen, während `GRDBLocalStore` bereits auf die neue
    /// getauscht hat → der Write fiele für den neuen Server lautlos weg.
    /// Der Aufrufer (AppCore.switchServer) ruft danach `reloadForCurrentServer()`.
    ///
    /// Die Wartezeit ist gedeckelt (Serverwechsel darf nicht an einem hängenden
    /// Request kleben). Damit ein Durchlauf, der danach noch zurückkommt, nichts
    /// mehr in den Spiegel bzw. Sync-Zustand des NEUEN Servers schreibt (Cursor,
    /// Seiten), zählt die Generation hoch — der alte Lauf bricht an seinem
    /// nächsten Prüfpunkt ab (`ensureNotSuperseded`).
    func suspendForServerSwitch() async {
        stopPolling()
        halted = true
        generation += 1
        var waited = 0
        while gate.isBusy && waited < 100 {        // max. ~2 s
            try? await Task.sleep(for: .milliseconds(20))
            waited += 1
        }
    }

    /// Der Spiegel liess sich nicht auf den neuen Server umhängen (der Store hält
    /// weiter die DB des alten). Dann NICHT mit dem Sync-Zustand des neuen
    /// Servers gegen die Outbox des alten pushen/pullen — Sync anhalten und den
    /// Fehler sichtbar machen. Lokale Inhalte bleiben unangetastet.
    func haltAfterFailedStoreSwitch() {
        halted = true
        stopPolling()
        status = .idle
        lastError = t("sync.error.storeUnavailable")
    }

    var canStartSinglePull: Bool { shouldSync() && !halted && reachability.isOnline && !gate.isBusy }

    /// Führt `work` allein aus: wartet auf Laufendes und wirft, wenn inzwischen der
    /// Server gewechselt hat — ein wartendes ⌘S oder „Server übernehmen" träfe
    /// sonst den Spiegel des neuen Servers. NICHT verschachteln: `work` darf selbst
    /// weder `exclusively` noch `syncNow` aufrufen.
    func exclusively<T>(_ work: () async throws -> T) async throws -> T {
        let requested = generation
        await gate.acquire()
        defer { leaveGate() }
        guard requested == generation, !halted, shouldSync() else { throw SyncSuperseded.serverSwitch }
        runGeneration = generation
        transportStrikes = 0
        try await migrateLegacyBases()
        return try await work()
    }

    /// Wird das Tor frei, holt sich ein abgewiesener Auto-Tick nach.
    private func leaveGate() {
        gate.release()
        guard !gate.isBusy, syncAgainAfterRun else { return }
        syncAgainAfterRun = false
        requestSync()
    }

    /// Server-Wechsel: den persistenten Sync-Zustand (Buch-IDs/Cursor/Basen) auf
    /// den Namespace des aktuellen Servers umladen und alle transienten Spuren des
    /// alten Servers verwerfen. Ohne das würde der Loop weiter die Buch-IDs des
    /// alten Servers pollen (→ `NO_BOOK_ACCESS` am neuen Server). Den Poll-Loop
    /// danach passend neu aufsetzen.
    func reloadForCurrentServer() {
        stopPolling()
        halted = false
        stateStore.reloadForCurrentServer()
        // Konflikte des NEUEN Servers aus dessen persistiertem Zustand laden
        // (nicht blind leeren — ein offener Konflikt am Zielserver bleibt sichtbar).
        conflicts = stateStore.state.conflicts
        pendingCount = 0
        lastReconcileAt = nil
        // Bücherliste beim nächsten Tick zwingend neu (autoritativ) ziehen, damit
        // evtl. aus dem alten Server migrierte/fremde Buch-IDs sofort gekürzt
        // werden — nicht erst nach Ablauf des Refresh-Intervalls.
        lastBooksRefreshAt = nil
        // Seitenbezogene Merker des alten Servers verwerfen.
        lockedUntil = [:]
        autoMergeRe409 = [:]
        rejectedPushes = [:]
        missedPages = []
        lastError = nil
        status = .idle
        if autoPollEnabled { requestSync() }
        startPolling()
    }

    /// Vom Scene-Phasen-Wechsel getrieben: aktiv → sofortiger Tick + Poll im
    /// gewählten Takt; inaktiv/Hintergrund → Draft sichern, sofort pushen und
    /// gedrosselt weiterpollen (`SyncCadence.backgroundInterval`). Wer gerade ins
    /// Browserfenster wechselt oder den Deckel zuklappt, soll den eben
    /// geschriebenen Stand auf dem Server haben, nicht in der Outbox.
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            if autoPollEnabled { requestSync() }   // sofortiger Tick beim Reaktivieren
        } else if autoPollEnabled {
            Task {
                await editor?.flushDraftSave()
                await syncNow()
            }
        }
        startPolling()
    }

    /// Ein lokaler Save ist im Store (Bridge → `opSave`). Entprellt einen Tick,
    /// damit der Edit nicht bis zum nächsten Poll in der Outbox liegt. Still bei
    /// „manuell“/„pausiert“ — dort entscheidet der Nutzer, wann gepusht wird.
    func noteLocalSave() {
        guard autoPollEnabled else { return }
        saveSyncTask?.cancel()
        saveSyncTask = Task { [weak self] in
            try? await Task.sleep(for: SyncCadence.saveSyncDelay)
            guard !Task.isCancelled, let self else { return }
            await self.runDetached()
        }
    }

    /// Einen Auto-Tick in einem EIGENEN Task fahren und abwarten. Der Loop- bzw.
    /// Entprell-Task wird bei jedem App-Wechsel neu aufgesetzt (`cancel()`); lief
    /// der Durchlauf in ihm, erbte er die Abbruch-Markierung und brach mitten in
    /// GRDB-/Netz-Aufrufen mit `CancellationError` ab (gemessen: „Sync-Fehler"
    /// beim Wegwechseln). Ein unstrukturierter Task erbt sie nicht.
    private func runDetached() async {
        await Task { [weak self] in await self?.syncNow() }.value
    }

    /// Letzter Push vor dem Beenden (⌘Q), nach dem Draft-Flush. Befristet:
    /// antwortet der Server nicht rechtzeitig, beendet die App trotzdem — die
    /// Outbox bleibt und geht beim nächsten Start raus; eine verlorene Antwort
    /// erkennt der Server an der Save-Kennung. Still bei „manuell“/„pausiert“.
    func pushBeforeQuit() async {
        guard autoPollEnabled, shouldSync(), !halted, reachability.isOnline else { return }
        guard let pending = try? await store.pendingCount(), pending > 0 else { return }
        // Wettlauf Push ↔ Frist; wer zuerst fertig ist, gibt das Beenden frei.
        // Keine TaskGroup: die wartete am Ende auf den Push, die Frist wäre wirkungslos.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = ResumeOnce(continuation)
            let timer = Task {
                try? await Task.sleep(for: SyncCadence.quitPushTimeout)
                gate.resume()
            }
            Task {
                await self.syncNow(manual: true)
                gate.resume()
                timer.cancel()
            }
        }
    }

    /// Stößt einen Sync-Durchlauf an (Scene-aktiv, Online-Wechsel, lokaler Save).
    func requestSync() {
        Task { await syncNow() }
    }

    /// Manueller Sync-Auslöser (Menü/Toolbar/Settings) — wirkt auch bei
    /// pausiertem oder manuellem Modus UND wenn der Reachability-Monitor
    /// (`NWPathMonitor`) fälschlich „offline" meldet (bekannt flaky bei VPN/
    /// Captive-Portal): der echte Request klärt die Erreichbarkeit ohnehin, der
    /// Nutzer darf den einzigen Ausweg bei hängendem Sync nicht verlieren.
    func syncManually() {
        // Erst den offenen Draft sofort sichern (der Editor-Autosave läuft
        // entprellt → ein frischer Tastenanschlag liegt evtl. noch nicht im
        // LocalStore), DANN pushen/pullen. So speichert ⌘S (und der Toolbar-/
        // Settings-Knopf) wirklich UND synchronisiert — kein Verlust des
        // jüngsten Tippstands. Nur der manuelle Pfad flusht; der Auto-Poll
        // überlässt das Persistieren bewusst dem Editor-Autosave.
        Task {
            await editor?.flushDraftSave()
            await syncNow(manual: true)
        }
    }

    /// Startet den Poll-Loop im Takt des aktuellen Zustands (aktiv/Hintergrund);
    /// No-op bei manuellem Modus/pausiert.
    private func startPolling() {
        pollTask?.cancel()
        pollTask = nil
        guard !halted, autoPollEnabled, let interval = pollInterval else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            // Erster Tick kommt über requestSync(); der Loop ergänzt Folge-Ticks.
            while !Task.isCancelled {
                // Abgebrochener Schlaf (Loop neu aufgesetzt, z. B. beim App-
                // Wechsel) wirft — dann NICHT noch einen Tick hinterherschieben.
                guard (try? await Task.sleep(for: interval)) != nil else { return }
                await self.runDetached()
            }
        }
    }

    /// Loop nach einer Modus-/Pause-Änderung neu aufsetzen.
    private func restartPolling() {
        stopPolling()
        if autoPollEnabled { requestSync() }
        startPolling()
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        saveSyncTask?.cancel()
        saveSyncTask = nil
        // Ein vorgemerkter Nachlauf darf das Anhalten nicht überleben: beim
        // Serverwechsel endete der alte Durchlauf sonst mit `requestSync()` —
        // ein frischer Lauf mitten im Store-Tausch (`suspendForServerSwitch`).
        syncAgainAfterRun = false
    }

    // MARK: - Durchlauf

    func syncNow(manual: Bool = false) async {
        // Auto-Tick: nur bei automatischem Modus (nicht manuell/pausiert) + gemeldeter
        // Erreichbarkeit — im aktiven Fenster wie im Hintergrund. Manueller
        // Auslöser umgeht beide Gates (Reachability klärt der Request selbst), nur
        // `shouldSync()` (signedIn) und das Tor bleiben verbindlich.
        guard shouldSync(), !halted else { return }
        guard manual || (autoPollEnabled && reachability.isOnline) else { return }
        // Auto-Tick bei laufender Arbeit: danach noch einmal — sie hat einen eben
        // gespeicherten Stand womöglich schon hinter sich. Manuell (⌘S, Lektorats-/
        // Export-Vorlauf) dagegen wartet: der Aufrufer hat eben den Draft gesichert
        // und verlässt sich darauf, dass er danach auf dem Server liegt.
        if gate.isBusy && !manual { syncAgainAfterRun = true; return }
        do {
            try await exclusively {
                syncAgainAfterRun = false   // dieser Durchlauf nimmt ihn mit
                await run(manual: manual)
            }
        } catch SyncSuperseded.serverSwitch {
            log.info("Sync-Durchlauf vom Server-Wechsel überholt — verworfen")
        } catch {
            fail(error)
        }
    }

    private func run(manual: Bool) async {
        runIssues = 0
        sawTransportError = false
        serverReachedThisRun = false
        status = .syncing
        // ⌘S heisst „jetzt": gesperrte und abgelehnte Seiten sofort neu versuchen
        // statt die Wartezeit abzusitzen.
        if manual {
            lockedUntil = [:]
            rejectedPushes = [:]
        }
        do {
            await repairStalledSyncBases()
            try ensureCanContinue()
            try await pushOutbox()
            try ensureCanContinue()
            try await pullDeltas()
            try ensureCanContinue()
            try await catchUpMissedPages()
            await reconcileDeletesIfDue()
            try ensureCanContinue()
            pendingCount = (try? await store.pendingCount()) ?? pendingCount
            // „Zuletzt synchronisiert" nur, wenn wirklich alles durchlief.
            if runIssues == 0 && !sawTransportError { lastSyncedAt = Date() }
            lastError = runIssues > 0 ? tn(runIssues, "sync.error.partial") : nil
        } catch AuthError.unauthorized {
            // Session beendet der APIClient bereits; hier nichts erzwingen.
            log.info("Sync abgebrochen: nicht autorisiert")
        } catch SyncSuperseded.serverSwitch {
            // Anzeige gehört schon dem neuen Server.
            log.info("Sync-Durchlauf vom Server-Wechsel überholt — Rest verworfen")
            return
        } catch {
            fail(error)
        }
        guard !isSuperseded else { return }
        // Status aus dem Lauf ableiten: kein Netz → offline; Netz da, aber kein
        // einziger Request hat den Server erreicht → serverUnreachable; sonst
        // idle. (Konflikte zeigt die UI unabhängig vom Status.)
        if !reachability.isOnline {
            status = .offline
        } else {
            status = serverReachedThisRun ? .idle : .serverUnreachable
        }
        if serverReachedThisRun { onServerReached?() }
    }

    func fail(_ error: Error) {
        lastError = error.userMessage
        log.error("Sync-Fehler: \(error.userMessage, privacy: .public)")
    }
}

/// Laufende oder wartende Arbeit wurde von einem Server-Wechsel bzw. Spiegel-
/// Reset überholt und bricht ab, statt in den Zustand des neuen Servers zu
/// schreiben.
enum SyncSuperseded: Error {
    case serverSwitch
}
