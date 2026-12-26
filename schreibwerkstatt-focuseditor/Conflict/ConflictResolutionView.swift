//
//  ConflictResolutionView.swift
//  schreibwerkstatt-focuseditor
//
//  Sheet zur informierten Konflikt-Auflösung: zeigt den lokalen und den
//  Server-Stand NEBENEINANDER (mit absatzweisem Diff-Highlight), nennt den
//  serverseitigen Bearbeiter + Zeitpunkt und lässt den Nutzer bewusst wählen,
//  welcher Stand gewinnt. Löst das alte „blind im Toolbar-Dropdown lokal/server
//  wählen" ab. Die eigentliche Auflösung macht weiter `SyncEngine.resolveConflict`
//  (Force-Push bzw. Server übernehmen) — hier wird nur informiert gewählt.
//
//  Sonderfall „serverseitig gelöscht" (404): es gibt keinen zweiten Stand. Dann
//  zeigt das Sheet nur den lokalen Text und bietet an, ihn als neuen Abschnitt
//  anzulegen, zu kopieren oder zu verwerfen.
//

import AppKit
import SwiftUI

struct ConflictResolutionView: View {
    let conflict: SyncConflict

    @Environment(SyncEngine.self) private var sync
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    private enum LoadState: Equatable {
        case loading
        case failed
        case loaded(local: [DiffParagraph], server: [DiffParagraph])
        case serverGone(local: [DiffParagraph])
    }

    @State private var state: LoadState = .loading
    @State private var resolving = false
    @State private var confirmingDiscard = false
    @State private var copied = false
    /// Fehler beim Anlegen/Verwerfen — das Sheet bleibt dann offen.
    @State private var goneError: String?
    /// Fehler beim Auflösen — das Sheet bleibt dann ebenfalls offen.
    @State private var resolveError: String?

