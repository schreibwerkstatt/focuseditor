//
//  PagesAPI.swift
//  schreibwerkstatt-focuseditor
//
//  Alle Aufrufe auf einzelne Seiten (`/content/pages…`) an einer Stelle: Pfad,
//  Kodierung der ID und Antworttyp. Sync, Bridge und Seitenverwaltung bauten sie
//  vorher je selbst — mal mit, mal ohne Kodierung.
//

import Foundation

struct PagesAPI {
    let api: APIClient

    /// Die ID kommt teils aus der (nicht vertrauenswürdigen) WebView — `/`, `?`
    /// oder `#` dürfen den Pfad nicht verbiegen.
    static func path(_ id: String, _ suffix: String = "") -> String {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        return "/content/pages/" + (id.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + suffix
    }

    func fetch(_ id: String) async throws -> PushResponse {
        try await api.send(Self.path(id), method: .GET, decode: PushResponse.self)
    }

    func update(_ id: String, _ body: PushRequest) async throws -> PushResponse {
        try await api.send(Self.path(id), method: .PUT, body: body, decode: PushResponse.self)
    }

    func create(_ body: CreatePageRequest) async throws -> PushResponse {
        try await api.send("/content/pages", method: .POST, body: body, decode: PushResponse.self)
    }

    /// Nur der Name, bewusst ohne `expected_updated_at`: der Server trennt ein
    /// Rename vom Text.
    func rename(_ id: String, to name: String) async throws -> PushResponse {
        try await api.send(Self.path(id), method: .PUT, body: RenamePageRequest(name: name),
                           decode: PushResponse.self)
    }

    func delete(_ id: String) async throws {
        try await api.sendVoid(Self.path(id), method: .DELETE)
    }
}
