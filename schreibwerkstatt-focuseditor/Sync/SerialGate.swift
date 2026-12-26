//
//  SerialGate.swift
//  schreibwerkstatt-focuseditor
//
//  Einlass für einen nach dem anderen, in Reihenfolge der Anfragen. Der Sync
//  fährt Durchläufe und manuelle Konflikt-Aktionen hindurch: beide lesen den
//  Stand, warten auf den Server und schreiben zurück — überlappend zerstörten
//  sie sich gegenseitig die Basis.
//

import Foundation

@MainActor
final class SerialGate {
    private(set) var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard isBusy else { isBusy = true; return }
        // `release()` übergibt direkt an den Vordersten; `isBusy` bleibt dabei
        // gesetzt, damit sich niemand dazwischendrängt.
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            isBusy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
