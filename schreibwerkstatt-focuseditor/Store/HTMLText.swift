//
//  HTMLText.swift
//  schreibwerkstatt-focuseditor
//
//  HTML → Klartext, einmal für alle: Anzeigetitel, Volltext-Index, Zählwerte
//  (`PageMetrics`), Konflikt-Vergleich und Revisions-Vorschau. Ein gemeinsamer
//  Scanner, damit Tags und Entitäten überall gleich gelesen werden — mit vier
//  eigenen Strippern stand „Tom &amp;amp; Jerry" im Titel, aber „Tom & Jerry" im
//  Vergleich.
//
//  `nonisolated`, weil GRDB die Ableitungen im DB-Writer-Thread aufruft.
//

import Foundation

/// Liest HTML in EINEM Durchgang als Folge von Zeichen (Entitäten aufgelöst) und
/// Tags. Kein Parser — genug für das schlichte HTML, das der Editor schreibt.
nonisolated enum HTMLScanner {

    enum Token {
        case scalar(Unicode.Scalar)
        /// Name klein geschrieben, ohne `/`.
        case tag(name: String, closing: Bool)
    }

    static func scan(_ html: String, _ handle: (Token) -> Void) {
        let v = html.unicodeScalars
        var i = v.startIndex
        while i < v.endIndex {
            let s = v[i]
            if s == "<" {
                let after = v.index(after: i)
                let closing = after < v.endIndex && v[after] == "/"
                let (next, name) = skipTag(v, from: i)
                handle(.tag(name: name, closing: closing))
                i = next
            } else if s == "&", let (next, scalar) = readEntity(v, from: i) {
                handle(.scalar(scalar))
                i = next
            } else {
                handle(.scalar(s))
                i = v.index(after: i)
            }
        }
    }

    /// Überspringt ein Tag ab `<` und liefert die Position dahinter plus den
    /// klein geschriebenen Tag-Namen (ohne `/`). Attribut-Werte mit `>` darin
    /// beenden das Tag hier zu früh — dieselbe (praktisch unkritische) Grenze wie
    /// beim früheren Regex-Strip.
    private static func skipTag(_ v: String.UnicodeScalarView,
                               from start: String.UnicodeScalarView.Index)
        -> (next: String.UnicodeScalarView.Index, name: String) {
        var j = v.index(after: start)
        if j < v.endIndex, v[j] == "/" { j = v.index(after: j) }
        var name = ""
        while j < v.endIndex, isNameScalar(v[j]) {
            name.unicodeScalars.append(lowercased(v[j]))
            j = v.index(after: j)
        }
        while j < v.endIndex, v[j] != ">" { j = v.index(after: j) }
        if j < v.endIndex { j = v.index(after: j) }
        return (j, name)
    }

    /// Liest eine HTML-Entität ab `&` und löst sie in EIN Zeichen auf. `nil`,
    /// wenn sie unbekannt oder unabgeschlossen ist — dann zählt das `&` als
    /// normales Zeichen (und der Rest als Text, wie im Browser).
    private static func readEntity(_ v: String.UnicodeScalarView,
                                   from start: String.UnicodeScalarView.Index)
        -> (next: String.UnicodeScalarView.Index, scalar: Unicode.Scalar)? {
        var j = v.index(after: start)
        var body = ""
        var closed = false
        // Deckel: eine Entität ist kurz — ohne Grenze würde ein einzelnes „&"
        // im Text den halben Absatz aufsaugen.
        while j < v.endIndex, body.unicodeScalars.count <= 10 {
            if v[j] == ";" {
                closed = true
                j = v.index(after: j)
                break
            }
            body.unicodeScalars.append(v[j])
            j = v.index(after: j)
        }
        guard closed, let scalar = resolve(entity: body) else { return nil }
        return (j, scalar)
    }

    /// Entitätsname (oder `#123` / `#x1f60a`) → Zeichen.
    private static func resolve(entity: String) -> Unicode.Scalar? {
        if entity.hasPrefix("#") {
            let digits = entity.dropFirst()
            let value: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits)
            }
            return value.flatMap(Unicode.Scalar.init)
        }
        return entities[entity] ?? entities[entity.lowercased()]
    }

    /// Tag-Namen, die im gerenderten Text eine Zeilengrenze setzen (alles, was
    /// der Browser als Block bzw. Umbruch darstellt). Alles andere ist Inline.
    private static let blockTags: Set<String> = [
        "p", "div", "br", "hr", "li", "ul", "ol", "dl", "dt", "dd",
        "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre",
        "table", "thead", "tbody", "tr", "td", "th",
        "section", "article", "aside", "header", "footer", "nav",
        "figure", "figcaption", "main", "form", "fieldset", "address"
    ]

    /// Die im Editor-HTML praktisch vorkommenden benannten Entitäten. Alles
    /// darüber hinaus liefert der Server als echtes Zeichen (UTF-8) — für die
    /// Zählung genügt diese Auswahl; Unbekanntes zählt als Rohtext.
    private static let entities: [String: Unicode.Scalar] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "shy": "\u{ad}", "ndash": "–", "mdash": "—", "hellip": "…",
        "laquo": "«", "raquo": "»", "bdquo": "„", "sbquo": "‚",
        "ldquo": "\u{201c}", "rdquo": "\u{201d}", "lsquo": "‘", "rsquo": "’",
        "szlig": "ß", "auml": "ä", "ouml": "ö", "uuml": "ü",
        "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü"
    ]

    static func isBlock(_ tag: String) -> Bool { blockTags.contains(tag) }

    /// Leerraum wie `String.trimmingCharacters(in: .whitespacesAndNewlines)` es
    /// sieht. Die häufigen Fälle zuerst — `properties.isWhitespace` ist ein
    /// Unicode-Tabellen-Zugriff und im Millionen-Skalar-Backfill der teure Teil.
    static func isSpace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x20, 0x0A, 0x09, 0x0D, 0x0B, 0x0C, 0xA0: return true
        default: return s.value > 0x2000 && s.properties.isWhitespace
        }
    }

    /// Zeichen, die zu einem Tag-Namen gehören (`div`, `h1`, `figcaption`).
    private static func isNameScalar(_ s: Unicode.Scalar) -> Bool {
        (s.value >= 0x61 && s.value <= 0x7A)   // a–z
            || (s.value >= 0x41 && s.value <= 0x5A)   // A–Z
            || (s.value >= 0x30 && s.value <= 0x39)   // 0–9
    }

    /// ASCII-Kleinschreibung eines Skalars (Tag-Namen sind ASCII).
    private static func lowercased(_ s: Unicode.Scalar) -> Unicode.Scalar {
        guard s.value >= 0x41, s.value <= 0x5A else { return s }
        return Unicode.Scalar(s.value + 32) ?? s
    }
}

