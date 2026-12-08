import XCTest
@testable import OddSockets

final class OddSocketsTests: XCTestCase {
    func testConfigValidationRejectsEmptyApiKey() {
        let config = OddSocketsConfig(apiKey: "")
        XCTAssertThrowsError(try config.validate())
    }

    func testConfigValidationAcceptsApiKey() {
        let config = OddSocketsConfig(apiKey: "ak_test_key")
        XCTAssertNoThrow(try config.validate())
    }

    func testConfiguredManagerUrlIsUsedVerbatim() throws {
        let discovery = try ManagerDiscovery(configuredUrl: "https://example.invalid/custom")
        XCTAssertEqual(discovery.discoverManagerUrl(), "https://example.invalid/custom")
        XCTAssertNotEqual(discovery.discoverManagerUrl(), ManagerDiscovery.defaultManagerUrl)
    }

    func testTrailingSlashesAreStripped() throws {
        let discovery = try ManagerDiscovery(configuredUrl: "https://example.invalid/custom//")
        XCTAssertEqual(discovery.discoverManagerUrl(), "https://example.invalid/custom")
    }

    func testInvalidManagerUrlIsRejected() {
        XCTAssertThrowsError(try ManagerDiscovery(configuredUrl: "not-a-url")) { error in
            guard case OddSocketsError.invalidConfiguration(let message) = error else {
                return XCTFail("Expected invalidConfiguration, got \(error)")
            }
            XCTAssertEqual(message, "Invalid managerUrl: not-a-url")
        }
    }

    func testNonHttpManagerUrlIsRejected() {
        XCTAssertThrowsError(try ManagerDiscovery(configuredUrl: "ftp://example.invalid"))
        XCTAssertThrowsError(try ManagerDiscovery(configuredUrl: "/api/cluster"))
    }

    func testConfigRejectsInvalidManagerUrlInsteadOfDefaultingToProduction() {
        let config = OddSocketsConfig(apiKey: "ak_test_key", managerUrl: "not-a-url")
        XCTAssertThrowsError(try config.validate())
    }

    func testConfiguredManagerUrlSurvivesTheBuilder() throws {
        let config = try OddSocketsConfigBuilder
            .with(apiKey: "ak_test_key")
            .managerUrl("https://example.invalid/custom")
            .build()
        XCTAssertEqual(config.managerUrl, "https://example.invalid/custom")
    }

    func testDefaultAppliesOnlyWhenNothingIsConfigured() {
        // The environment variable is process-global, so only assert the
        // built-in default when the ambient environment has not set it.
        let environmentValue = ProcessInfo.processInfo
            .environment[ManagerDiscovery.environmentVariableName]
        guard environmentValue == nil else { return }

        let config = OddSocketsConfig(apiKey: "ak_test_key")
        XCTAssertEqual(config.managerUrl, ManagerDiscovery.defaultManagerUrl)
    }
}

// MARK: - Token refresh retry (FEAT-2026-1004-0110)

extension OddSocketsTests {
    private final class Box {
        var attempts = 0
    }

    /// A refresh failure must retry at the provider's TokenRetryAfterError
    /// hint (not abandon the loop), and the retry must mint successfully.
    @MainActor
    func testTokenRefreshRetriesHonoringRetryAfterHint() async throws {
        let box = Box()
        let config = OddSocketsConfig(apiKey: "", autoConnect: false, tokenProvider: {
            box.attempts += 1
            if box.attempts == 1 {
                throw TokenRetryAfterError(message: "429 from mint", retryAfterSeconds: 1)
            }
            return OddSocketsToken(token: "t-second", exp: Int(Date().timeIntervalSince1970) + 600)
        })
        let client = try OddSocketsClient(config: config)

        // Expiry inside the lead window => the loop attempts a refresh at once.
        client.tokenExpiresAtMs = Int(Date().timeIntervalSince1970 * 1000) + 110_000
        client.scheduleTokenRefresh()

        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(box.attempts, 1, "first attempt should have fired and failed")
        XCTAssertNil(client.currentToken)

        // Past the 1s hint: the retry must have happened and succeeded.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(box.attempts, 2, "retry honoring the 1s hint should have fired")
        XCTAssertEqual(client.currentToken, "t-second")

        client.tokenRefreshTask?.cancel()
    }

    /// Outside the worker's 90s stale-while-refresh grace window the loop
    /// must give up (no hot retry) until the next reconnect re-resolves.
    @MainActor
    func testTokenRefreshGivesUpPastGraceWindow() async throws {
        let box = Box()
        let config = OddSocketsConfig(apiKey: "", autoConnect: false, tokenProvider: {
            box.attempts += 1
            throw OddSocketsError.authenticationError("mint down")
        })
        let client = try OddSocketsClient(config: config)

        client.tokenExpiresAtMs = Int(Date().timeIntervalSince1970 * 1000) - 200_000
        client.scheduleTokenRefresh()

        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(box.attempts, 1, "no retry should be armed past the grace window")
        XCTAssertNil(client.currentToken)

        client.tokenRefreshTask?.cancel()
    }
}
