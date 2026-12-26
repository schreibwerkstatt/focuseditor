//
//  AppCore.swift
//  schreibwerkstatt-focuseditor
//
//  App-weiter Wurzel-Container: besitzt genau eine Instanz von AuthStore,
//  LocalStore und SyncEngine. Wichtig — der LocalStore ist app-weit (nicht
//  pro Fenster), damit Editor-Bridge und SyncEngine denselben Spiegel sehen.
//

import Foundation
import Observation
import os

@Observable
@MainActor
final class AppCore {
    let auth: AuthStore
    /// App-weiter Inhalts-Spiegel — GRDB/SQLite, mit In-Memory-Fallback falls
    /// die DB nicht geöffnet werden kann (App startet trotzdem).
    let store: any LocalStore
    /// App-weite WebView-Bridge — geteilt zwischen FocusWebView und SyncEngine
    /// (Open-Page-Reload, Block-Merge laufen über dieselbe Instanz).
    let bridge: EditorBridge
    let sync: SyncEngine
    /// Lese-Zugriff auf Buch-/Seiten-Struktur (Buch- + Seitenauswahl).
    let content: ContentAPI
    /// Buch-/Seitenauswahl-Zustand (aktives Buch persistiert, treibt den Picker).
    let library: LibraryStore
    /// OTA-Bundle des Focus-Editors (lädt/cacht die Editor-Assets vom Server).
    let editorBundle: EditorBundleStore
    /// Misst die im Editor verbrachte Zeit und meldet sie an den Server
    /// (`POST /history/writing-time`) — das native Pendant zum Schreibzeit-
    /// Heartbeat der Web-Plattform. Scene-Phase über `setActive(_:)`.
    let writingTime: WritingTimeTracker
    /// Serverseitiges Seiten-Lektorat (`POST /jobs/check` + Poll) — Start über
    /// den Toolbar-Knopf, Ergebnis als Banner über der Schreibfläche.
    let lektorat: LektoratJobStore
    /// Konto-Löschung aus der App (`DELETE /me/account`, Guideline 5.1.1(v)) —
    /// räumt nach bestätigter Server-Löschung auch lokal auf.
    let accountDeletion: AccountDeletionController
    /// Buch-Export als Markdown (Ablage ▸ „Buch exportieren …"), Server-Export.
    let bookExport: BookExportController
    /// Seiten anlegen/umbenennen/löschen (`POST`/`PUT`/`DELETE /content/pages`).
    /// Online-Pfad: eine Seite entsteht am Server, damit sie eine echte ID hat.
    let pageAdmin: PageAdminController
    /// Frühere Fassungen der offenen Seite (`GET/POST …/revisions`) — der
    /// Notausgang, wenn ⌘⇧Z nicht mehr greift.
    let revisions: PageRevisionStore

    /// Server-Namespace, auf den die Stores aktuell zeigen. Erkennt einen Wechsel
    /// (Settings ODER URL-Edit im Login) gegen `ServerNamespace.currentSlug`.
    /// `internal` statt `private`, weil der Namespace-Wechsel in
    /// AppCore+ServerSwitch.swift liegt (Swift kennt kein `private` über
    /// Dateigrenzen hinweg — auch nicht für Extensions desselben Typs).
    @ObservationIgnored var boundSlug: String
    /// Die Datenbank liess sich nicht öffnen, die App schreibt in den
    /// Ersatzspeicher (`InMemoryLocalStore`) → Warn-Banner bis zum Wegklicken.
    var showsStoreFallbackNotice: Bool
    /// Reentrancy-Schutz: der Sign-in-Status-Publisher kann mehrfach feuern
    /// (Start-mit-Token UND Login) → einen laufenden Wechsel nicht doppelt fahren.
    @ObservationIgnored var switchInFlight = false

