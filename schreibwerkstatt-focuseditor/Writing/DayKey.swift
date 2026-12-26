//
//  DayKey.swift
//  schreibwerkstatt-focuseditor
//
//  Lokaler Kalendertag als `YYYY-MM-DD` — Schlüssel aller „heute"-Zähler.
//

import Foundation

enum DayKey {
    static func string(for date: Date = Date()) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
