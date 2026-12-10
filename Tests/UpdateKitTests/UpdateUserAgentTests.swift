import Testing
import Foundation
@testable import UpdateKit

@Suite("the updater's User-Agent")
struct UpdateUserAgentTests {
    private func configuration(_ userAgent: UpdateUserAgent = .system, appName: String = "Example") -> UpdaterConfiguration {
        UpdaterConfiguration(appName: appName, bundleIdentifier: "app.example",
                             teamIdentifier: "ABCDE12345",
                             manifestURL: URL(string: "https://dl.example.app/latest/appcast.json")!,
                             defaults: UserDefaults(suiteName: "test-\(UUID().uuidString)")!,
                             userAgent: userAgent)
    }

    private let system = OperatingSystemVersion(majorVersion: 15, minorVersion: 5, patchVersion: 0)

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private func value(_ configuration: UpdaterConfiguration, _ purpose: UpdateUserAgent.Purpose,
                       now: String = "2026-03-10T12:00:00Z") -> String? {
        configuration.userAgentValue(for: purpose, version: "1.4.2", build: "87",
                                     systemVersion: system, now: date(now))
    }

    /// The default must change nothing: an app that never asked sends URLSession's header.
    @Test("the default leaves URLSession's own header")
    func defaultSendsNothing() {
        #expect(value(configuration(), .check) == nil)
        #expect(value(configuration(), .download) == nil)
        #expect(UpdateChecker.checkRequest(URL(string: "https://dl.example.app/a.json")!, userAgent: nil)
            .value(forHTTPHeaderField: "User-Agent") == nil)
    }

    @Test("the standard form names the app, its version and the purpose")
    func standardForm() {
        #expect(value(configuration(.app()), .check)
            == "Example/1.4.2 (build 87; macOS 15.5.0) UpdateKit (check)")
        #expect(value(configuration(.app()), .download)
            == "Example/1.4.2 (build 87; macOS 15.5.0) UpdateKit (download)")
    }

    /// Marks are a separate choice from sending the version.
    @Test("no marks unless asked for")
    func marksAreOptIn() {
        #expect(value(configuration(.app()), .check)?.contains("first") == false)
    }

    @Test("an install's first check is the first of every period")
    func firstEverCheck() {
        #expect(value(configuration(.app(firstCheckMarks: true)), .check)
            == "Example/1.4.2 (build 87; macOS 15.5.0) UpdateKit (check; first day week month)")
    }

    /// 2026-03-10 is a Tuesday. Periods are UTC days, ISO weeks (Monday first) and months.
    @Test("a check is marked with the periods it is the first of", arguments: [
        ("2026-03-10T00:00:00Z", "2026-03-10T23:59:59Z", [UpdateUserAgent.Period]()),
        ("2026-03-10T23:59:59Z", "2026-03-11T00:00:00Z", [.day]),
        ("2026-03-15T12:00:00Z", "2026-03-16T12:00:00Z", [.day, .week]),          // Sunday → Monday
        ("2026-03-31T12:00:00Z", "2026-04-01T12:00:00Z", [.day, .month]),          // Tuesday → Wednesday
        ("2026-02-28T12:00:00Z", "2026-03-02T12:00:00Z", [.day, .week, .month]),   // Saturday → Monday
        ("2025-12-31T12:00:00Z", "2026-01-01T12:00:00Z", [.day, .month]),          // same ISO week
    ])
    func periods(last: String, now: String, expected: [UpdateUserAgent.Period]) {
        #expect(UpdateUserAgent.firstCheckPeriods(since: date(last), now: date(now)) == Set(expected))
    }

    /// A day is the server's day, not the user's: two checks in one UTC day are one day
    /// wherever the Mac is.
    @Test("periods do not follow the Mac's time zone")
    func periodsAreUTC() {
        let earlier = date("2026-03-10T01:00:00Z"), later = date("2026-03-10T22:00:00Z")
        #expect(UpdateUserAgent.firstCheckPeriods(since: earlier, now: later).isEmpty)
    }

    @Test("marks are judged against the last successful check")
    func marksFollowLastCheck() {
        let config = configuration(.app(firstCheckMarks: true))
        config.defaults.set(date("2026-03-09T12:00:00Z").timeIntervalSince1970, forKey: config.lastCheckKey)
        #expect(value(config, .check) == "Example/1.4.2 (build 87; macOS 15.5.0) UpdateKit (check; first day)")
        config.defaults.set(date("2026-03-10T08:00:00Z").timeIntervalSince1970, forKey: config.lastCheckKey)
        #expect(value(config, .check) == "Example/1.4.2 (build 87; macOS 15.5.0) UpdateKit (check)")
    }

    /// A download is not a check: marking it would count an install twice.
    @Test("a download never carries marks")
    func downloadHasNoMarks() {
        #expect(value(configuration(.app(firstCheckMarks: true)), .download)
            == "Example/1.4.2 (build 87; macOS 15.5.0) UpdateKit (download)")
    }

    /// A space ends a product token and a parenthesis ends a comment, so a name or build
    /// with either would make a header no parser reads the same way.
    @Test("names and builds that are not tokens are made into ones")
    func cleansTokens() {
        let config = configuration(.app(), appName: "My App (Beta) é")
        let got = config.userAgentValue(for: .check, version: "1.0", build: "12 (a);b",
                                        systemVersion: system, now: date("2026-03-10T12:00:00Z"))
        #expect(got == "My-App--Beta---/1.0 (build 12 -a--b; macOS 15.5.0) UpdateKit (check)")
    }

    @Test("an app can write its own header, or decline to")
    func custom() {
        let own = configuration(.custom(firstCheckMarks: true) { request in
            request.purpose == .check ? "x/\(request.version) \(request.firstCheckOf.count)" : nil
        })
        #expect(value(own, .check) == "x/1.4.2 3")
        #expect(value(own, .download) == nil)
    }

    @Test("the check's request carries the header")
    func requestCarriesHeader() {
        let request = UpdateChecker.checkRequest(URL(string: "https://dl.example.app/a.json")!,
                                                 userAgent: "Example/1.4.2")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Example/1.4.2")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    /// The marks are worked out before the check, and `lastCheck` moves only when it
    /// succeeds — so a check that failed is sent again as the first of its periods.
    @MainActor
    @Test("a failed check does not use up its marks")
    func failedCheckKeepsMarks() async {
        let config = configuration(.app(firstCheckMarks: true))
        struct Offline: Error {}
        let checker = UpdateChecker(configuration: config, fetch: { _ in throw Offline() }, currentVersion: "1.4.2")
        await checker.check(now: date("2026-03-10T12:00:00Z"))
        #expect(checker.lastCheck == nil)
        #expect(value(config, .check)?.hasSuffix("(check; first day week month)") == true)
    }
}
