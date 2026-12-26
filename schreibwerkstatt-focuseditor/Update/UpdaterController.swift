//
//  UpdaterController.swift
//  schreibwerkstatt-focuseditor
//
//  Dünne Hülle um Sparkles `SPUStandardUpdaterController` — die EINZIGE Stelle,
//  an der die App das Auto-Update ansteuert. Sparkle zieht die Konfiguration aus
//  der Info.plist (SUFeedURL → GitHub-„latest"-Appcast, SUPublicEDKey →
//  EdDSA-Verifikation, SUEnableAutomaticChecks → Hintergrund-Prüfung). Hier wird
//  nichts davon dupliziert; der Controller bietet nur den manuellen Check fürs
//  Menü/Settings und spiegelt `canCheckForUpdates` für die Button-Aktivierung.
//
//  Distribution: notarisiertes .dmg als GitHub-Release-Asset; das passende
//  appcast.xml erzeugt + signiert `scripts/release-dmg.sh` (generate_appcast)
//  und lädt es als „latest"-Asset hoch. Kein Server-Kontakt nötig.
//
//  NUR im DMG-Target: Die ganze Datei hängt an der Compilation Condition
//  `SPARKLE`, die ausschließlich das Target „schreibwerkstatt-focuseditor"
//  setzt. Im App-Store-Target („Focuseditor-MAS") kompiliert sie zu nichts —
//  ein eigener Update-Mechanismus ist dort verboten, und die Sandbox-Exception
//  für Sparkles Installer-XPC (mach-lookup) würde die Store-Validierung
//  scheitern lassen. Updates übernimmt dort der App Store selbst.
//

#if SPARKLE

import Foundation
import Observation
import Sparkle

/// Besitzt den Sparkle-Updater und macht ihn SwiftUI-tauglich. Wird im App-Scope
/// als `@State` gehalten; `startingUpdater: true` startet die automatische
/// Prüfung sofort beim App-Start (gemäß SUEnableAutomaticChecks).
@Observable
@MainActor
final class UpdaterController {
    private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observation: NSKeyValueObservation?

    /// Treibt den `.disabled`-Zustand des Menü-/Settings-Buttons: Sparkle erlaubt
    /// keinen zweiten Check, solange schon einer läuft.
    var canCheckForUpdates = false

    init() {
        // Kein eigener Delegate nötig — die Standard-UI (Update-Dialog,
        // Fortschritt, Neustart) übernimmt Sparkles `SPUStandardUserDriver`.
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        // Sparkle meldet den Wert per KVO; `.initial` liefert den Startwert mit.
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor [weak self] in self?.canCheckForUpdates = value }
        }
    }

    /// Manuelle Prüfung (Menü „Nach Updates suchen…" / Settings → Konto). Zeigt
    /// bei vorhandenem Update den Standard-Dialog, sonst „Sie sind aktuell".
    func checkForUpdates() {
        controller.updater.checkForUpdates()
    }
}

#endif
