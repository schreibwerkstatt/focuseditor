//
//  ResumeOnce.swift
//  schreibwerkstatt-focuseditor
//
//  Erfüllt eine Continuation genau einmal. Nötig, wo eine Antwort und eine Frist
//  um die Wette laufen: ein zweites Resume wäre ein Absturz.
//

import Foundation

@MainActor
final class ResumeOnce<Value, Failure: Error> {
    private var continuation: CheckedContinuation<Value, Failure>?

    init(_ continuation: CheckedContinuation<Value, Failure>) {
        self.continuation = continuation
    }

    func resume(with result: sending Result<Value, Failure>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }
}

extension ResumeOnce where Value == Void {
    func resume() { resume(with: .success(())) }
}
