//
//  SyncEngine+Failures.swift
//  schreibwerkstatt-focuseditor
//
//  Wann der Sync aufgibt und wann er wartet:
//   • Netz weg → Durchlauf abbrechen, statt jede Seite und jedes Buch einzeln in
//     den Timeout laufen zu lassen.
//   • Push dauerhaft abgelehnt (403, 413, 5xx …) → mit wachsendem Abstand neu
//     versuchen, statt bei jedem Tick denselben Text zu schicken.
//

import Foundation

/// Ein vom Server abgelehnter Push. An `queuedAt` gebunden: ein neuer Text wird
/// sofort wieder versucht.
struct RejectedPush {
    let queuedAt: Double
    let attempts: Int
    let retryAt: Date

    static func next(after old: RejectedPush?, queuedAt: Double, now: Date = Date()) -> RejectedPush {
        let attempts = old?.queuedAt == queuedAt ? (old?.attempts ?? 0) + 1 : 1
        // 30 s, 1 min, 2 min … höchstens 10 min.
        let delay = min(600, 30 * pow(2, Double(min(attempts, 6) - 1)))
        return RejectedPush(queuedAt: queuedAt, attempts: attempts, retryAt: now.addingTimeInterval(delay))
    }
}

extension SyncEngine {

    /// Führt einen Server-Aufruf aus und führt Buch über die Erreichbarkeit: jede
    /// HTTP-Antwort (auch 4xx/5xx/401) gilt als erreicht, nur `AuthError.network`
    /// nicht. Der Fehler wird unverändert weitergereicht.
    @discardableResult
    func reachableSend<T>(_ call: () async throws -> T) async throws -> T {
        do {
            let result = try await call()
            noteServerReached()
            return result
        } catch {
            if case AuthError.network(let underlying) = error {
                sawTransportError = true
                lastTransportError = error
                transportStrikes += Self.isSlowRatherThanGone(underlying) ? 1 : 2
            } else {
                noteServerReached()
            }
            throw error
        }
    }

    private func noteServerReached() {
        serverReachedThisRun = true
        transportStrikes = 0
    }

    /// Ein Timeout oder Abriss kann am einzelnen (grossen) Request liegen — dann
    /// noch einen Versuch mit dem nächsten. Alles andere heisst: kein Netz.
    private static func isSlowRatherThanGone(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return code == .timedOut || code == .networkConnectionLost
    }

    /// Wirft, wenn ein Server-Wechsel die laufende Arbeit überholt hat.
    /// Gehört nach jeden Netz-Roundtrip, VOR den nächsten Schreibzugriff.
    func ensureNotSuperseded() throws {
        if isSuperseded { throw SyncSuperseded.serverSwitch }
    }

    /// Server offenbar weg → der Rest einer Schleife wäre nur weiteres Warten.
    var isServerGone: Bool { transportStrikes >= 2 }

    /// Prüfpunkt zwischen den Schritten eines Durchlaufs.
    func ensureCanContinue() throws {
        try ensureNotSuperseded()
        if isServerGone, let lastTransportError { throw lastTransportError }
    }

    /// Pusht der Eintrag gerade nicht, weil ihn der Server eben abgelehnt hat?
    func isWaitingAfterRejection(_ entry: OutboxEntry, now: Date) -> Bool {
        guard let rejected = rejectedPushes[entry.pageId] else { return false }
        return rejected.queuedAt == entry.queuedAt && rejected.retryAt > now
    }

    func noteRejection(_ entry: OutboxEntry) {
        runIssues += 1
        rejectedPushes[entry.pageId] = .next(after: rejectedPushes[entry.pageId], queuedAt: entry.queuedAt)
    }
}