    init() {
        self.boundSlug = ServerNamespace.currentSlug
        APIClient.removeLegacyResponseCache()
        let auth = AuthStore()
        let store: any LocalStore
        do {
            store = try GRDBLocalStore()
        } catch {
            // DB-Öffnen fehlgeschlagen → Ersatzspeicher (JSON-Datei) mit eigenem
            // Sync-Zustand. Kein Crash beim Start; der Nutzer wird gewarnt, und
            // ungepushter Text daraus wandert beim nächsten normalen Start in die
            // Datenbank (`importFallbackIfNeeded`).
            AppLog.store
                .error("GRDB-Store nicht öffenbar, In-Memory-Fallback: \(error.localizedDescription, privacy: .public)")
            store = InMemoryLocalStore()
        }
        let isFallback = store is InMemoryLocalStore
        self.showsStoreFallbackNotice = isFallback
        let bridge = EditorBridge(store: store, api: auth.api, rescueDirectory: AppSupport.rescueDir())
        // Abmelden/401 baut die Schreibfläche ab → vorher den Abschnitt sichern
        // und schliessen; scheitert das, bleibt die Schreibfläche stehen.
        auth.closeBeforeSignOut = { [weak bridge] in
            await bridge?.closePage() ?? true
        }
        let content = ContentAPI(api: auth.api)
        self.auth = auth
        self.store = store
        self.bridge = bridge
        self.content = content
        let library = LibraryStore(content: content, store: store, bridge: bridge)
        self.library = library
        self.editorBundle = EditorBundleStore(api: auth.api)
        let writingTime = WritingTimeTracker(api: auth.api,
                                             isSignedIn: { auth.state == .signedIn })
        self.writingTime = writingTime
        writingTime.attach(to: library)
        // Tippaktivität der WebView (eigener Hook neben `onStats`) speist die
        // Idle-Erkennung der Schreibzeit — pausiert bei längerer Tipp-Pause.
        bridge.onActivity = { [weak writingTime] in writingTime?.notifyActivity() }
        // Widerrufen/Wiederherstellen im Editor sichtbar machen (⌘Z fasst in
        // WebKit eine ganze Tippstrecke zu EINEM Schritt zusammen).
        bridge.onHistoryEdit = { [weak library] isUndo, chars in
            library?.reportHistoryEdit(undo: isUndo, chars: chars)
        }
        let sync = SyncEngine(api: auth.api,
                              content: content,
                              store: store,
                              stateFilename: isFallback ? SyncStateStore.fallbackFilename
                                                        : SyncStateStore.defaultFilename,
                              shouldSync: { auth.state == .signedIn })
        sync.editor = bridge   // SyncEngine ↔ Editor-Kopplung (schwach gehalten)
        // Ergebnis eines lokalen Saves → Warn-Banner (Fehler) bzw. dessen Auflösung
        // (Erfolg). Ein fehlgeschlagener Save ist ein echter Datenverlust-Pfad und
        // darf nicht nur im Log stehen.
        bridge.onSaveResult = { [weak library] message in library?.reportSaveResult(message) }
        // Ein Save mit echter Änderung stösst den entprellten Push an — sonst
        // läge der Edit bis zum nächsten Poll-Tick in der Outbox.
        bridge.onLocalChange = { [weak sync] in sync?.noteLocalSave() }
        bridge.rescue.onRestored = { [weak sync] in sync?.noteLocalSave() }
        self.sync = sync
        // Offline-Boot-Lücke: startete die App ohne erreichbaren Server, lief
        // `spellcheckConfig` beim Boot leer zurück → der Spellcheck-Controller
        // wurde nie mounted. Sobald der Server im Sync-Tick antwortet, gibt
        // die Bridge der WebView die Chance, die Initialisierung idempotent
        // nachzuholen (`bridge.pushDeferredSpellcheckInit`).
        sync.onServerReached = { [weak bridge] in
            guard let bridge else { return }
            Task {
                await bridge.pushDeferredSpellcheckInit()
                await bridge.rescue.restoreAll()
            }
        }
        // Beim Öffnen einer Seite gezielt deren frischen Server-Stand ziehen
        // („sicherheitshalber"), statt aufs Poll-Intervall zu warten. Best-effort
        // und still; respektiert den Datenverlust-Schutz (dirty/Outbox bleibt).
        bridge.onPageOpened = { [weak sync] pid in
            Task { await sync?.pullPage(pageId: pid) }
        }
        // Lektorat und Export arbeiten auf dem SERVER-Stand → vorher den offenen
        // Draft sichern (Bridge) und pushen (Sync). Die ⌘S-Semantik, nur awaitbar.
        let saveAndPush: () async -> Void = { [weak bridge, weak sync] in
            await bridge?.flushDraftSave()
            await sync?.syncNow(manual: true)
        }
        self.lektorat = LektoratJobStore(api: auth.api, prepare: saveAndPush)
        self.bookExport = BookExportController(api: auth.api, store: store, library: library,
                                               prepare: saveAndPush)
        self.pageAdmin = PageAdminController(api: auth.api, store: store, library: library) { [weak sync] pageId in
            sync?.forgetPage(pageId)
        }
        // Frühere Fassung: derselbe Vorlauf (Draft sichern + pushen), damit der
        // ersetzte Stand als Revision erhalten bleibt und nichts Ungepushtes die
        // Wiederherstellung danach wieder überschreibt.
        self.revisions = PageRevisionStore(api: auth.api, prepare: { [weak bridge, weak sync] pageId in
            await sync?.prepareRestore(pageId: String(pageId)) { await bridge?.flushDraftSave() }
        }, hasOpenConflict: { [weak sync] pageId in
            sync?.conflicts.contains { $0.pageId == String(pageId) } ?? false
        })
        self.accountDeletion = AccountDeletionController(api: auth.api)
        // Erst NACH bestätigter Server-Löschung lokal aufräumen: Spiegel/Sync-
        // Zustand dieses Servers verwerfen, dann abmelden (→ Login-Screen).
        // Reihenfolge zählt — `endSession()` zuerst würde die UI umschalten, während
        // der Store noch auf die gelöschten Dateien zeigt.
        self.accountDeletion.onDeleted = { [weak self] in
            guard let self else { return }
            await self.purgeLocalDataForCurrentServer()
            self.auth.endSession()
        }
    }

    /// Beim App-Start: Token prüfen, dann Sync hochfahren.
    func bootstrap() async {
        // Vor der Anmeldung: der Editor soll den geretteten Text schon vorfinden.
        if await importFallbackIfNeeded() { sync.resetForFullPull() }
        await bridge.rescue.restoreAll()
        auth.bootstrap()
        sync.start()
    }
}
