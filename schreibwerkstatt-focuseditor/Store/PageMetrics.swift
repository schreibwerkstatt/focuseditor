//
//  PageMetrics.swift
//  schreibwerkstatt-focuseditor
//
//  Zählwerte einer Seite (Zeichen + Wörter) aus ihrem gespiegelten HTML.
//  Speist die Zahlen im Seiten-Picker (Zeile + Summenzeile) — der Server-Tree
//  liefert keine Zählwerte, also rechnet sie der lokale Spiegel selbst.
//
//  Die Zählung SPIEGELT bewusst die Editor-Zählung in der WebView
//  ([WebAssets+IndexHTML](../Web/WebAssets+IndexHTML.swift), `countAndReport`):
//  Wörter = Läufe zwischen Leerraum, Zeichen = Länge des GERENDERTEN Textes
//  (inkl. Leerzeichen, Blockgrenzen als ein Zeilenumbruch). Damit zeigt der
//  Picker für die offene Seite dieselbe Zahl wie die Toolbar — eine zweite,
//  abweichende Metrik wäre schlimmer als keine.
//
//  Kein `NSAttributedString`-HTML-Parser und keine Regex: der gemeinsame Scanner
//  (`HTMLScanner`) läuft in einem Durchgang über die Unicode-Skalare. Beim einmaligen Backfill eines
//  grossen Buchs (mehrere Tausend Seiten, s. `GRDBLocalStore`) zählt genau das —
//  ein Regex-Strip pro Seite wäre am Start spürbar.
//

import Foundation

/// Zählwerte einer Seite. `chars` inkl. Leerzeichen, aber ohne führenden/
/// abschliessenden Leerraum — so ist `chars == 0` verlässlich „Seite ist leer"
/// (auch bei einem leeren Absatz `<p><br></p>`, den der Editor anlegt).
nonisolated struct PageStats: Codable, Equatable {
    var chars: Int
    var words: Int

    static let zero = PageStats(chars: 0, words: 0)

    /// Keine Zeichen → unbeschriebene Seite (treibt das „leer"-Badge im Picker).
    var isEmpty: Bool { chars == 0 }
}

nonisolated enum PageMetrics {

    /// Zählt Zeichen + Wörter im gerenderten Text des HTML.
    static func counts(html: String) -> PageStats {
        var chars = 0
        var words = 0
        var inWord = false
        // Offener Leerraum (echte Leerzeichen ODER Blockgrenzen). Als Flag, nicht
        // als Zähler: der Browser klappt Leerraum-Läufe im gerenderten Text zu EINEM
        // Zeichen zusammen (`white-space`-Collapsing) — „a  b" und „<p>a</p><p>b</p>"
        // sind beide 3 bzw. 3+1+1 Zeichen. Gezählt wird er erst, wenn danach
        // wirklich Text kommt: so fällt führender/abschliessender Leerraum weg (und
        // eine „leere" Seite bleibt verlässlich bei 0).
        var pendingSpace = false

        func take(_ s: Unicode.Scalar) {
            if HTMLScanner.isSpace(s) {
                pendingSpace = true
                inWord = false
                return
            }
            if chars > 0 && pendingSpace { chars += 1 }
            pendingSpace = false
            chars += 1
            if !inWord {
                words += 1
                inWord = true
            }
        }

        HTMLScanner.scan(html) { token in
            switch token {
            case .scalar(let scalar):
                take(scalar)
            case .tag(let name, _):
                // Blockgrenze verhält sich wie ein Zeilenumbruch im gerenderten
                // Text; Inline-Tags (<em>, <strong>) trennen KEIN Wort — sonst
                // zählte „Wo<em>rt</em>" als zwei Wörter.
                if HTMLScanner.isBlock(name) {
                    pendingSpace = true
                    inWord = false
                }
            }
        }
        return PageStats(chars: chars, words: words)
    }
}
