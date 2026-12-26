//
//  AuthStore.swift
//  schreibwerkstatt-focuseditor
//
//  Zentrale Auth-Zustandsmaschine für die SwiftUI-Shell. Hält das
//  Device-Token in der Keychain, validiert es gegen den Server und
//  stellt einen vorkonfigurierten `APIClient` für den restlichen
//  Swift-Kern (Sync etc.) bereit.
//
//  Datenverlust-Schutz: Bei 401/Logout wird nur das Token entfernt und
//  auf Re-Login geschaltet — lokale Inhalte bleiben unangetastet.
//

import Foundation
import Observation

@Observable
@MainActor
final class AuthStore {

    /// Keychain-Koordinaten des Device-Tokens.
    private static let keychainService = "ch.schreibwerkstatt.focuseditor.device-token"
    private static let keychainAccount = "default"

    enum State: Equatable {
        case unknown      // Startzustand, vor Bootstrap
        case signedOut    // kein gültiges Token → Login nötig
        case validating   // Login-Prüfung läuft
        case signedIn     // Token vorhanden und (zuletzt) akzeptiert
    }

    private(set) var state: State = .unknown
    var lastError: String?

    /// Vorkonfigurierter Client für authentifizierte Requests.
    /// Zieht das Token bei jedem Request frisch aus der Keychain.
    let api: APIClient

    init() {
        self.api = APIClient(tokenProvider: {
            Keychain.read(service: AuthStore.keychainService,
                          account: AuthStore.keychainAccount)
        })
        // 401 aus beliebigem Request → Session beenden (ohne Datenverlust).
        self.api.onUnauthorized = { [weak self] usedToken in
            Task { @MainActor in self?.handleUnauthorized(usedToken: usedToken) }
        }
    }

    /// Ist ein Token gespeichert? (Format-/Server-unabhängig.)
    var hasStoredToken: Bool {
        Keychain.read(service: Self.keychainService, account: Self.keychainAccount) != nil
    }

    // MARK: - Lifecycle

    /// Beim App-Start: mit gespeichertem Token sofort angemeldet — Schreiben und
    /// Sync warten nicht auf den Server (offline liefe die Prüfung sonst bis zu
    /// 30 s). Die Probe läuft nebenher; ihr 401 geht wie jedes andere über
    /// `handleUnauthorized`, das den offenen Abschnitt vorher sichert.
    func bootstrap() {
        guard hasStoredToken else {
            state = .signedOut
            return
        }
        state = .signedIn
        Task { try? await probe(token: nil) }
    }

    // MARK: - Login

    /// Meldet mit Server-URL + eingefügtem Device-Token an.
    /// Reihenfolge: Format prüfen → URL setzen → gegen Server validieren →
    /// erst bei Erfolg in der Keychain ablegen.
    func signIn(serverURLString: String, rawToken: String) async {
        lastError = nil
        let token = DeviceToken.normalize(rawToken)

        guard DeviceToken.isValidFormat(token) else {
            lastError = AuthError.malformedToken.errorDescription
            return
        }
        guard let normalizedURL = ServerConfig.normalizedURL(from: serverURLString) else {
            lastError = AuthError.invalidServerURL.errorDescription
            return
        }

        state = .validating
        // Der APIClient liest die Basis-URL aus `ServerConfig`, daher muss sie für
        // die Probe gesetzt sein. Den bisherigen Wert merken und bei Fehlschlag
        // zurückrollen — eine fehlgeschlagene Anmeldung darf die zuvor
        // funktionierende Server-Konfiguration nicht dauerhaft überschreiben.
        let previousURL = ServerConfig.baseURLString
        ServerConfig.baseURLString = normalizedURL.absoluteString

        do {
            // Token noch nicht gespeichert → explizit mitgeben.
            try await probe(token: token)
            try Keychain.save(token,
                              service: Self.keychainService,
                              account: Self.keychainAccount)
            state = .signedIn
        } catch {
            ServerConfig.baseURLString = previousURL
            lastError = (error as? LocalizedError)?.errorDescription
                ?? AuthError.network(error).errorDescription
            state = .signedOut
        }
    }

