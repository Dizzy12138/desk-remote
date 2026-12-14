@testable import DeskCore
import Foundation
import Testing

@Test func serverEventsAreDeliveredOnBlankLinesOnly() throws {
    for separator in ["\n", "\r\n", "\r"] {
        let lines = ["\u{feff}: credit", "event: session", "data: 首行", "data: 次行", "",
                     ": ping", "", "event: ended", "data: {\"status\":409}", "",
                     "event:", "data", "", "data: partial"]
        var parser = DeskEventParser()
        let events = try lines.joined(separator: separator).utf8.compactMap { try parser.consume($0) }
        #expect(events.map(\.name) == ["session", "ended", "message"])
        #expect(events.map(\.data) == ["首行\n次行", "{\"status\":409}", ""])
    }
}

@Test func serverEventsHaveBoundedLinesAndPayloads() throws {
    var line = DeskEventParser()
    for _ in 0..<1_048_576 { _ = try line.consume(65) }
    #expect(throws: DeskError.self) { try line.consume(65) }
    var data = DeskEventParser()
    let item = "data:" + String(repeating: "a", count: 65_536) + "\n"
    #expect(throws: DeskError.self) {
        for _ in 0..<16 {
            for byte in item.utf8 { _ = try data.consume(byte) }
        }
    }
}
