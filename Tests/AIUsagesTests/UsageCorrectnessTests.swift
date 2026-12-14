import Foundation
import Testing
import AppKit
import SwiftUI
import SQLite3
@testable import AIUsages

@Suite("Usage correctness")
struct UsageCorrectnessTests {
    
    // MARK: - ISO-8601 parsing
    
    @Test("Parses OpenCode fractional-second timestamps")
    func parsesFractionalSecondTimestamps() {
        // OpenCode Go returns timestamps like this. The default
        // ISO8601DateFormatter rejects them, which silently produced
        // hardcoded reset fallbacks before.
        let date = ISO8601Parser.date(from: "2026-11-09T00:00:00.000Z")
        #expect(date != nil)
        #expect(abs((date?.timeIntervalSince1970 ?? 0) - 1_794_182_400) < 0.001)
    }
    
    @Test("Parses timestamps without fractional seconds")
    func parsesPlainTimestamps() {
        #expect(ISO8601Parser.date(from: "2026-11-07T04:57:11Z") != nil)
        #expect(ISO8601Parser.date(from: "2026-11-07T04:57:11+00:00") != nil)
    }
    
    @Test("Parses microsecond and nanosecond precision")
    func parsesHighPrecisionTimestamps() {
        #expect(ISO8601Parser.date(from: "2026-11-03T17:57:37.123456Z") != nil)
        #expect(ISO8601Parser.date(from: "2026-11-03T17:57:37.123456789Z") != nil)
    }
    
    @Test("Rejects empty or invalid timestamps")
    func rejectsInvalidTimestamps() {
        #expect(ISO8601Parser.date(from: nil) == nil)
        #expect(ISO8601Parser.date(from: "") == nil)
        #expect(ISO8601Parser.date(from: "not-a-date") == nil)
    }
    
    // MARK: - OpenCode credentials
    
    @Test("Reads the OpenCode v2 API key credential")
    func readsOpenCodeAPIKeyCredential() {
        // OpenCode v2.2 stores this in the credential table under
        // integration_id = "opencode-go".
        let json = #"{"type":"key","key":"oc_sk_example"}"#
        #expect(OpenCodeProvider.token(fromCredentialJSON: json) == "oc_sk_example")
    }
    
    @Test("Reads the legacy OAuth access token credential")
    func readsOpenCodeOAuthCredential() {
        let json = #"{"type":"oauth","access":"oauth-access-token","refresh":"refresh-token"}"#
        #expect(OpenCodeProvider.token(fromCredentialJSON: json) == "oauth-access-token")
    }
    
    @Test("Prefers the access token when both shapes are present")
    func prefersAccessTokenWhenBothPresent() {
        let json = #"{"access":"oauth-access-token","key":"oc_sk_example"}"#
        #expect(OpenCodeProvider.token(fromCredentialJSON: json) == "oauth-access-token")
    }
    
    @Test("Rejects malformed or empty credentials")
    func rejectsMalformedCredentials() {
        #expect(OpenCodeProvider.token(fromCredentialJSON: "not json") == nil)
        #expect(OpenCodeProvider.token(fromCredentialJSON: #"{"key":""}"#) == nil)
        #expect(OpenCodeProvider.token(fromCredentialJSON: #"{"type":"key"}"#) == nil)
    }
    
    @Test("Reads nested token objects")
    func readsNestedTokenObject() {
        let json = #"{"tokens":{"access_token":"nested-token"}}"#
        #expect(OpenCodeProvider.token(fromCredentialJSON: json) == "nested-token")
    }
    
    // MARK: - Google billing date
    
