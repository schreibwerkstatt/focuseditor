//
//  SyncState.swift
//  schreibwerkstatt-focuseditor
//
//  Persistente Server-Koordinationsdaten des Syncs — getrennt vom LocalStore
//  (Inhalte UND Push-Basen, s. dort). Hält, was nicht an einer Seite hängt:
//   • `bookIds`   — bekannte Bücher (aus GET /content/books).
//   • `cursors`   — Keyset-Pull-Cursor pro Buch.
//   • `conflicts` — offene 409-Konflikte.
//
//  JSON-Snapshot im Application-Support, klein genug für einen Voll-Rewrite.
//

import Foundation
import OSLog

nonisolated private let syncStateLog = AppLog.syncState

// `nonisolated`, weil der Snapshot off-main (auf der `ioQueue`) encodiert wird —
// unter der MainActor-Default-Isolation des Targets wäre die Codable-Conformance
// sonst MainActor-isoliert und off-main nicht nutzbar (wie StoredPage/OutboxEntry).
nonisolated struct SyncState: Codable, Sendable, Equatable {
    /// Bekannte Buch-IDs (Server `id`).
    var bookIds: [Int] = []
    /// Pull-Cursor je Buch-ID.
    var cursors: [Int: SyncCursorDTO] = [:]
    /// Offene, noch nicht aufgelöste 409-Konflikte. MIT persistiert (statt rein
    /// in-memory), damit ein App-Neustart die Konflikt-Markierung NICHT verliert:
    /// sonst würde die betroffene Seite beim nächsten Start blind neu gepusht,
    /// liefe wieder ins 409 und der Nutzer verlöre die Spur (mehrere nutzlose
    /// Merge-Roundtrips je Start).
    var conflicts: [SyncConflict] = []

    /// Alt-Bestand: Push-Basen, die früher hier lagen und heute Spalten der Seite
    /// sind (`page.serverBaseISO` / `serverBaseHtml`). `SyncEngine.migrateLegacyBases`
    /// zieht sie einmalig um und leert die Felder.
    ///
    /// Die ISO-Basen werden bis dahin weiter mitgeschrieben: gingen sie vor dem
    /// Umzug verloren, müsste jede offene Seite über einen Merge neu geklärt
    /// werden. Der Ancestor (das volle Server-HTML jeder Seite, gemessen 19 MB)
    /// dagegen nicht — er machte jeden Snapshot zum 20-MB-Write.
    var legacyBaseISO: [String: String] = [:]
    var legacyServerBaseHtml: [String: String] = [:]

    init() {}

    enum CodingKeys: String, CodingKey {
        case bookIds, cursors, conflicts
        case legacyBaseISO = "serverBaseISO"
        case legacyServerBaseHtml = "serverBaseHtml"
    }

    // Tolerant gegen fehlende Keys (ältere Snapshots ohne `serverBaseHtml`/
    // `conflicts`), damit ein neues Feld nicht den ganzen Sync-Zustand verwirft.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookIds = try c.decodeIfPresent([Int].self, forKey: .bookIds) ?? []
        cursors = try c.decodeIfPresent([Int: SyncCursorDTO].self, forKey: .cursors) ?? [:]
        legacyBaseISO = try c.decodeIfPresent([String: String].self, forKey: .legacyBaseISO) ?? [:]
        conflicts = try c.decodeIfPresent([SyncConflict].self, forKey: .conflicts) ?? []
        legacyServerBaseHtml = try c.decodeIfPresent([String: String].self,
                                                     forKey: .legacyServerBaseHtml) ?? [:]
    }

    /// Explizit (statt synthetisiert), damit `legacyServerBaseHtml` NICHT wieder
    /// mitgeschrieben wird — sonst käme die 19-MB-Last mit dem ersten Snapshot
    /// zurück.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bookIds, forKey: .bookIds)
        try c.encode(cursors, forKey: .cursors)
        try c.encode(conflicts, forKey: .conflicts)
        if !legacyBaseISO.isEmpty { try c.encode(legacyBaseISO, forKey: .legacyBaseISO) }
    }
}

/// Ein erfasster, noch nicht aufgelöster Server-Konflikt (409/404).
nonisolated struct SyncConflict: Codable, Sendable, Equatable, Identifiable {
    var id: String { pageId }
    var pageId: String
    /// Anzeigename der Seite (für die Konflikt-UI) — lokaler `pageName`/Titel.
    var pageName: String?
    var serverUpdatedAt: String?
    var serverEditorName: String?
}

/// Lädt/speichert `SyncState` als JSON-Snapshot.
///
/// Der In-Memory-Zustand lebt auf dem MainActor; das Encodieren + Schreiben
/// läuft NICHT dort, sondern auf einer eigenen seriellen Queue. So blockiert
/// ein Pull-Tick den Main-Thread nicht. FIFO-Serialität garantiert Last-Write-Wins.
@MainActor
final class SyncStateStore {
    /// `var`, weil ein Server-Wechsel den Pfad auf den neuen Namespace umlenkt.
    private var url: URL
    private let filename: String
    private(set) var state: SyncState
    /// Serielle I/O-Queue: encode + atomic write off-main, in Aufruf-Reihenfolge.
    private let ioQueue = DispatchQueue(label: "ch.schreibwerkstatt.focuseditor.syncstate.io")
    /// Zuletzt zum Schreiben abgeschickter Stand — Grundlage der Änderungs-
    /// Erkennung in `persist()`. `nil` = noch nichts geschrieben (erster Write
    /// läuft unbedingt, auch nach einem korrupten/fehlenden Snapshot).
    private var lastPersisted: SyncState?

