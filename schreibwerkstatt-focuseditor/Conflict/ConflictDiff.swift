//
//  ConflictDiff.swift
//  schreibwerkstatt-focuseditor
//
//  Reiner, dependency-freier Diff-Helfer für die Konflikt-Auflösung. Wandelt das
//  HTML zweier Stände (lokal vs. Server) in lesbare Absätze und markiert pro
//  Spalte die Absätze, die auf der jeweils anderen Seite fehlen — die visuelle
//  Grundlage für die Nebeneinander-Ansicht in `ConflictResolutionView`.
//
//  Bewusst KEIN NSAttributedString-HTML-Parsing: das ist OS-versionsabhängig
//  (nicht deterministisch testbar) und braucht WebKit/Main-Thread. Der gemeinsame
//  Scanner (`Store/HTMLText.swift`) ist deterministisch und damit unit-testbar.
//

import Foundation

/// Ein Absatz in einer der beiden Diff-Spalten. `changed == true` heißt: dieser
/// Absatz kommt auf der gegenüberliegenden Seite nicht (gleich) vor.
struct DiffParagraph: Identifiable, Equatable {
    let id: Int
    let text: String
    let changed: Bool
}

/// HTML → lesbare Absätze für den Vergleich (`HTMLText`), Trennlinien sichtbar.
/// `data-bid`-Attribute o. Ä. interessieren hier nicht — es geht nur um den
/// lesbaren Text, nicht um die Speicherform.
enum ConflictText {
    static let ruleMarker = HTMLText.ruleMarker

    static func paragraphs(fromHTML html: String) -> [String] {
        HTMLText.lines(from: html, markingRules: true)
    }
}

/// Absatzweiser Vergleich über `CollectionDifference` (LCS). Markiert in der
/// lokalen Spalte die Einfügungen (nur lokal vorhanden) und in der Server-Spalte
/// die Entfernungen (nur serverseitig vorhanden). Die Spalten sind NICHT
/// zeilensynchron ausgerichtet — jede hebt nur ihre eigenen Unterschiede hervor;
/// das reicht, um „was ist hier anders" auf einen Blick zu sehen.
enum ConflictDiff {
    static func compare(local: [String], server: [String])
        -> (local: [DiffParagraph], server: [DiffParagraph]) {
        let diff = local.difference(from: server)
        var insertedLocal = Set<Int>()
        var removedServer = Set<Int>()
        for change in diff {
            switch change {
            case let .insert(offset, _, _): insertedLocal.insert(offset)
            case let .remove(offset, _, _): removedServer.insert(offset)
            }
        }
        let localOut = local.enumerated().map {
            DiffParagraph(id: $0.offset, text: $0.element, changed: insertedLocal.contains($0.offset))
        }
        let serverOut = server.enumerated().map {
            DiffParagraph(id: $0.offset, text: $0.element, changed: removedServer.contains($0.offset))
        }
        return (localOut, serverOut)
    }
}
