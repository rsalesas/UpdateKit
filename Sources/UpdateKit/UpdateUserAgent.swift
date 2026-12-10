import Foundation

/// What the updater's requests say about the app that sends them: the `User-Agent` of
/// the manifest check and of the archive download.
///
/// For anyone who wants to know how many copies of their app are in use without
/// knowing whose they are. A download host's own request log (a CDN's analytics, an
/// object store's access log) already counts requests by `User-Agent`, so a version in
/// it is a count of installs per version with nothing added to the app or the server.
///
/// The default, ``system``, sends nothing of UpdateKit's: `URLSession` writes its usual
/// header. Everything else is the app's choice, made in its `UpdaterConfiguration`.
/// No option sends an identifier, and none is stored: see ``Period`` for how installs
/// are counted without one.
public struct UpdateUserAgent: Sendable {
    /// Which of the updater's two requests is being made.
    public enum Purpose: String, Sendable {
        /// Fetching the manifest.
        case check
        /// Fetching the archive to install.
        case download
    }

    /// A span of time an install is counted once in.
    ///
    /// A check is marked with each period it is the first check of, judged against the
    /// app's last successful check, in UTC (a server's log is cut by UTC days). Counting
    /// the checks marked `month` in a month's log gives the installs active that month;
    /// `week` and `day` likewise. Nothing identifies an install, so nothing links one
    /// check to another: the mark only says "not counted yet in this period".
    public enum Period: String, CaseIterable, Sendable {
        case day, week, month
    }

    /// What a header may be built from.
    public struct Request: Sendable {
        public var appName: String
        /// The running copy's marketing version, e.g. "1.4.2".
        public var version: String
        /// The running copy's build number (`CFBundleVersion`), when it has one.
        public var build: String?
        /// The Mac's system version, e.g. "15.5.0".
        public var systemVersion: String
        public var purpose: Purpose
        /// The periods this is the first check of. Always empty for a download, and
        /// empty unless the configuration asked for marks.
        public var firstCheckOf: Set<Period>

        public init(appName: String, version: String, build: String?, systemVersion: String,
                    purpose: Purpose, firstCheckOf: Set<Period> = []) {
            self.appName = appName
            self.version = version
            self.build = build
            self.systemVersion = systemVersion
            self.purpose = purpose
            self.firstCheckOf = firstCheckOf
        }
    }

    /// Whether checks are marked with the periods they are the first of.
    public let marksFirstChecks: Bool
    /// The header's value, or nil to leave `URLSession`'s own.
    public let value: @Sendable (Request) -> String?

    /// `URLSession`'s own header: the bundle name, its build, CFNetwork and Darwin
    /// versions. UpdateKit adds nothing. The default.
    public static let system = UpdateUserAgent(marksFirstChecks: false) { _ in nil }

    /// The app's name and version in the form ``standard(_:)`` writes.
    ///
    /// - Parameter firstCheckMarks: also mark each check with the periods it is the
    ///   first of (``Period``). Off unless asked for: it is what turns a request count
    ///   into a count of active installs, and an app should say so where it describes
    ///   what it sends.
    public static func app(firstCheckMarks: Bool = false) -> UpdateUserAgent {
        UpdateUserAgent(marksFirstChecks: firstCheckMarks) { standard($0) }
    }

    /// A header of the app's own making. Return nil to leave `URLSession`'s.
    public static func custom(firstCheckMarks: Bool = false,
                              _ value: @escaping @Sendable (Request) -> String?) -> UpdateUserAgent {
        UpdateUserAgent(marksFirstChecks: firstCheckMarks, value: value)
    }

    private init(marksFirstChecks: Bool, value: @escaping @Sendable (Request) -> String?) {
        self.marksFirstChecks = marksFirstChecks
        self.value = value
    }

    /// `Example/1.4.2 (build 87; macOS 15.5.0) UpdateKit (check; first day week month)`.
    ///
    /// Product tokens and comments as RFC 9110 writes them, so a log parser that knows
    /// `User-Agent` reads it. The first product is the app and its version; the comment
    /// after `UpdateKit` holds the purpose and, when there are any, the periods this
    /// check is the first of, always in the order day, week, month.
    public static func standard(_ request: Request) -> String {
        var details: [String] = []
        if let build = request.build, !build.isEmpty { details.append("build \(comment(build))") }
        details.append("macOS \(comment(request.systemVersion))")

        var updater = [request.purpose.rawValue]
        let marks = Period.allCases.filter(request.firstCheckOf.contains).map(\.rawValue)
        if !marks.isEmpty { updater.append("first " + marks.joined(separator: " ")) }

        return "\(token(request.appName))/\(token(request.version)) (\(details.joined(separator: "; "))) "
            + "UpdateKit (\(updater.joined(separator: "; ")))"
    }

    /// The periods a check at `now` is the first of, given the last successful check.
    /// All of them when there has been none.
    public static func firstCheckPeriods(since last: Date?, now: Date) -> Set<Period> {
        guard let last else { return Set(Period.allCases) }
        // ISO 8601 weeks, so the week does not depend on the user's region, and UTC, so
        // the app's days are the days a server's log is cut into.
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var periods: Set<Period> = []
        if !calendar.isDate(last, equalTo: now, toGranularity: .day) { periods.insert(.day) }
        if !calendar.isDate(last, equalTo: now, toGranularity: .weekOfYear) { periods.insert(.week) }
        if !calendar.isDate(last, equalTo: now, toGranularity: .month) { periods.insert(.month) }
        return periods
    }

    /// A product token: an app called "My App" is `My-App`, since a space ends a token.
    static func token(_ string: String) -> String {
        let allowed = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~").union(.alphanumerics)
        let cleaned = String(string.unicodeScalars.map { scalar in
            scalar.isASCII && allowed.contains(scalar) ? Character(scalar) : "-"
        })
        return cleaned.isEmpty ? "-" : cleaned
    }

    /// Text inside a comment: no parentheses or separators of its own, ASCII only.
    static func comment(_ string: String) -> String {
        String(string.unicodeScalars.map { scalar in
            scalar.isASCII && scalar.value >= 0x20 && scalar.value < 0x7F && !"();\\".unicodeScalars.contains(scalar)
                ? Character(scalar) : "-"
        })
    }
}

extension UpdaterConfiguration {
    /// The `User-Agent` for one of the updater's requests, or nil for `URLSession`'s own.
    ///
    /// For an app that supplies its own `fetch` and wants the same header on it. The
    /// first-check marks are judged against the stored last successful check, which the
    /// checker updates only when a check succeeds: a check that failed is sent again
    /// with the same marks.
    public func userAgentValue(for purpose: UpdateUserAgent.Purpose,
                               version: String = Bundle.main.shortVersionString,
                               build: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                               systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                               now: Date = Date()) -> String? {
        var marks: Set<UpdateUserAgent.Period> = []
        if purpose == .check, userAgent.marksFirstChecks {
            let stored = defaults.double(forKey: lastCheckKey)
            marks = UpdateUserAgent.firstCheckPeriods(
                since: stored > 0 ? Date(timeIntervalSince1970: stored) : nil, now: now)
        }
        let system = "\(systemVersion.majorVersion).\(systemVersion.minorVersion).\(systemVersion.patchVersion)"
        return userAgent.value(.init(appName: appName, version: version, build: build,
                                     systemVersion: system, purpose: purpose, firstCheckOf: marks))
    }
}