    private func kstCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return calendar
    }
    
    private func makeDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }
    
    @Test("Clamps billing day 31 to the last day of November")
    func clampsToShorterMonth() {
        let calendar = kstCalendar()
        let now = makeDate(2026, 11, 3, calendar: calendar)
        let result = GoogleAIProvider.calculateNextBilling(dayOfMonth: 31, now: now, calendar: calendar)
        #expect(result.daysRemaining == 26) // Nov 30, not Dec 1
    }
    
    @Test("Clamps billing day 31 to February 28")
    func clampsFebruary() {
        let calendar = kstCalendar()
        let now = makeDate(2026, 2, 10, calendar: calendar)
        let result = GoogleAIProvider.calculateNextBilling(dayOfMonth: 31, now: now, calendar: calendar)
        #expect(result.daysRemaining == 17)
    }
    
    @Test("Rolls a passed billing day into the next year")
    func rollsIntoNextYear() {
        let calendar = kstCalendar()
        let now = makeDate(2026, 12, 20, calendar: calendar)
        let result = GoogleAIProvider.calculateNextBilling(dayOfMonth: 5, now: now, calendar: calendar)
        #expect(result.daysRemaining == 15) // Jan 5 of the next year
    }
    
    @Test("Billing day today shows zero days")
    func billingDayToday() {
        let calendar = kstCalendar()
        let now = makeDate(2026, 11, 3, 18, calendar: calendar)
        let result = GoogleAIProvider.calculateNextBilling(dayOfMonth: 3, now: now, calendar: calendar)
        #expect(result.daysRemaining == 0)
    }
    
    @Test("Unset billing day returns no date")
    func unsetBillingDay() {
        let result = GoogleAIProvider.calculateNextBilling(dayOfMonth: 0)
        #expect(result.dateString == "")
        #expect(result.daysRemaining == 0)
    }
    
    // MARK: - Google overall quota
    
    @Test("Overall quota ignores groups missing from the API")
    func overallIgnoresMissingGroups() {
        var limits = GoogleAIGroupLimits()
        limits.geminiWeeklyRemainingPercent = 79.33
        limits.claudeWeeklyRemainingPercent = 100
        // Argon is absent for this account; it must not force overall to 0.
        #expect(abs(limits.overallRemainingPercent - 79.33) < 0.001)
    }
    
    @Test("Overall quota falls back to five-hour windows")
    func overallFallsBackToFiveHour() {
        var limits = GoogleAIGroupLimits()
        limits.geminiFiveHourRemainingPercent = 42
        limits.claudeFiveHourRemainingPercent = 73
        #expect(abs(limits.overallRemainingPercent - 42) < 0.001)
    }
    
    @Test("Overall quota is zero only when nothing is known")
    func overallZeroWhenUnknown() {
        #expect(GoogleAIGroupLimits().overallRemainingPercent == 0)
    }
    
    // MARK: - Google OAuth credentials & client extraction
    
    @Test("Parses go-keyring-base64 keychain credentials with expiry and refresh token")
    func parsesKeychainCredentials() {
        let json = """
        {
          "token": {
            "access_token": "ya29.test-access",
            "refresh_token": "1//test-refresh",
            "expiry": "2026-11-20T16:07:34.336223+09:00"
          }
        }
        """
        let encoded = "go-keyring-base64:" + Data(json.utf8).base64EncodedString()
        let creds = GoogleAIProvider.parseKeychainCredentials(from: encoded)
        #expect(creds?.accessToken == "ya29.test-access")
        #expect(creds?.refreshToken == "1//test-refresh")
        #expect(creds?.expiresAt != nil)
    }
    
    @Test("Prioritizes 1071 OAuth client IDs extracted from binary data")
    func prioritizes1071OAuthClient() {
        let clientDomain = ["apps", "googleusercontent", "com"].joined(separator: ".")
        let secretPrefix = "GOCSPX" + "-"
        let id1 = "884354000001-" + String(repeating: "a", count: 32) + "." + clientDomain
        let id2 = "107100000002-" + String(repeating: "b", count: 32) + "." + clientDomain
        let sec1 = secretPrefix + String(repeating: "1", count: 28)
        let sec2 = secretPrefix + String(repeating: "2", count: 28)
        var binary = Data([0x00, 0xFF, 0x7F])
        binary.append(Data("\(id1)\0\(id2)\0\(sec1)\0\(sec2)".utf8))
        
        let pairs = GoogleAIProvider.extractOAuthClients(fromBinaryData: binary)
        #expect(pairs.count == 4)
        #expect(pairs.first?.clientId == id2)
        #expect(pairs.contains { $0.clientId == id2 && $0.clientSecret == sec2 })
    }

    @Test("Pairs mismatched OAuth client ID and secret counts")
    func pairsMismatchedOAuthCounts() {
        let clientDomain = ["apps", "googleusercontent", "com"].joined(separator: ".")
        let secretPrefix = "GOCSPX" + "-"
        let id1 = "884354000001-" + String(repeating: "a", count: 32) + "." + clientDomain
        let id2 = "107100000002-" + String(repeating: "b", count: 32) + "." + clientDomain
        let sec1 = secretPrefix + String(repeating: "1", count: 28)
        let sec2 = secretPrefix + String(repeating: "2", count: 28)
        let sec3 = secretPrefix + String(repeating: "3", count: 28)
        var binary = Data([0x00])
        binary.append(Data("\(id1)\0\(id2)\0\(sec1)\0\(sec2)\0\(sec3)".utf8))

        let pairs = GoogleAIProvider.extractOAuthClients(fromBinaryData: binary)
        #expect(pairs.count == 6)
        #expect(pairs.prefix(3).allSatisfy { $0.clientId == id2 })
        #expect(pairs.contains { $0.clientId == id2 && $0.clientSecret == sec3 })
    }
    
    @Test("Parses two-group Google policy without standalone Argon group")
    func parsesTwoGroupGooglePolicy() {
        let json = """
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                {"bucketId": "gemini-weekly", "remainingFraction": 1.0, "resetTime": "2026-12-01T02:52:08Z"},
                {"bucketId": "gemini-5h", "remainingFraction": 0.995, "resetTime": "2026-11-24T07:52:08Z"}
              ]
            },
            {
              "displayName": "Claude and GPT models",
              "buckets": [
                {"bucketId": "3p-weekly", "remainingFraction": 0.3005, "resetTime": "2026-11-25T19:27:58Z"},
                {"bucketId": "3p-5h", "remainingFraction": 1.0, "resetTime": "2026-11-24T07:52:24Z"}
              ]
            }
          ]
        }
        """
        let provider = GoogleAIProvider()
        let limits = provider.parseRestQuotaJson(data: Data(json.utf8))
        #expect(limits != nil)
        #expect(limits?.geminiWeeklyRemainingPercent == 100.0)
        #expect(abs((limits?.geminiFiveHourRemainingPercent ?? 0) - 99.5) < 0.01)
        #expect(abs((limits?.claudeWeeklyRemainingPercent ?? 0) - 30.05) < 0.01)
        #expect(limits?.claudeFiveHourRemainingPercent == 100.0)
        #expect(limits?.argonWeeklyRemainingPercent == nil)
        #expect(abs((limits?.overallRemainingPercent ?? 0) - 30.05) < 0.01)
    }
    
    // MARK: - Brand marks
    
    @Test("Embedded brand SVGs render as images")
    func brandMarksRender() {
        let brands: [BrandIcon] = [
            .openCode, .googleAI, .openRouter, .codex, .claude,
            .cursor, .copilot, .perplexity, .deepseek
        ]
        for brand in brands {
            if let base64 = brand.pngBase64 {
                guard let data = Data(base64Encoded: base64) else {
                    Issue.record("Invalid PNG base64 for \(brand.rawValue)")
                    continue
                }
                #expect(NSImage(data: data) != nil, "Could not render \(brand.rawValue) PNG")
                continue
            }
            guard let svg = brand.svg else {
                Issue.record("Missing SVG for \(brand.rawValue)")
                continue
            }
            let data = Data(svg.utf8)
            #expect(NSImage(data: data) != nil, "Could not render \(brand.rawValue)")
        }
    }
    
    @Test("Brand icon views render with their configured colors")
    @MainActor
    func brandIconViewsRender() {
        let view = HStack(spacing: 16) {
            BrandIconView(.googleAI, size: 32)
            BrandIconView(.codex, size: 32)
            BrandIconView(.claude, size: 32)
            BrandIconView(.openCode, size: 32)
        }
        .padding(12)
        .background(Color.white)
        
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage else {
            Issue.record("ImageRenderer returned nil")
            return
        }
        #expect(image.size.width > 0 && image.size.height > 0)
    }
    
    // MARK: - Google AI Pro REST quota merging
    
    @Test("Fills groups omitted by the daily quota response without overwriting fresh values")
    func mergesPartialQuotaResponses() {
        // The daily endpoint can return only Claude/3P after a Gemini reset.
        // The CLI then supplies the Gemini buckets. The daily Claude value must
        // win; Gemini must be filled in.
        var daily = GoogleAIGroupLimits(
            claudeWeeklyRemainingPercent: 50,
            claudeWeeklyResetString: "3d 7h",
            claudeFiveHourRemainingPercent: 100,
            claudeFiveHourResetString: "Quota available"
        )
        let cli = GoogleAIGroupLimits(
            geminiWeeklyRemainingPercent: 100,
            geminiWeeklyResetString: "7d 0h",
            geminiFiveHourRemainingPercent: 100,
            geminiFiveHourResetString: "2h 0m",
            claudeWeeklyRemainingPercent: 100,
            claudeWeeklyResetString: "7d 0h",
            claudeFiveHourRemainingPercent: 100,
            claudeFiveHourResetString: "2h 0m"
        )
        
        GoogleAIProvider.mergeMissingQuota(&daily, from: cli)
        
        #expect(daily.geminiWeeklyRemainingPercent == 100)
        #expect(daily.geminiFiveHourRemainingPercent == 100)
        #expect(daily.claudeWeeklyRemainingPercent == 50)
        #expect(daily.claudeWeeklyResetString == "3d 7h")
    }
    
    @Test("Detects a daily quota response without the Gemini group")
    func detectsMissingGeminiGroup() {
        let claudeOnly = GoogleAIGroupLimits(
            claudeWeeklyRemainingPercent: 50,
            claudeFiveHourRemainingPercent: 100
        )
        let bothGroups = GoogleAIGroupLimits(
            geminiWeeklyRemainingPercent: 75,
            geminiFiveHourRemainingPercent: 1,
            claudeWeeklyRemainingPercent: 50,
            claudeFiveHourRemainingPercent: 100
        )
        
        #expect(GoogleAIProvider.isMissingGeminiGroup(claudeOnly))
        #expect(!GoogleAIProvider.isMissingGeminiGroup(bothGroups))
    }
    
    @Test("Extracts the Antigravity mint changelist from the CLI binary")
    func extractsAntigravityClientBuild() {
        let changelist = Data("...changelist 1033148117 with baseline 1033148117 in a mint client...".utf8)
        #expect(GoogleAIProvider.extractClientBuild(from: changelist) == "1033148117")
        
        let googleSrc = Data("googlefile:/google_src/files/1796096583/depot/google3".utf8)
        #expect(GoogleAIProvider.extractClientBuild(from: googleSrc) == "1796096583")
        
        #expect(GoogleAIProvider.extractClientBuild(from: Data("no build here".utf8)) == nil)
    }
    
    // MARK: - Google AI Pro trend sources
    
    @Test("Merges Antigravity CLI and ACP databases without double counting")
    func mergesAntigravityDatabases() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiusages-trend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        
        let cliDB = directory.appendingPathComponent("antigravity-cli.db").path
        let acpDB = directory.appendingPathComponent("antigravity-acp.db").path
        
        try makeSummaryDB(path: cliDB, statements: [
            """
            INSERT INTO conversation_summaries (conversation_id, title, step_count, last_modified_time)
            VALUES ('conv-a', 'A', 100, datetime('now', '-2 days'));
            """,
            """
            INSERT INTO conversation_summaries (conversation_id, title, step_count, last_modified_time)
            VALUES ('conv-b', 'B', 50, datetime('now', '-1 day'));
            """
        ])
        try makeSummaryDB(path: acpDB, statements: [
            // Same conversation copied into the ACP data directory. The later
            // (larger) row must win instead of summing both copies.
            """
            INSERT INTO conversation_summaries (conversation_id, title, step_count, last_modified_time)
            VALUES ('conv-a', 'A', 120, datetime('now', '-2 days'));
            """,
            """
            INSERT INTO conversation_summaries (conversation_id, title, step_count, last_modified_time)
            VALUES ('conv-c', 'C', 200, datetime('now'));
            """
        ])
        
        let merged = GoogleAIProvider.readAntigravityRows(dbPaths: [cliDB, acpDB])
        
        #expect(merged.rows.count == 3)
        #expect(merged.rows.values.reduce(0) { $0 + $1.steps } == 370)
        #expect(merged.latest?.title == "C")
    }
    
    private func makeSummaryDB(path: String, statements: [String]) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            throw TestDBError(message: "Could not open \(path)")
        }
        defer { sqlite3_close(db) }
        
        let schema = """
        CREATE TABLE conversation_summaries (
            conversation_id text PRIMARY KEY,
            title text NOT NULL DEFAULT '',
            step_count integer NOT NULL DEFAULT 0,
            last_modified_time datetime NOT NULL
        );
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            throw TestDBError(message: "Could not create schema in \(path)")
        }
        for statement in statements {
            guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
                throw TestDBError(message: "Could not run statement in \(path)")
            }
        }
    }
    
    private struct TestDBError: Error {
        let message: String
    }
    
    // MARK: - Rate limit / metric migration
    
    @Test("Parses Retry-After seconds and HTTP dates")
    func parsesRetryAfter() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(GoogleAIProvider.retryAfterInterval(from: "120", now: now) == 120)
        #expect(GoogleAIProvider.retryAfterInterval(from: "99999", now: now) == 3600)
        #expect(GoogleAIProvider.retryAfterInterval(from: "garbage", now: now) == nil)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let future = formatter.string(from: now.addingTimeInterval(90))
        let past = formatter.string(from: now.addingTimeInterval(-90))
        #expect(abs((GoogleAIProvider.retryAfterInterval(from: future, now: now) ?? 0) - 90) < 1)
        #expect(GoogleAIProvider.retryAfterInterval(from: past, now: now) == 0)
    }
    
    @Test("Migrates the retired Argon metric selection")
    func migratesArgonMetricKey() {
        #expect(AppSettings.migratedMetricKey("google_argon_weekly", providerId: "google_ai") == "google_gemini_weekly")
        #expect(AppSettings.migratedMetricKey("google_gemini_5h", providerId: "google_ai") == "google_gemini_5h")
        #expect(AppSettings.migratedMetricKey("google_argon_weekly", providerId: "opencode") == "google_argon_weekly")
    }
}
