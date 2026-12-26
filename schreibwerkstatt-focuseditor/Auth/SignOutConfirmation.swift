//
//  SignOutConfirmation.swift
//  schreibwerkstatt-focuseditor
//
//  Abmelden mit Rückfrage — für die Wege ausserhalb der Einstellungen
//  (App-Menü, Überlauf der Toolbar). Die Einstellungen fragen schon nach;
//  ohne diese Hülle meldete ein Fehlklick im Menü sofort ab, und der
//  Wiedereinstieg verlangt ein neues Gerätetoken per Copy-Paste.
//
//  Als NSAlert statt SwiftUI-`.alert`: das App-Menü hat keine eigene View,
//  an der ein Alert hängen könnte, und der Weg muss auch funktionieren, wenn
//  der Editor gerade nicht steht (Bundle-Fehler, Ladezustand).
//

import AppKit

@MainActor
enum SignOutConfirmation {
    /// Fragt nach und meldet bei Bestätigung ab. Als Sheet am Hauptfenster,
    /// sonst als eigenständiges Fenster.
    static func run(_ auth: AuthStore) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = t("settings.account.signOutAlertTitle")
        alert.informativeText = t("settings.account.signOutAlertMessage")
        alert.addButton(withTitle: t("general.signOut"))
        alert.addButton(withTitle: t("general.cancel"))
        alert.buttons.first?.hasDestructiveAction = true

        let handle: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { Task { await perform(auth) } }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    /// Meldet ab (Rückfrage ist schon erfolgt) und sagt es, wenn der offene
    /// Abschnitt sich nicht sichern liess und die Anmeldung darum besteht.
    static func perform(_ auth: AuthStore) async {
        guard await !auth.signOut() else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = t("settings.account.signOutFailedTitle")
        alert.informativeText = t("settings.account.signOutFailedMessage")
        alert.addButton(withTitle: t("general.close"))
        if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil {
            await alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}
