// BUG-2026-1208-0060 (Swift): after the transport drops the client holds ONE
// live connection, its subscriptions come back, and a manual disconnect stays
// down. Runs against a real service when OS_KEY and MANAGER (the manager URL)
// are set; skipped otherwise.

import XCTest
@testable import OddSockets

@MainActor
final class ReconnectTests: XCTestCase {

    private func until(_ seconds: Double, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return done()
    }

    func testReconnectAfterDrop() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let key = env["OS_KEY"], let manager = env["MANAGER"] else {
            throw XCTSkip("set OS_KEY and MANAGER")
        }
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000), radix: 36)
        let ch = "os-qa-regression-swift-drop-\(run)"
        let a = try OddSocketsClient(config: OddSocketsConfig(apiKey: key, managerUrl: manager, userId: "sa\(run)", autoConnect: false))
        let b = try OddSocketsClient(config: OddSocketsConfig(apiKey: key, managerUrl: manager, userId: "sb\(run)", autoConnect: false))
        try await a.connect()
        try await b.connect()

        var got = 0
        try await a.channel(ch).subscribe(handler: { (_: Message) in got += 1 })
        try await b.channel(ch).subscribe(handler: { (_: Message) in })
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        // The transport drops under A.
        a.debugDropTransport()
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let back = await until(30) { a.debugLiveConnectionCount >= 1 && a.isConnected }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let live = a.debugLiveConnectionCount
        got = 0
        _ = try await b.channel(ch).publish(text: "after-drop")
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let copies = got
        print("RESULT drop: back=\(back) live=\(live) copies=\(copies)")

        // A manual disconnect stays down.
        await a.disconnect()
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        let liveAfterManual = a.debugLiveConnectionCount
        print("RESULT manual: state=\(a.connectionState) live=\(liveAfterManual)")
        await b.disconnect()

        XCTAssertTrue(back, "reconnects after a drop")
        XCTAssertEqual(live, 1, "one live connection after a drop")
        XCTAssertEqual(copies, 1, "one copy after the reconnect (subscription came back)")
        XCTAssertEqual(a.connectionState, .disconnected, "manual disconnect stays down")
        XCTAssertEqual(liveAfterManual, 0, "no live connection after a manual disconnect")
    }
}