/// Lesbarer Text aus HTML.
nonisolated enum HTMLText {

    /// Sichtbarer Platzhalter für eine Trennlinie (`<hr>`) im Konflikt-Vergleich.
    /// Ohne ihn fiele die Linie spurlos weg — ein Konflikt, der nur eine Linie
    /// einfügt oder entfernt, sähe in beiden Spalten identisch aus. Typografisches
    /// Zeichen (Szenentrenner), kein Wort → nicht lokalisiert.
    static let ruleMarker = "* * *"

    /// Nicht-leere Textzeilen: Blockgrenzen trennen, Leerraum-Läufe fallen wie im
    /// Browser zu einem Leerzeichen zusammen. `markingRules` gibt `<hr>` als
    /// eigene Zeile aus. `limit` bricht das Sammeln früh ab (Titel-Ableitung).
    static func lines(from html: String, markingRules: Bool = false, limit: Int = .max) -> [String] {
        var out: [String] = []
        var line = String.UnicodeScalarView()
        var pendingSpace = false

        func flush() {
            pendingSpace = false
            guard !line.isEmpty else { return }
            if out.count < limit { out.append(String(line)) }
            line = String.UnicodeScalarView()
        }

        HTMLScanner.scan(html) { token in
            guard out.count < limit else { return }
            switch token {
            case .scalar(let s) where HTMLScanner.isSpace(s):
                pendingSpace = true
            case .scalar(let s):
                if pendingSpace && !line.isEmpty { line.append(" ") }
                pendingSpace = false
                line.append(s)
            case .tag(let name, _) where HTMLScanner.isBlock(name):
                flush()
                if markingRules && name == "hr" && out.count < limit { out.append(ruleMarker) }
            case .tag:
                break
            }
        }
        flush()
        return out
    }
}

/// Anzeigetitel aus dem HTML: erste nicht-leere Textzeile (max. 80 Zeichen).
nonisolated enum PageTitle {
    static func derive(from html: String) -> String? {
        HTMLText.lines(from: html, limit: 1).first.map { String($0.prefix(80)) }
    }
}

/// Klartext für den Volltext-Index (Picker-Suche): ganzer Text plus Seitenname,
/// damit auch eine reine Inhaltssuche den Namen abdeckt.
nonisolated enum PageText {
    static func plain(html: String, pageName: String?) -> String {
        ([pageName ?? ""] + HTMLText.lines(from: html)).joined(separator: "\n")
    }
}
