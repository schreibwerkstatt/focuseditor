//
//  CoreRulesTests.swift
//  schreibwerkstatt-focuseditorTests
//
//  Reine Regeln ohne Netz, Datenbank und Oberfläche: Klartext aus HTML,
//  Tagesschlüssel, Wartezeiten, Tor und Fehlertexte. Swift Testing statt XCTest;
//  neue Tests ohne `MockURLProtocol` gehören in diesen Stil. Dessen `handler` ist
//  global, und Suiten laufen hier parallel.
//

import Foundation
import Testing

@MainActor
struct CoreRulesTests {

    // MARK: HTML → Text

    @Test(arguments: [
        ("<p>Tom &amp; Jerry</p>", "Tom & Jerry"),
        ("<p></p><h1>  Erstes\n Kapitel </h1><p>Text</p>", "Erstes Kapitel"),
        ("<p>a&nbsp;b &#8222;c&#x201c;</p>", "a b „c“"),
        ("<p>R&D und AT&T; mehr</p>", "R&D und AT&T; mehr"),
    ])
    func titleReadsEntitiesAndSpaces(html: String, title: String) {
        #expect(PageTitle.derive(from: html) == title)
    }

    @Test func emptyHtmlHasNoTitle() {
        #expect(PageTitle.derive(from: "<p><br></p>") == nil)
    }

    @Test func blocksSeparateButInlineTagsDoNot() {
        #expect(HTMLText.lines(from: "<p>ein<b>s</b></p><hr><p>zwei</p>", markingRules: true)
                == ["eins", HTMLText.ruleMarker, "zwei"])
        #expect(PageText.plain(html: "<p>a</p><p>b</p>", pageName: "Name") == "Name\na\nb")
    }

    // MARK: Tagesschlüssel

    @Test func dayKeyIsTheLocalGregorianDay() throws {
        let parts = DateComponents(calendar: Calendar(identifier: .gregorian),
                                   year: 2026, month: 3, day: 7, hour: 23, minute: 59)
        let late = try #require(parts.date)
        #expect(DayKey.string(for: late) == "2026-03-07")
        #expect(DayKey.string(for: late.addingTimeInterval(120)) == "2026-03-08")
    }

    // MARK: Abgelehnte Pushs

    @Test func rejectionWaitsLongerAndStaysCapped() {
        let now = Date(timeIntervalSince1970: 0)
        var entry: RejectedPush?
        var delays: [Double] = []
        for _ in 0..<7 {
            entry = .next(after: entry, queuedAt: 1, now: now)
            delays.append(entry!.retryAt.timeIntervalSince(now))
        }
        #expect(delays == [30, 60, 120, 240, 480, 600, 600])
        #expect(RejectedPush.next(after: entry, queuedAt: 2, now: now).attempts == 1, "neuer Text → sofort neu")
    }

    // MARK: Tor

    @Test func gateAdmitsOneAtATimeInOrder() async {
        let gate = SerialGate()
        var log: [String] = []
        await gate.acquire()
        let waiting = (1...3).map { n in
            Task {
                await gate.acquire()
                log.append("an \(n)")
                await Task.yield()
                log.append("ab \(n)")
                gate.release()
            }
        }
        for _ in 0..<5 { await Task.yield() }
        #expect(log.isEmpty && gate.isBusy)
        gate.release()
        for task in waiting { await task.value }
        #expect(log == ["an 1", "ab 1", "an 2", "ab 2", "an 3", "ab 3"])
        #expect(!gate.isBusy)
    }

    // MARK: Fehlertexte

    @Test func errorTextsFollowTheAction() {
        func text(_ error: Error) -> String {
            error.userMessage(offline: "offline", forbidden: "verboten", notFound: "weg",
                              locked: "gesperrt", otherwise: "sonst")
        }
        func server(_ status: Int) -> AuthError { .server(status: status, code: nil, body: nil) }
        #expect(text(AuthError.network(URLError(.notConnectedToInternet))) == "offline")
        #expect([403, 404, 423, 500].map { text(server($0)) } == ["verboten", "weg", "gesperrt", "sonst"])
        #expect(text(AuthError.unauthorized) == AuthError.unauthorized.userMessage)
        #expect(server(403).userMessage(otherwise: "sonst") == "sonst")
    }
}
