//
//  LocalizationController.swift
//  schreibwerkstatt-focuseditor
//
//  SwiftUI-Re-Render-Auslöser für den Sprachwechsel. Bewusst getrennt vom
//  Übersetzungs-Kern (`Localization.swift`: L10nStore + t()/tn() + AppLanguage):
//  Dieser Controller hängt an `EditorBridge` (Server-Default via /config), der
//  Kern bleibt dagegen dependency-frei und damit im Offline-Test-Target nutzbar
//  (geteilte `AuthError.errorDescription` ruft `t()`). Siehe Localization.swift.
//

import Foundation
import Observation

/// Hält die gewählte Sprache, persistiert sie und schiebt die effektive Locale in
/// den nicht-isolierten `L10nStore`, über den jeder Lookup läuft. Das Neu-Rendern
/// bei einem Sprachwechsel löst der Store selbst aus (er ist `Observable`); den
/// Controller braucht nur, wer die Wahl anzeigt oder ändert.
@Observable
@MainActor
final class LocalizationController {
    static let storageKey = AppLanguage.storageKey

    @ObservationIgnored private weak var bridge: EditorBridge?

    /// „Lokale Wahl gewinnt, sonst folgt der Server" — inklusive der Regel, dass
    /// ein eingespielter Server-Wert NICHT als lokale Wahl zählen darf
    /// ([ServerSeededChoice](../Theme/ServerSeededChoice.swift)).
    private let choice = ServerSeededChoice(storageKey: LocalizationController.storageKey)

    var language: AppLanguage {
        didSet {
            choice.persist(language.rawValue)
            apply()
        }
    }

    /// Effektive Locale ("de" oder "en") — abgeleitet aus `language` bzw. System.
    private(set) var locale: String = AppLanguage.stored.localeCode

    init() {
        language = AppLanguage.stored
        apply()
    }

    /// Verbindet den Controller mit der app-weiten Bridge (Quelle für den
    /// Server-Default). Idempotent. Vor `seedFromServerIfNeeded()` aufrufen.
    func bind(_ bridge: EditorBridge) {
        self.bridge = bridge
    }

    /// Zieht die UI-Sprache aus dem Server-Profil (`/config` →
    /// userSettings.locale), solange der Nutzer lokal nichts gewählt hat. Nach
    /// jedem Anmelden aufrufen (der `/config`-Request braucht ein gültiges
    /// Token). Offline/Fehler → bleibt beim aktuellen Wert (System-Fallback).
    /// Eine zwischenzeitliche lokale Wahl gewinnt. Der Seed-Wert wird NICHT
    /// persistiert, damit die „folgt dem Server"-Semantik erhalten bleibt.
    func seedFromServerIfNeeded() async {
        guard !choice.hasLocalOverride, let bridge else { return }
        guard let raw = await bridge.serverLocale() else { return }
        // Server liefert ggf. eine regionale Locale (z. B. "de-CH", s. CLAUDE.md
        // getBookLocale) — exakte `rawValue`-Zuordnung würde daran scheitern. Auf
        // de/en normalisieren (gleiche Regel wie `AppLanguage.localeCode`).
        let server: AppLanguage = raw.lowercased().hasPrefix("de") ? .de : .en
        // Erneut prüfen: der `await` oben gibt dem Nutzer Zeit, inzwischen selbst
        // zu wählen — die lokale Wahl darf der Seed nicht überschreiben.
        guard !choice.hasLocalOverride, server != language else { return }
        choice.seed { language = server }      // UI + Locale, ohne zu persistieren
    }

    private func apply() {
        let resolved = language.localeCode
        locale = resolved
        L10nStore.shared.setLocale(resolved)
    }
}