    // MARK: - Logout / 401

    /// Sichert und schliesst den offenen Abschnitt, BEVOR die Session endet. Das
    /// Abmelden baut die Schreibfläche ab (WebView weg) — ungesicherte Anschläge
    /// lägen danach nirgends mehr. `false` = das lokale Sichern schlug fehl.
    /// AppCore verdrahtet das auf `bridge.closePage()`. Lokal, braucht kein Token.
    @ObservationIgnored var closeBeforeSignOut: (@MainActor () async -> Bool)?

    /// Abstand der Sicherungsversuche nach einem 401, solange das Sichern scheitert.
    private static let saveRetryInterval: Duration = .seconds(10)

    /// Manueller Logout: erst sichern, dann Token entfernen; lokale Inhalte
    /// bleiben erhalten. `false` = das Sichern schlug fehl — die Anmeldung
    /// besteht weiter, der Text steht unverändert in der Schreibfläche.
    func signOut() async -> Bool {
        if let close = closeBeforeSignOut, await !close() { return false }
        endSession()
        return true
    }

    /// Session sofort beenden, ohne zu sichern — nur für Aufrufer, die den
    /// offenen Abschnitt schon geschlossen haben (Server-Wechsel, Konto-Löschung).
    func endSession() {
        clearToken()
        state = .signedOut
    }

    /// Reaktion auf ein 401 aus laufendem Betrieb.
    ///
    /// Nur relevant, solange überhaupt eine Session besteht. Ohne Token feuern
    /// Hintergrund-Komponenten trotzdem Requests (OTA-Bundle-Refresh,
    /// `/config`-Seed der Lokalisierung) — deren 401 ist erwartbar und darf
    /// keine „Token ungültig oder widerrufen"-Meldung auf den Login-Screen
    /// schreiben: bei Erstinstallation stand sie dort, obwohl der Nutzer nie
    /// ein Token hatte. Ein 401 während `signIn` (falsch eingefügtes Token)
    /// wird dort selbst gemeldet (`lastError` im `catch`).
    ///
    /// Nur ein 401 auf das AKTUELL gespeicherte Token beendet die Session. Ein
    /// verspätetes 401 eines Requests ohne Token oder mit einem älteren Token
    /// (Token gewechselt, während ein Sync-/OTA-Request noch lief) würde sonst
    /// das eben frisch gespeicherte neue Token löschen.
    private func handleUnauthorized(usedToken: String?) {
        guard let usedToken,
              usedToken == Keychain.read(service: Self.keychainService,
                                         account: Self.keychainAccount) else { return }
        clearToken()
        lastError = AuthError.unauthorized.errorDescription
        Task { @MainActor in
            // Das Token ist tot, der Login-Screen darf aber erst kommen, wenn der
            // Text sicher liegt: solange das Sichern scheitert, bleibt die
            // Schreibfläche stehen (das Speicher-Banner warnt) und es wird
            // erneut versucht. Ein zwischenzeitlicher neuer Login bricht ab.
            while let close = self.closeBeforeSignOut, await !close() {
                try? await Task.sleep(for: Self.saveRetryInterval)
                if self.hasStoredToken || self.state == .signedOut { return }
            }
            if !self.hasStoredToken { self.state = .signedOut }
        }
    }

    // MARK: - Intern

    /// Validierungs-Probe: `GET /me/device-tokens` funktioniert mit einem
    /// Device-Token (nur das Ausstellen via POST ist gesperrt). 200 → ok,
    /// 401 → ungültig; andere Fehler propagieren (Offline etc.).
    private func probe(token: String?) async throws {
        _ = try await api.send("/me/device-tokens",
                               method: .GET,
                               overrideToken: token,
                               decode: DeviceTokenListResponse.self)
    }

    private func clearToken() {
        Keychain.delete(service: Self.keychainService, account: Self.keychainAccount)
    }
}
