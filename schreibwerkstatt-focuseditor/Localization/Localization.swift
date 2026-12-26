//
//  Localization.swift
//  schreibwerkstatt-focuseditor
//
//  Zweisprachige (de/en) Oberfläche des nativen macOS-Clients. Die Strings der
//  App-Shell sind macOS-spezifisch (Settings, Toolbar, Kürzel-Hilfe, Login, …)
//  und existieren NICHT in der Web-i18n — sie haben einen eigenen Namespace
//  `macclient.*`.
//
//  Quelle der Strings sind ausschliesslich die im App-Bundle mitgelieferten
//  `mac-de.json`/`mac-en.json` (Fallback-Kette, gespiegelt aus der Web-`i18n.js`):
//    bundled[locale][key]  →  bundled["de"][key]  →  key
//  Der Server liefert keine Strings für die Schale; ein neuer Text kommt mit
//  dem nächsten App-Release.
//
//  HARTE REGEL: Strings werden NIE direkt im Code dupliziert — immer `t(key)`.
//  Plural über `tn(count, baseKey)` (wählt `<key>.one` / `<key>.other`).
//
//  MainActor-Default-Isolation des Projekts: `t()`/`tn()` und der `L10nStore`
//  sind bewusst `nonisolated`, damit auch nicht-isolierte Aufrufer (z. B.
//  `AuthError.errorDescription`, Enum-`label`s) sie verwenden können.
//

import Foundation
import Observation

// MARK: - Lookup-Store (thread-sicher, isolations-frei)

/// Hält die geladenen Kataloge und löst Keys auf. Bewusst `nonisolated` und
/// lock-geschützt, damit der Lookup von überall (auch von Hintergrund-Threads
/// und nicht-isolierten Protokoll-Anforderungen) sicher ist.
///
/// `Observable` von Hand (das Makro kann kein Lock): jedes `t()` im Body einer
/// View meldet einen Lesezugriff auf die Sprache an, ein Sprachwechsel rendert
/// also genau die Views neu, die Texte zeigen. Niemand muss dafür mehr den
/// `LocalizationController` als blosse Abhängigkeit mitführen.
nonisolated final class L10nStore: Observable, @unchecked Sendable {
    static let shared = L10nStore()

    private let registrar = ObservationRegistrar()

    private let lock = NSLock()
    /// locale → (key → value)
    private var bundled: [String: [String: String]] = [:]
    private var locale: String

    private init() {
        // Schon hier die gewählte Sprache, nicht erst über den Controller: der
        // Editor-Cache schreibt seine `index.html` (samt Texten) beim Start,
        // bevor der `LocalizationController` existiert.
        locale = AppLanguage.stored.localeCode
        loadBundled()
        Self.removeLegacyOTACache()
    }

    // MARK: Laden

    /// Lädt die im App-Bundle mitgelieferten Kataloge (Offline-Fallback).
    private func loadBundled() {
        var loaded: [String: [String: String]] = [:]
        for code in ["de", "en"] {
            if let dict = Self.readCatalog(bundleResource: "mac-\(code)") {
                loaded[code] = dict
            }
        }
        lock.lock(); bundled = loaded; lock.unlock()
    }

    /// Räumt den String-Override weg, den ältere Versionen vom Server gezogen
    /// und im App-Support gecacht haben (`i18n-cache.json` + ETag-Sidecar).
    /// Er wird nicht mehr gelesen; liegen bleiben soll er trotzdem nicht.
    private static func removeLegacyOTACache() {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                      in: .userDomainMask,
                                                      appropriateFor: nil, create: false)
        else { return }
        let dir = base.appendingPathComponent("schreibwerkstatt-focuseditor", isDirectory: true)
        for name in ["i18n-cache.json", "i18n-cache.meta.json"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    private static func readCatalog(bundleResource name: String) -> [String: String]? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return nil }
        return dict
    }

    // MARK: Setzen

    func setLocale(_ code: String) {
        guard code != currentLocale() else { return }
        registrar.withMutation(of: self, keyPath: \.localeCode) {
            lock.lock(); locale = code; lock.unlock()
        }
    }

    /// Aktive Locale ("de"/"en") — z. B. für `RelativeDateTimeFormatter`.
    var localeCode: String {
        registrar.access(self, keyPath: \.localeCode)
        return currentLocale()
    }

    private func currentLocale() -> String {
        lock.lock(); defer { lock.unlock() }
        return locale
    }

    // MARK: Auflösen

    func resolve(_ key: String) -> String {
        // Vor dem Lock: die Beobachtung nimmt ihr eigenes.
        registrar.access(self, keyPath: \.localeCode)
        lock.lock(); defer { lock.unlock() }
        return bundled[locale]?[key]
            ?? bundled["de"]?[key]
            ?? key
    }

    /// Ersetzt `{name}`-Platzhalter (gleiche Syntax wie die Web-i18n).
    static func interpolate(_ template: String, _ params: [String: String]) -> String {
        guard !params.isEmpty else { return template }
        var out = template
        for (k, v) in params {
            out = out.replacingOccurrences(of: "{\(k)}", with: v)
        }
        return out
    }
}

// MARK: - Globale Kurzformen

/// Übersetzt `key` in der aktiven Sprache und ersetzt `{param}`-Platzhalter.
nonisolated func t(_ key: String, _ params: [String: String] = [:]) -> String {
    L10nStore.interpolate(L10nStore.shared.resolve(key), params)
}

/// Plural-Variante: wählt `<baseKey>.one` (count == 1) bzw. `<baseKey>.other`
/// und stellt die Zahl als `{n}` bereit.
nonisolated func tn(_ count: Int, _ baseKey: String, _ params: [String: String] = [:]) -> String {
    var p = params
    p["n"] = "\(count)"
    return t(count == 1 ? "\(baseKey).one" : "\(baseKey).other", p)
}

// MARK: - App-Sprache

/// Wahl der Oberflächensprache. `system` folgt der Systemsprache (de/en).
/// Der zugehörige `LocalizationController` (SwiftUI-Re-Render + Server-Seeding
/// via EditorBridge) liegt bewusst in `LocalizationController.swift` — so bleibt
/// dieser Übersetzungs-Kern dependency-frei und im Offline-Test-Target nutzbar.
nonisolated enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case de
    case en

    static let storageKey = "app.language"

    /// Gespeicherte Wahl; ohne (gültige) Wahl folgt die App dem System.
    static var stored: AppLanguage {
        UserDefaults.standard.string(forKey: storageKey).flatMap(AppLanguage.init) ?? .system
    }

    var id: String { rawValue }

    /// Konkrete Locale. `system` liest die bevorzugte Systemsprache; alles ausser
    /// Deutsch fällt auf Englisch (die App liefert genau de/en).
    var localeCode: String {
        switch self {
        case .de: return "de"
        case .en: return "en"
        case .system:
            let pref = Locale.preferredLanguages.first ?? "de"
            return pref.lowercased().hasPrefix("de") ? "de" : "en"
        }
    }

    var label: String {
        switch self {
        case .system: return t("settings.language.system")
        case .de:     return "Deutsch"
        case .en:     return "English"
        }
    }
}
