//
//  GRDBLocalStore+Schema.swift
//  schreibwerkstatt-focuseditor
//
//  Schema und Migrationen des SQLite-Spiegels. Bestehende Migrationen nie
//  ändern — nur neue anhängen.
//

import Foundation
import GRDB

extension GRDBLocalStore {

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1_pages_outbox") { db in
            // Spiegel der Seiten. Spaltennamen == StoredPage-Properties
            // (GRDB-Codable-Record mappt direkt darauf).
            try db.create(table: "page") { t in
                t.primaryKey("id", .text)
                t.column("html", .text).notNull().defaults(to: "")
                t.column("title", .text)
                t.column("pageName", .text)
                t.column("bookId", .integer)
                t.column("chapterId", .integer)
                t.column("updatedAt", .double).notNull().defaults(to: 0)
                t.column("baseUpdatedAt", .double)
            }
            // Schreib-Queue: genau ein Eintrag pro Seite (jüngster Stand gewinnt)
            // → pageId ist Primärschlüssel.
            try db.create(table: "outbox") { t in
                t.primaryKey("pageId", .text)
                t.column("html", .text).notNull().defaults(to: "")
                t.column("baseUpdatedAt", .double)
                t.column("queuedAt", .double).notNull().defaults(to: 0)
            }
            // Picker-Filter + Pull sind buch-skopiert.
            try db.create(index: "page_on_bookId", on: "page", columns: ["bookId"])
        }
        m.registerMigration("v2_outbox_queuedAt_index") { db in
            // `pendingOutbox()` liest die Queue in `queuedAt`-Reihenfolge (FIFO-Push).
            // Ohne Index ist das ein Full-Table-Scan + Sortierung — bei normalerweise
            // winziger Outbox unkritisch, aber bei einem grossen Offline-Rückstau
            // (lange offline, viele Seiten editiert) würde der Read den Push-Tick
            // bremsen. Index hält die geordnete Lese-Operation auch dann flott.
            try db.create(index: "outbox_on_queuedAt", on: "outbox", columns: ["queuedAt"])
        }
        m.registerMigration("v3_page_fts") { db in
            // Volltext-Index über den Seiteninhalt (Picker-Inhaltssuche). Standalone-
            // FTS5 (KEIN external-content): der durchsuchbare Klartext muss erst aus
            // dem HTML gezogen werden (SQL kann keine Tags strippen), darum pflegt
            // der Swift-Code den Index bei jedem Write (s. `upsertSearchIndex`) statt
            // per Trigger. `unicode61 remove_diacritics 2` → akzentunabhängige Suche
            // („cafe" findet „café"); `id UNINDEXED` hält nur die Verknüpfung, ohne
            // die ID selbst zu tokenisieren.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE page_fts USING fts5(
                    id UNINDEXED,
                    content,
                    tokenize = 'unicode61 remove_diacritics 2'
                )
                """)
        }
        m.registerMigration("v4_page_serverBaseHtml") { db in
            // Merge-Ancestor (Server-HTML der letzten Basis) je Seite. Lag früher als
            // `serverBaseHtml`-Dictionary im `SyncState`-JSON — dort kodierte jede
            // Mutation den GANZEN Snapshot neu (gemessen: 20 MB alle ~5 s, weil der
            // Poll-Tick pro Buch den Cursor zurückschreibt). Als Spalte an der Seite
            // ist es ein Row-Update statt eines Voll-Rewrites.
            //
            // BEWUSST NICHT in `StoredPage` aufgenommen: der Record schreibt per
            // `save`/`update` nur seine eigenen Spalten, diese bleibt dabei
            // unangetastet — sonst würde jeder Pull-/Save-Write den Ancestor
            // mitschleppen (und beim Pull mit dem neuen Server-HTML überschreiben,
            // bevor der Merge ihn braucht).
            try db.alter(table: "page") { t in
                t.add(column: "serverBaseHtml", .text)
            }
        }
        m.registerMigration("v5_page_counts") { db in
            // Zählwerte je Seite (Zeichen/Wörter) für den Seiten-Picker. Als
            // Spalten, weil sie sonst bei JEDEM Öffnen des Pickers aus dem HTML
            // ALLER Seiten des Buchs neu gerechnet werden müssten (bei einem
            // grossen Buch mehrere Tausend Seiten × mehrere KB).
            //
            // NULL = noch nicht gerechnet (Alt-Bestand) — `startMaintenance`
            // trägt sie nach dem Öffnen der DB nach, in Häppchen statt in einer
            // Riesen-Transaktion. Bewusst NICHT in der Migration selbst: die läuft
            // beim Start, und ein Voll-Rechnen mit allen HTML-Bodies im Speicher
            // wäre genau dort am unpassendsten.
            //
            // BEWUSST NICHT in `StoredPage` (wie `serverBaseHtml`): der Record
            // schreibt nur seine eigenen Spalten, die Zählwerte pflegt
            // `upsertDerived` in derselben Transaktion.
            try db.alter(table: "page") { t in
                t.add(column: "charCount", .integer)
                t.add(column: "wordCount", .integer)
            }
        }
        m.registerMigration("v6_outbox_saveIds") { db in
            // Save-Kennungen je Outbox-Eintrag (`save_id` / `own_save_ids`, s.
            // `OutboxEntry`). Die Liste liegt als JSON-Text (GRDB kodiert Codable-
            // Arrays so). Ein Bestandseintrag bekommt hier eine echte UUID —
            // eine SQL-Zufallszahl wäre kein UUID v4, und der Server ignoriert
            // ungültige Kennungen still.
            try db.alter(table: "outbox") { t in
                t.add(column: "saveId", .text).notNull().defaults(to: "")
                t.add(column: "sentUnconfirmedIds", .text).notNull().defaults(to: "[]")
            }
            for pageId in try String.fetchAll(db, sql: "SELECT pageId FROM outbox") {
                try db.execute(sql: "UPDATE outbox SET saveId = ? WHERE pageId = ?",
                               arguments: [OutboxEntry.newSaveId(), pageId])
            }
        }
        m.registerMigration("v7_page_serverBaseISO") { db in
            // Exakte Server-ISO der Push-Basis. Lag im `SyncState`-JSON — dort
            // schrieb jede gepullte oder gepushte Seite die Basen ALLER Seiten neu,
            // und Text und Basis waren nie gemeinsam gesichert. Die Altwerte holt
            // `importLegacyBases` nach. Wie `serverBaseHtml` nicht in `StoredPage`.
            try db.alter(table: "page") { t in
                t.add(column: "serverBaseISO", .text)
            }
        }
        m.registerMigration("v8_page_fts_rowid") { db in
            // Der Index-Eintrag trägt neu die `rowid` der Seite, und sein Text löst
            // HTML-Entitäten auf. Leeren genügt: den Neuaufbau macht `startMaintenance`
            // im Hintergrund, nicht die Migration beim Start.
            try db.execute(sql: "DELETE FROM page_fts")
        }
        return m
    }
}
