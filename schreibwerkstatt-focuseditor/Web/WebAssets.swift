//
//  WebAssets.swift
//  schreibwerkstatt-focuseditor
//
//  Der Web-Glue der nativen Schale. Das JavaScript und CSS liegt als echte Dateien
//  in `Web/Glue/` (gebündelte Ressourcen), hier wird es nur geladen und in
//  Reihenfolge gebracht:
//   • `bridge-facade.js` — at-document-start in JEDE Seite injiziert; stellt
//     `window.__focusBridge` bereit (das einzige Primitiv, über das die WebView den
//     Swift-Kern erreicht).
//   • `glue-*.js`        — das Boot-Modul der Schale für das OTA-Editor-Bundle,
//     zusammengesetzt von `WebAssets+IndexHTML.swift`.
//   • `boot.css`         — Stil des Boot-Dokuments.
//  Dazu `WebAssets+DevHarness.swift`: eine eigenständige Diagnose-Seite, solange
//  kein Editor-Bundle vorliegt. Kein Produktions-Asset.
//
//  Das echte Editor-Bundle kommt per OTA aus dem Hauptrepo (CLAUDE.md); diese
//  Dateien werden NICHT zu Editor-Code ausgebaut.
//

import Foundation

enum WebAssets {
    /// Name des WKScriptMessage-Handlers. Hier (im dependency-freien Asset-Modul)
    /// verankert, damit `WebAssets` ohne den schweren `EditorBridge`
    /// (WebKit/LocalStore/APIClient) testbar bleibt; `EditorBridge.handlerName`
    /// referenziert ihn. `bridge-facade.js` nennt ihn wörtlich (per Test gesichert).
    static let handlerName = "swBridge"

    /// Die Fragmente des Boot-Moduls. Sie teilen sich EINEN Scope (`fb`,
    /// `currentPageId`, die Helfer) und sind nicht unabhängig: die Reihenfolge ist
    /// bindend. Einzeln sind sie kein gültiges Modul; `WebAssetsSyntaxTests` prüft
    /// das zusammengesetzte Ergebnis.
    static let glueFragments = [
        "glue-spellcheck", "glue-caret", "glue-history", "glue-events",
        "glue-typography", "glue-stats", "glue-mount", "glue-synonyms",
    ]

    static let bridgeFacadeJS = resource("bridge-facade", "js")
    static let bootCSS = resource("boot", "css")
    static let glueJS = glueFragments.map { resource($0, "js") }.joined(separator: "\n")

    /// Anker fürs eigene Bundle: im Test ist das nicht `Bundle.main`.
    private final class BundleToken {}

    /// Liest eine gebündelte Datei. Fehlt sie, ist das App-Paket kaputt und der
    /// Editor könnte nie starten; lieber laut als mit leerer Schreibfläche.
    private static func resource(_ name: String, _ ext: String) -> String {
        guard let url = Bundle(for: BundleToken.self).url(forResource: name, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("Web-Ressource \(name).\(ext) fehlt im App-Paket")
        }
        return text
    }
}