    private var goneParagraphs: [DiffParagraph]? {
        if case let .serverGone(local) = state { return local }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 720, minHeight: 460)
        .background(BrandColor.bg)
        .task { await load() }
        .alert(t("conflict.gone.discardTitle"), isPresented: $confirmingDiscard) {
            Button(t("general.cancel"), role: .cancel) {}
            Button(t("conflict.gone.discard"), role: .destructive) { discardGone() }
        } message: {
            Text(t("conflict.gone.discardMessage"))
        }
    }

    // MARK: - Kopf

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(conflict.pageName ?? conflict.pageId)
                .font(BrandFont.serif(16, weight: .semibold))
                .foregroundStyle(BrandColor.text)
            Text(subtitle)
                .font(BrandFont.sans(11))
                .foregroundStyle(BrandColor.muted)
            // Die Wahl unten betrifft nur kollidierende Absätze (3-Wege-Merge,
            // `SyncEngine.resolveConflict`) — der Diff zeigt dagegen alles.
            Text(goneParagraphs == nil ? t("conflict.hint") : t("conflict.gone.hint"))
                .font(BrandFont.sans(11))
                .foregroundStyle(BrandColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    /// „Server geändert von <Name> · <relativ>" — so viel, wie der 409 hergibt.
    private var subtitle: String {
        if goneParagraphs != nil { return t("conflict.gone.subtitle") }
        let who = conflict.serverEditorName?.trimmingCharacters(in: .whitespaces)
        let when = conflict.serverUpdatedAt.flatMap { ISOTime.millis($0) }
            .map { Date(timeIntervalSince1970: Double($0) / 1000) }
        if let who, !who.isEmpty, let when {
            return t("conflict.subtitle.byWhen",
                     ["who": who, "when": RelativeTime.string(for: when)])
        }
        if let who, !who.isEmpty {
            return t("conflict.subtitle.by", ["who": who])
        }
        return t("conflict.subtitle.generic")
    }

    // MARK: - Inhalt (Nebeneinander)

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            VStack(spacing: 10) {
                Image(systemName: "wifi.slash").foregroundStyle(BrandColor.muted)
                    .accessibilityHidden(true)
                Text(t("conflict.loadFailed"))
                    .font(BrandFont.sans(12))
                    .foregroundStyle(BrandColor.muted)
                    .multilineTextAlignment(.center)
                // Transienter Lade-/Netzfehler → erneut versuchen, ohne das Sheet zu
                // schliessen und neu öffnen zu müssen (wie der Picker-Leerzustand).
                Button(t("content.retry")) {
                    state = .loading
                    Task { await load() }
                }
                .buttonStyle(.plain)
                .font(BrandFont.sans(11, weight: .semibold))
                .foregroundStyle(BrandColor.primary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        case let .loaded(local, server):
            HStack(spacing: 0) {
                column(title: t("conflict.column.local"), paragraphs: local, tint: BrandColor.success)
                Divider()
                column(title: t("conflict.column.server"), paragraphs: server, tint: BrandColor.primary)
            }
        case let .serverGone(local):
            column(title: t("conflict.column.local"), paragraphs: local, tint: BrandColor.success)
        }
    }

    private func column(title: String, paragraphs: [DiffParagraph], tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(BrandFont.sans(11, weight: .semibold))
                .foregroundStyle(BrandColor.subtle)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .accessibilityAddTraits(.isHeader)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if paragraphs.isEmpty {
                        Text(t("conflict.empty"))
                            .font(BrandFont.sans(11))
                            .foregroundStyle(BrandColor.faint)
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                    }
                    ForEach(paragraphs) { p in
                        Text(p.text)
                            .font(BrandFont.serif(13))
                            .foregroundStyle(BrandColor.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(p.changed ? tint.opacity(0.16) : Color.clear)
                            )
                            .overlay(alignment: .leading) {
                                if p.changed {
                                    Rectangle().fill(tint).frame(width: 2.5)
                                }
                            }
                            // „Geändert" wird sonst NUR über Farbe/Balken
                            // transportiert — für VoiceOver explizit ansagen.
                            .accessibilityLabel(p.changed
                                                ? t("conflict.a11y.changed", ["text": p.text])
                                                : p.text)
                    }
                }
                .padding(12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Fuß (Aktionen)

    private var footer: some View {
        HStack {
            Button(t("general.cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer()
            if resolving { ProgressView().controlSize(.small) }
            if let goneParagraphs {
                goneActions(goneParagraphs)
            } else {
                compareActions
            }
        }
        .padding(16)
    }

    /// Der Abschnitt existiert am Server nicht mehr: retten, kopieren, verwerfen.
    @ViewBuilder
    private func goneActions(_ paragraphs: [DiffParagraph]) -> some View {
        if let goneError {
            Text(goneError)
                .font(BrandFont.sans(11))
                .foregroundStyle(BrandColor.error)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        Button(t("conflict.gone.discard")) { confirmingDiscard = true }
            .disabled(resolving)
        Button(copied ? t("conflict.gone.copied") : t("conflict.gone.copy")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(paragraphs.map(\.text).joined(separator: "\n\n"),
                                           forType: .string)
            copied = true
        }
        .disabled(resolving)
        Button(t("conflict.gone.recreate")) { recreateGone() }
            .keyboardShortcut(.defaultAction)
            .disabled(resolving)
    }

    @ViewBuilder
    private var compareActions: some View {
        // Ohne geladenen Vergleich wüsste niemand, welche Absätze „Server
        // übernehmen" ersetzt — dann bleibt nur der eigene Stand (der
        // nichts Lokales verwirft) oder Abbrechen.
        if let resolveError {
            Text(resolveError)
                .font(BrandFont.sans(11))
                .foregroundStyle(BrandColor.error)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        } else if state == .failed {
            Text(t("conflict.keepServerNeedsCompare"))
                .font(BrandFont.sans(11))
                .foregroundStyle(BrandColor.muted)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        Button(t("conflict.keepServer")) { resolve(keepLocal: false) }
            .disabled(resolving || state == .loading || state == .failed)
        Button(t("conflict.keepLocal")) { resolve(keepLocal: true) }
            .keyboardShortcut(.defaultAction)
            .disabled(resolving || state == .loading)
    }

    // MARK: - Laden / Auflösen

    private func load() async {
        switch await sync.conflictContents(pageId: conflict.pageId) {
        case .failed:
            state = .failed
        case let .serverGone(localHtml):
            let paras = ConflictText.paragraphs(fromHTML: localHtml)
            // Gegen sich selbst verglichen → nichts als „geändert" markiert.
            state = .serverGone(local: ConflictDiff.compare(local: paras, server: paras).local)
        case let .contents(c):
            let localParas = ConflictText.paragraphs(fromHTML: c.localHtml)
            let serverParas = ConflictText.paragraphs(fromHTML: c.serverHtml)
            let diff = ConflictDiff.compare(local: localParas, server: serverParas)
            state = .loaded(local: diff.local, server: diff.server)
        }
    }

    private func recreateGone() {
        resolving = true
        goneError = nil
        Task {
            defer { resolving = false }
            do {
                guard let newId = try await sync.recreateGonePage(
                    pageId: conflict.pageId, fallbackBookId: library.activeBookId,
                    beforeRemoval: { library.discardLateSaves(forDeletedPage: $0) }) else {
                    goneError = t("pageadmin.error.create")
                    return
                }
                await library.refreshPages()
                library.leaveDeletedPage(conflict.pageId, openInstead: newId)
                dismiss()
            } catch {
                library.acceptSaves(forPage: conflict.pageId)
                goneError = PageAdminController.message(for: error, fallbackKey: "pageadmin.error.create")
            }
        }
    }

    private func discardGone() {
        resolving = true
        goneError = nil
        Task {
            defer { resolving = false }
            do {
                library.discardLateSaves(forDeletedPage: conflict.pageId)
                try await sync.discardGonePage(pageId: conflict.pageId)
                await library.refreshPages()
                library.leaveDeletedPage(conflict.pageId, openInstead: nil)
                dismiss()
            } catch {
                library.acceptSaves(forPage: conflict.pageId)
                goneError = t("conflict.gone.discardFailed")
            }
        }
    }

    private func resolve(keepLocal: Bool) {
        resolving = true
        resolveError = nil
        Task {
            defer { resolving = false }
            if await sync.resolveConflict(pageId: conflict.pageId, keepLocal: keepLocal) {
                dismiss()
                return
            }
            // Nicht aufgelöst: offen bleiben und den Grund zeigen. Neu geladen
            // zeigt das Sheet den jetzigen Stand — auch „am Server gelöscht".
            let reason = sync.lastError
            await load()
            resolveError = goneParagraphs == nil ? reason : nil
        }
    }
}