    nonisolated static let defaultFilename = "syncstate.json"
    /// Eigener Zustand für den Ersatzspeicher (`InMemoryLocalStore`): er zieht
    /// seinen Spiegel selbst. Teilte er sich Cursor und Basen mit der Datenbank,
    /// stünden diese nach dem nächsten normalen Start VOR deren Inhalt — ein Push
    /// überschriebe dann neuere Server-Stände ohne 409.
    nonisolated static let fallbackFilename = "syncstate-fallback.json"

    init(filename: String = SyncStateStore.defaultFilename) {
        self.filename = filename
        AppSupport.migrateLegacyFileIfNeeded(named: filename)
        self.url = AppSupport.serverDir().appendingPathComponent(filename)
        self.state = Self.loadState(from: url)
    }

    /// Lädt den Snapshot defensiv: Eine fehlende Datei ist der Normalfall
    /// (Erststart) → leerer Zustand, kommentarlos. Eine VORHANDENE, aber nicht
    /// dekodierbare Datei ist dagegen ein echter Fehler: geht der Cursor verloren,
    /// folgt ein Voll-Pull. Darum die korrupte Datei NICHT überschreiben,
    /// sondern als `.corrupt`-Sidecar wegsichern (forensisch + Recovery von Hand)
    /// und den Vorfall loggen, statt ihn still zu verschlucken.
    private static func loadState(from url: URL) -> SyncState {
        guard let data = try? Data(contentsOf: url) else { return SyncState() }
        if let loaded = try? JSONDecoder().decode(SyncState.self, from: data) {
            return loaded
        }
        let backup = url.appendingPathExtension("corrupt")
        try? FileManager.default.removeItem(at: backup)
        do {
            try FileManager.default.moveItem(at: url, to: backup)
            syncStateLog.error("SyncState korrupt — nach \(backup.lastPathComponent, privacy: .public) gesichert; starte mit leerem Zustand (Voll-Pull folgt)")
        } catch {
            syncStateLog.error("SyncState korrupt UND Sicherung fehlgeschlagen (\(error.localizedDescription, privacy: .public)); starte mit leerem Zustand")
        }
        return SyncState()
    }

    /// Server-Wechsel: Pfad auf den Namespace des aktuellen Servers umlenken und
    /// den Zustand (Buch-IDs/Cursor/Konflikte) des neuen Servers laden. Verwirft den
    /// In-Memory-Zustand des alten Servers, ohne dessen Datei zu löschen
    /// (Rückwechsel behält den Cursor).
    func reloadForCurrentServer() {
        AppSupport.migrateLegacyFileIfNeeded(named: filename)
        url = AppSupport.serverDir().appendingPathComponent(filename)
        state = Self.loadState(from: url)
        // Anderer Server = andere Datei → die Änderungs-Erkennung darf nicht mit
        // dem Stand des alten Servers vergleichen.
        lastPersisted = nil
    }

    /// Mutiert den Zustand (MainActor) und stößt einen Background-Snapshot an.
    func mutate(_ block: (inout SyncState) -> Void) {
        block(&state)
        persist()
    }

    #if DEBUG
    /// Test-Helfer: blockiert, bis alle anstehenden Snapshot-Schreibvorgänge auf
    /// der seriellen I/O-Queue durch sind. Erlaubt einen deterministischen
    /// Disk-Roundtrip-Test (persistieren → neuer Store liest denselben Stand),
    /// ohne auf das asynchrone Schreiben zu pollen. Nur in Debug-Builds.
    func flushForTesting() { ioQueue.sync {} }
    #endif

    /// Reicht eine Wert-Kopie (COW, Sendable) an die I/O-Queue; encode + write
    /// passieren dort, nicht auf dem MainActor.
    private func persist() {
        // Änderungs-Erkennung: der Pull schreibt den Cursor JEDES Buchs bei JEDEM
        // Tick zurück (`$0.cursors[bookId] = resp.cursor`), auch wenn er sich nicht
        // bewegt hat — bei 9 Büchern also ~9 Snapshots pro Poll-Tick, für nichts.
        // Ist der Zustand identisch zum letzten Write, hier abbrechen.
        if let lastPersisted, lastPersisted == state { return }
        lastPersisted = state

        let snapshot = state
        let url = self.url
        ioQueue.async {
            do {
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                // Schreibfehler (Platte voll/Permissions) nicht still schlucken:
                // sonst läuft der In-Memory-Zustand weiter, während die Cursor auf
                // der Platte veralten — beim nächsten Start unbemerkt mehr Pull.
                syncStateLog.error("SyncState-Persistenz fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
