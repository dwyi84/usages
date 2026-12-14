import Foundation
import SQLite3

public final class GoogleAIProvider: @unchecked Sendable {
    public static let shared = GoogleAIProvider()
    
    struct KeychainCredentials: Equatable {
        let accessToken: String?
        let refreshToken: String?
        let expiresAt: Date?
        let clientId: String?
        let clientSecret: String?
    }
    
    private enum RestFetchOutcome {
        case success(GoogleAIGroupLimits)
        case rateLimited(HTTPURLResponse)
        case unauthorized
        case failed
    }
    
    private let stateLock = NSLock()
    private var cachedLimits = GoogleAIGroupLimits()
    private var isFetching = false
    private var lastAgyFullFetchDate: Date?
    private var rateLimitUntil: Date?
    private var cachedOAuthClient: (clientId: String, clientSecret: String)?
    private var cachedOAuthToken: (refreshToken: String, accessToken: String, expiresAt: Date)?
    private var cachedClientBuild: String?
    
    public init() {}
    
    public var isAvailable: Bool {
        // Antigravity CLI가 있거나, Keychain에 gemini 토큰이 있으면 사용 가능
        return findAgyExecutable() != nil || hasKeychainToken()
    }
    
    public func fetchUsageSnapshot() async -> ServiceUsageSnapshot {
        guard isAvailable else {
            return ServiceUsageSnapshot(
                service: .googleAI,
                planName: "Google AI Pro Plan",
                remainingPercent: 0.0,
                billingDateString: "",
                daysUntilBilling: 0,
                status: .unknown,
                lastUpdated: Date(),
                isAvailable: false,
                googleGroups: GoogleAIGroupLimits(),
                trendSummary: UsageTrendSummary()
            )
        }
        
        // Rate limit 중이면 캐시 반환
        if isRateLimited() {
            return buildSnapshot(status: .rateLimited)
        }
        
        // 1. 직접 경량 REST API 호출 시도 (0.2~0.3초 초고속, 배터리 절약)
        // Argon이 Gemini Models에 통합되어 REST만으로 전체 그룹(Gemini Models, Claude & GPT)을 모두 조회할 수 있다.
        if let directLimits = await fetchViaDirectRest() {
            if Self.isMissingGeminiGroup(directLimits) {
                // The daily endpoint occasionally returns only Claude/3P. Fill
                // the missing Gemini buckets from agy instead of replacing them
                // with nil (which used to render as a stuck 0%).
                if let cliLimits = await fetchViaAgyCli() {
                    var merged = directLimits
                    Self.mergeMissingQuota(&merged, from: cliLimits)
                    storeLimits(merged)
                    return buildSnapshot(status: .normal)
                }
                // Partial REST and no CLI data: keep the last known snapshot
                // rather than overwriting live Gemini values with 0%.
                return buildSnapshot(status: .warning)
            }
            storeLimits(directLimits)
            return buildSnapshot(status: .normal)
        }
        
        // REST가 429를 받아 rate limit 상태가 되었다면 agy 폴백도 건너뛴다.
        if isRateLimited() {
            return buildSnapshot(status: .rateLimited)
        }
        
        // 2. REST 실패 시 로컬 agy CLI 프로세스 폴백 시도
        if let cliLimits = await fetchViaAgyCli() {
            storeLimits(cliLimits)
            return buildSnapshot(status: .normal)
        }
        
        // 3. 둘 다 실패 시 이전 캐시가 있으면 유지, 없으면 미감지 반환
        if lastAgyFullFetchDate != nil || cachedLimits.hasAnyKnownQuota {
            return buildSnapshot(status: .warning)
        }
        
        return ServiceUsageSnapshot(
            service: .googleAI,
            planName: "Google AI Pro Plan",
            remainingPercent: 0.0,
            billingDateString: "",
            daysUntilBilling: 0,
            status: .unknown,
            lastUpdated: Date(),
            isAvailable: false,
            googleGroups: GoogleAIGroupLimits(),
            trendSummary: fetchLocalUsageTrend()
        )
    }
    
    public static func calculateNextBilling(
        dayOfMonth: Int,
        now: Date = Date(),
        calendar baseCalendar: Calendar = Calendar(identifier: .gregorian)
    ) -> (dateString: String, daysRemaining: Int) {
        guard dayOfMonth >= 1 && dayOfMonth <= 31 else {
            return ("", 0)
        }
        let calendar = baseCalendar
        
        let currentDay = calendar.component(.day, from: now)
        let currentMonth = calendar.component(.month, from: now)
        let currentYear = calendar.component(.year, from: now)
        
        var targetYear = currentYear
        var targetMonth = currentMonth
        
        // If the configured billing day already passed this month, the next
        // occurrence is next month. On the billing day itself we keep showing
        // "today" (the renewal time-of-day is not exposed by Google).
        if dayOfMonth < currentDay {
            targetMonth += 1
            if targetMonth > 12 {
                targetMonth = 1
                targetYear += 1
            }
        }
        
        guard let targetDate = billingDate(
            year: targetYear,
            month: targetMonth,
            day: dayOfMonth,
            calendar: calendar
        ) else {
            return ("", 0)
        }
        
        let diff = max(0, Int(targetDate.timeIntervalSince(now)))
        let totalHours = diff / 3600
        let days = totalHours / 24
        let hours = totalHours % 24
        
        let isKorean = L10n.isKorean
        let dateStr: String
        if days == 0 {
            if hours == 0 {
                dateStr = isKorean ? "오늘 리셋 (매월 \(dayOfMonth)일)" : "Resets today (\(dayOfMonth)th)"
            } else {
                dateStr = isKorean ? "\(hours)시간 후 리셋 (매월 \(dayOfMonth)일)" : "Resets in \(hours)h (\(dayOfMonth)th)"
            }
        } else {
            dateStr = isKorean ? "\(days)일 \(hours)시간 후 리셋 (매월 \(dayOfMonth)일)" : "Resets in \(days)d \(hours)h (\(dayOfMonth)th)"
        }
        return (dateStr, days)
    }
    
    /// Builds the start of the configured billing day, clamping to the last day
    /// of shorter months (e.g. day 31 in November must become Nov 30, not Dec 1).
    private static func billingDate(
        year: Int,
        month: Int,
        day: Int,
        calendar: Calendar
    ) -> Date? {
        guard let firstOfMonth = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let dayRange = calendar.range(of: .day, in: .month, for: firstOfMonth) else {
            return nil
        }
        let clampedDay = min(day, dayRange.count)
        return calendar.date(from: DateComponents(year: year, month: month, day: clampedDay))
    }

    private func buildSnapshot(status: GaugeStatus) -> ServiceUsageSnapshot {
        let billingInfo = GoogleAIProvider.calculateNextBilling(dayOfMonth: AppSettings.shared.googleBillingDayOfMonth)
        var limits = cachedLimits
        limits.nextBillingDateString = billingInfo.dateString
        limits.daysUntilBilling = billingInfo.daysRemaining
        
        let overallRemaining = limits.overallRemainingPercent
        let resolvedStatus: GaugeStatus
        if status == .rateLimited {
            resolvedStatus = .rateLimited
        } else {
            resolvedStatus = overallRemaining <= 15 ? .critical : (overallRemaining <= 35 ? .warning : .normal)
        }
        
        let trend = fetchLocalUsageTrend()
        
        return ServiceUsageSnapshot(
            service: .googleAI,
            planName: "Google AI Pro Plan",
            remainingPercent: overallRemaining,
            billingDateString: limits.nextBillingDateString,
            daysUntilBilling: limits.daysUntilBilling,
            status: resolvedStatus,
            lastUpdated: Date(),
            isAvailable: isAvailable,
            googleGroups: limits,
            trendSummary: trend
        )
    }
    
    // MARK: - Direct REST Engine
    private func fetchViaDirectRest() async -> GoogleAIGroupLimits? {
        guard let credentials = readKeychainCredentials() else { return nil }
        guard let token = await resolveAccessToken(from: credentials, forceRefresh: false) else { return nil }
        
        switch await performRestQuotaRequest(accessToken: token) {
        case .success(let limits):
            return limits
        case .rateLimited(let http):
            handleRateLimit(response: http)
            return nil
        case .unauthorized:
            guard let refreshToken = credentials.refreshToken, !refreshToken.isEmpty,
                  let refreshed = await resolveAccessToken(from: credentials, forceRefresh: true) else {
                return nil
            }
            switch await performRestQuotaRequest(accessToken: refreshed) {
            case .success(let limits):
                return limits
            case .rateLimited(let http):
                handleRateLimit(response: http)
                return nil
            case .unauthorized, .failed:
                return nil
            }
        case .failed:
            return nil
        }
    }
    
    private func performRestQuotaRequest(accessToken: String) async -> RestFetchOutcome {
        // The daily endpoint is the only source with live buckets. The legacy
        // cloud endpoint reports stale/static values (e.g. Gemini stuck at
        // 100%), so it must not be used as a fallback.
        guard let url = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary") else {
            return .failed
        }
        
        let projects = ["aicode-consumers", "default-cli-project", ""]
        var sawUnauthorized = false
        var rateLimitedResponse: HTTPURLResponse?
        let userAgent = currentAntigravityUserAgent()
        
        for project in projects {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 6.0
            
            let bodyDict = project.isEmpty ? [:] : ["project": project]
            request.httpBody = try? JSONSerialization.data(withJSONObject: bodyDict)
            
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                
                if http.statusCode == 429 {
                    rateLimitedResponse = rateLimitedResponse ?? http
                    continue
                }
                
                if http.statusCode == 401 {
                    sawUnauthorized = true
                    break
                }
                
                if (200..<300).contains(http.statusCode),
                   let limits = parseRestQuotaJson(data: data) {
                    return .success(limits)
                }
            } catch {
                continue
            }
        }
        
        if let rateLimitedResponse { return .rateLimited(rateLimitedResponse) }
        return sawUnauthorized ? .unauthorized : .failed
    }
    
    /// The quota service only returns the Gemini group when the request looks
    /// like the current Antigravity CLI. Its user agent carries the mint
    /// changelist (`cl=...`); without it the API silently drops Gemini and the
    /// app would overwrite live values with nil/0%. Read the changelist from
    /// the installed agy binary so it survives CLI updates.
    private func currentAntigravityUserAgent() -> String {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        let clientBuild = cachedClientBuildValue() ?? "1033148117"
        return "antigravity/2.24.0 (aidev_client; os_type=darwin; arch=\(arch); cl=\(clientBuild))"
    }
    
    private func cachedClientBuildValue() -> String? {
        if let cached = stateLock.withLock({ cachedClientBuild }) {
            return cached
        }
        guard let agyPath = findAgyExecutable() else { return nil }
        let resolvedURL = URL(fileURLWithPath: agyPath).resolvingSymlinksInPath()
        guard let data = try? Data(contentsOf: resolvedURL, options: [.mappedIfSafe]),
              let build = Self.extractClientBuild(from: data) else {
            return nil
        }
        stateLock.withLock { cachedClientBuild = build }
        return build
    }
    
    /// Extracts the mint changelist from the agy binary without converting the
    /// whole (200+ MB) file to a String. Handles both markers present in the
    /// current binary.
    static func extractClientBuild(from data: Data) -> String? {
        let markers = [Data("changelist ".utf8), Data("google_src/files/".utf8)]
        for marker in markers {
            guard let range = data.range(of: marker) else { continue }
            var index = range.upperBound
            var digits = [UInt8]()
            while index < data.endIndex {
                let byte = data[index]
                guard byte >= 48, byte <= 57 else { break }
                digits.append(byte)
                index += 1
            }
            if digits.count >= 6, let value = String(bytes: digits, encoding: .utf8) {
                return value
            }
        }
        return nil
    }
    
    /// Google AI Pro accounts have a Gemini group. A daily REST response that
    /// only contains Claude/3P is incomplete; fill it from the agy CLI.
    static func isMissingGeminiGroup(_ limits: GoogleAIGroupLimits) -> Bool {
        limits.geminiWeeklyRemainingPercent == nil && limits.geminiFiveHourRemainingPercent == nil
    }
    
    /// Fills groups the primary response omitted without overwriting values it
    /// already returned. Used when the daily REST response is partial and the
    /// CLI has the missing Gemini group.
    static func mergeMissingQuota(_ target: inout GoogleAIGroupLimits, from source: GoogleAIGroupLimits) {
        if target.geminiWeeklyRemainingPercent == nil, let value = source.geminiWeeklyRemainingPercent {
            target.geminiWeeklyRemainingPercent = value
            target.geminiWeeklyResetString = source.geminiWeeklyResetString
        }
        if target.geminiFiveHourRemainingPercent == nil, let value = source.geminiFiveHourRemainingPercent {
            target.geminiFiveHourRemainingPercent = value
            target.geminiFiveHourResetString = source.geminiFiveHourResetString
        }
        if target.claudeWeeklyRemainingPercent == nil, let value = source.claudeWeeklyRemainingPercent {
            target.claudeWeeklyRemainingPercent = value
            target.claudeWeeklyResetString = source.claudeWeeklyResetString
        }
        if target.claudeFiveHourRemainingPercent == nil, let value = source.claudeFiveHourRemainingPercent {
            target.claudeFiveHourRemainingPercent = value
            target.claudeFiveHourResetString = source.claudeFiveHourResetString
        }
        if target.argonWeeklyRemainingPercent == nil, let value = source.argonWeeklyRemainingPercent {
            target.argonWeeklyRemainingPercent = value
            target.argonWeeklyResetString = source.argonWeeklyResetString
        }
    }
    
    /// Whether a previous 429 response still requires us to back off.
    private func isRateLimited() -> Bool {
        stateLock.withLock {
            if let until = rateLimitUntil { return Date() < until }
            return false
        }
    }
    
    /// Stores freshly fetched limits and clears any rate-limit back-off.
    private func storeLimits(_ limits: GoogleAIGroupLimits) {
        stateLock.withLock {
            cachedLimits = limits
            rateLimitUntil = nil
        }
    }
    
    /// Parses a `Retry-After` header given either as delta-seconds or as an
    /// HTTP date. Returns nil when it is neither; the result is clamped to 1h.
    static func retryAfterInterval(from header: String, now: Date = Date()) -> TimeInterval? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(trimmed), seconds >= 0 {
            return min(seconds, 3600)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: trimmed) else { return nil }
        return min(max(0, date.timeIntervalSince(now)), 3600)
    }
    
    private func handleRateLimit(response: HTTPURLResponse) {
        let header = response.value(forHTTPHeaderField: "Retry-After")
        let seconds = header.flatMap { Self.retryAfterInterval(from: $0) } ?? 300 // 기본 5분 대기
        stateLock.withLock {
            rateLimitUntil = Date().addingTimeInterval(seconds)
        }
    }
    
    func parseRestQuotaJson(data: Data) -> GoogleAIGroupLimits? {
        struct RestResponse: Decodable {
            struct Group: Decodable {
                let displayName: String?
                let buckets: [Bucket]?
            }
            struct Bucket: Decodable {
                let bucketId: String?
                let displayName: String?
                let window: String?
                let resetTime: String?
                let remainingFraction: Double?
            }
            let groups: [Group]?
        }
        
        guard let resp = try? JSONDecoder().decode(RestResponse.self, from: data),
              let groups = resp.groups, !groups.isEmpty else {
            return nil
        }
        
        var result = GoogleAIGroupLimits()
        
        for g in groups {
            let gName = (g.displayName ?? "").lowercased()
            for b in g.buckets ?? [] {
                let fraction = b.remainingFraction ?? 1.0
                let pct = max(0.0, min(100.0, fraction * 100.0))
                let countdown = formatCountdown(resetIso: b.resetTime)
                let bId = (b.bucketId ?? "").lowercased()
                
                if gName.contains("gemini models") || (!gName.contains("argon") && gName.contains("gemini")) {
                    if bId.contains("weekly") {
                        result.geminiWeeklyRemainingPercent = pct
                        result.geminiWeeklyResetString = countdown
                    } else if bId.contains("5h") || bId.contains("five") {
                        result.geminiFiveHourRemainingPercent = pct
                        result.geminiFiveHourResetString = countdown
                    }
                } else if gName.contains("claude") || gName.contains("3p") {
                    if bId.contains("weekly") {
                        result.claudeWeeklyRemainingPercent = pct
                        result.claudeWeeklyResetString = countdown
                    } else if bId.contains("5h") || bId.contains("five") {
                        result.claudeFiveHourRemainingPercent = pct
                        result.claudeFiveHourResetString = countdown
                    }
                } else if gName.contains("argon") || bId.contains("argon") {
                    result.argonWeeklyRemainingPercent = pct
                    result.argonWeeklyResetString = countdown
                }
            }
        }
        
        return result
    }
    
    // MARK: - CLI Fallback Engine
    @discardableResult
    private func fetchViaAgyCli() async -> GoogleAIGroupLimits? {
        let acquired = stateLock.withLock { () -> Bool in
            if isFetching { return false }
            isFetching = true
            return true
        }
        guard acquired else { return stateLock.withLock { cachedLimits } }
        defer { stateLock.withLock { isFetching = false } }
        
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self, let execPath = self.findAgyExecutable() else {
                    continuation.resume(returning: nil)
                    return
                }
                
                let process = Process()
                process.executableURL = URL(fileURLWithPath: execPath)
                process.arguments = ["--output-format", "json", "--print", "/usage"]
                
                var env = ProcessInfo.processInfo.environment
                let home = NSHomeDirectory()
                env["HOME"] = home
                env["PATH"] = "\(home)/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                process.environment = env
                
                let outPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = Pipe()
                
                do {
                    try process.run()
                    process.waitUntilExit()
                    
                    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    if let parsed = self.parseAgyJson(data: data) {
                        self.stateLock.withLock {
                            self.lastAgyFullFetchDate = Date()
                            self.cachedLimits = parsed
                        }
                        continuation.resume(returning: parsed)
                        return
                    }
                } catch {}
                continuation.resume(returning: nil)
            }
        }
    }
    
    private func findAgyExecutable() -> String? {
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.local/bin/agy",
            "/usr/local/bin/agy",
            "/opt/homebrew/bin/agy"
        ]
        for c in candidates {
            if FileManager.default.isExecutableFile(atPath: c) {
                return c
            }
        }
        return nil
    }
    
    private func hasKeychainToken() -> Bool {
        guard let creds = readKeychainCredentials() else { return false }
        return !(creds.accessToken ?? "").isEmpty || !(creds.refreshToken ?? "").isEmpty
    }
    
    private func readKeychainCredentials() -> KeychainCredentials? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"]
        
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let str = String(data: data, encoding: .utf8) else {
                return nil
            }
            return Self.parseKeychainCredentials(from: str)
        } catch {
            return nil
        }
    }
    
    static func parseKeychainCredentials(from rawString: String) -> KeychainCredentials? {
        var str = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !str.isEmpty else { return nil }
        if str.hasPrefix("go-keyring-base64:") {
            str = String(str.dropFirst("go-keyring-base64:".count))
        }
        guard let jsonData = Data(base64Encoded: str),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        let tokenDict = (json["token"] as? [String: Any]) ?? json
        let accessToken = (tokenDict["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let refreshToken = (tokenDict["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        
        var expiresAt: Date?
        if let expiryStr = (tokenDict["expiry"] as? String) ?? (tokenDict["expires_at"] as? String) {
            expiresAt = ISO8601Parser.date(from: expiryStr)
        } else if let expiresEpoch = tokenDict["expires_at"] as? Double {
            expiresAt = Date(timeIntervalSince1970: expiresEpoch)
        }
        
        let clientId = ((json["client_id"] as? String) ?? (tokenDict["client_id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientSecret = ((json["client_secret"] as? String) ?? (tokenDict["client_secret"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        
        guard !(accessToken ?? "").isEmpty || !(refreshToken ?? "").isEmpty else {
            return nil
        }
        return KeychainCredentials(
            accessToken: accessToken?.isEmpty == true ? nil : accessToken,
            refreshToken: refreshToken?.isEmpty == true ? nil : refreshToken,
            expiresAt: expiresAt,
            clientId: clientId?.isEmpty == true ? nil : clientId,
            clientSecret: clientSecret?.isEmpty == true ? nil : clientSecret
        )
    }
    
    static func extractOAuthClients(fromBinaryData data: Data) -> [(clientId: String, clientSecret: String)] {
        guard let text = String(data: data, encoding: .isoLatin1), !text.isEmpty else {
            return []
        }
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        guard let idRegex = try? NSRegularExpression(pattern: #"[0-9]{12,13}-[a-z0-9]{32}\.apps\.googleusercontent\.com"#),
              let secretRegex = try? NSRegularExpression(pattern: #"GOCSPX-[A-Za-z0-9_-]{28}"#) else {
            return []
        }
        let nsText = text as NSString
        var uniqueIds: [String] = []
        var seenIds = Set<String>()
        for match in idRegex.matches(in: text, range: fullRange) {
            let cid = nsText.substring(with: match.range)
            if seenIds.insert(cid).inserted {
                uniqueIds.append(cid)
            }
        }
        var uniqueSecrets: [String] = []
        var seenSecrets = Set<String>()
        for match in secretRegex.matches(in: text, range: fullRange) {
            let csec = nsText.substring(with: match.range)
            if seenSecrets.insert(csec).inserted {
                uniqueSecrets.append(csec)
            }
        }

        // Go binaries store IDs and secrets in separate string tables whose
        // counts and order may differ, so zip() misaligns them. Try every
        // (id, secret) pair, prioritizing 1071* client IDs.
        let orderedIds = uniqueIds.sorted { lhs, rhs in
            let lPreferred = lhs.hasPrefix("1071")
            let rPreferred = rhs.hasPrefix("1071")
            if lPreferred != rPreferred {
                return lPreferred
            }
            return false
        }
        var pairs: [(clientId: String, clientSecret: String)] = []
        pairs.reserveCapacity(orderedIds.count * uniqueSecrets.count)
        for cid in orderedIds {
            for csec in uniqueSecrets {
                pairs.append((clientId: cid, clientSecret: csec))
            }
        }
        return pairs
    }
    
    static func oauthClientCandidates(
        credentials: KeychainCredentials,
        cachedClient: (clientId: String, clientSecret: String)?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        agyBinaryData: Data? = nil
    ) -> [(clientId: String, clientSecret: String)] {
        var candidates: [(clientId: String, clientSecret: String)] = []
        
        func add(_ cid: String?, _ csec: String?) {
            guard let cid = cid?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let csec = csec?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cid.isEmpty, !csec.isEmpty else {
                return
            }
            if !candidates.contains(where: { $0.clientId == cid && $0.clientSecret == csec }) {
                candidates.append((clientId: cid, clientSecret: csec))
            }
        }
        
        add(credentials.clientId, credentials.clientSecret)
        add(environment["AIUSAGES_GOOGLE_CLIENT_ID"], environment["AIUSAGES_GOOGLE_CLIENT_SECRET"])
        if let cachedClient {
            add(cachedClient.clientId, cachedClient.clientSecret)
        }
        if let agyBinaryData {
            for pair in extractOAuthClients(fromBinaryData: agyBinaryData) {
                add(pair.clientId, pair.clientSecret)
            }
        }
        return candidates
    }
    
    private func resolveAccessToken(
        from credentials: KeychainCredentials,
        forceRefresh: Bool,
        now: Date = Date()
    ) async -> String? {
        guard let refreshToken = credentials.refreshToken, !refreshToken.isEmpty else {
            return credentials.accessToken
        }
        
        if !forceRefresh {
            let cached = stateLock.withLock { cachedOAuthToken }
            
            if let cached,
               cached.refreshToken == refreshToken,
               cached.expiresAt > now.addingTimeInterval(60) {
                return cached.accessToken
            }
            
            if let accessToken = credentials.accessToken, !accessToken.isEmpty,
               let expiresAt = credentials.expiresAt,
               expiresAt > now.addingTimeInterval(60) {
                return accessToken
            }
        }
        
        if let refreshed = await refreshAccessToken(credentials: credentials, refreshToken: refreshToken, now: now) {
            return refreshed
        }
        
        // A cached/keychain access token may still work even if refresh fails (e.g. offline/transient).
        return forceRefresh ? nil : credentials.accessToken
    }
    
    private func refreshAccessToken(
        credentials: KeychainCredentials,
        refreshToken: String,
        now: Date
    ) async -> String? {
        let currentCachedClient = stateLock.withLock { cachedOAuthClient }
        
        var agyData: Data?
        if let agyPath = findAgyExecutable() {
            let resolvedURL = URL(fileURLWithPath: agyPath).resolvingSymlinksInPath()
            agyData = try? Data(contentsOf: resolvedURL, options: [.mappedIfSafe])
        }
        
        var candidates = Self.oauthClientCandidates(
            credentials: credentials,
            cachedClient: currentCachedClient,
            agyBinaryData: agyData
        )
        if candidates.isEmpty {
            candidates = [("", "")]
        }
        
        guard let tokenURL = URL(string: "https://oauth2.googleapis.com/token") else {
            return nil
        }
        
        for candidate in candidates {
            var request = URLRequest(url: tokenURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 10.0
            
            let body: [String: String] = [
                "client_id": candidate.clientId,
                "client_secret": candidate.clientSecret,
                "refresh_token": refreshToken,
                "grant_type": "refresh_token"
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let newAccess = json["access_token"] as? String,
                      !newAccess.isEmpty else {
                    continue
                }
                
                let expiresIn = (json["expires_in"] as? Double)
                    ?? (json["expires_in"] as? Int).map(Double.init)
                    ?? 3600.0
                let expiresAt = now.addingTimeInterval(expiresIn)
                
                stateLock.withLock {
                    cachedOAuthToken = (refreshToken: refreshToken, accessToken: newAccess, expiresAt: expiresAt)
                    if !candidate.clientId.isEmpty && !candidate.clientSecret.isEmpty {
                        cachedOAuthClient = candidate
                    }
                }
                
                return newAccess
            } catch {
                continue
            }
        }
        
        return nil
    }
    
    private func parseAgyJson(data: Data) -> GoogleAIGroupLimits? {
        struct AgyResponse: Decodable {
            struct Command: Decodable {
                let name: String?
                let data: UsageData?
            }
            struct UsageData: Decodable {
                let groups: [Group]?
            }
            struct Group: Decodable {
                let name: String
                let buckets: [Bucket]?
            }
            struct Bucket: Decodable {
                let id: String
                let name: String
                let window: String?
                let remaining_fraction: Double?
                let reset_time: String?
            }
            let command: Command?
        }
        
        guard let resp = try? JSONDecoder().decode(AgyResponse.self, from: data),
              let groups = resp.command?.data?.groups else {
            return nil
        }
        
        var result = GoogleAIGroupLimits()
        
        for group in groups {
            let gName = group.name.lowercased()
            for bucket in group.buckets ?? [] {
                let fraction = bucket.remaining_fraction ?? 1.0
                let pct = max(0.0, min(100.0, fraction * 100.0))
                let countdown = formatCountdown(resetIso: bucket.reset_time)
                let bId = bucket.id.lowercased()
                
                if gName.contains("gemini models") || (!gName.contains("argon") && gName.contains("gemini")) {
                    if bId.contains("weekly") {
                        result.geminiWeeklyRemainingPercent = pct
                        result.geminiWeeklyResetString = countdown
                    } else if bId.contains("5h") || bId.contains("five") {
                        result.geminiFiveHourRemainingPercent = pct
                        result.geminiFiveHourResetString = countdown
                    }
                } else if gName.contains("claude") || gName.contains("3p") {
                    if bId.contains("weekly") {
                        result.claudeWeeklyRemainingPercent = pct
                        result.claudeWeeklyResetString = countdown
                    } else if bId.contains("5h") || bId.contains("five") {
                        result.claudeFiveHourRemainingPercent = pct
                        result.claudeFiveHourResetString = countdown
                    }
                } else if gName.contains("argon") || bId.contains("argon") {
                    result.argonWeeklyRemainingPercent = pct
                    result.argonWeeklyResetString = countdown
                }
            }
        }
        
        return result
    }
    
    private func formatCountdown(resetIso: String?) -> String {
        guard let date = ISO8601Parser.date(from: resetIso) else {
            return L10n.quotaAvailable
        }
        
        let diff = max(0, Int(date.timeIntervalSinceNow))
        let totalHours = diff / 3600
        let mins = (diff % 3600) / 60
        
        if totalHours >= 24 {
            let days = totalHours / 24
            let remainingHours = totalHours % 24
            if L10n.isKorean {
                return "\(days)일 \(remainingHours)시간 후 리셋"
            }
            return "Resets in \(days)d \(remainingHours)h"
        } else {
            if L10n.isKorean {
                return "\(totalHours)시간 \(mins)분 후 리셋"
            }
            return "Resets in \(totalHours)h \(mins)m"
        }
    }
    
    struct AntigravityTrendRow {
        let day: String
        let steps: Int
        let lastModified: String
        let title: String
    }
    
    /// Antigravity writes a `conversation_summaries` table for every client
    /// that embeds it. The CLI uses `~/.gemini/antigravity-cli`, while ACP
    /// clients (T3 Code, Zed, …) keep their own data directories. Reading only
    /// the CLI database made recent usage disappear whenever the user switched
    /// clients, so discover every known database and merge them.
    private static func antigravitySummaryDatabasePaths() -> [String] {
        let home = NSHomeDirectory()
        var candidates = [
            "\(home)/.gemini/antigravity-cli/conversation_summaries.db",
            "\(home)/.gemini/antigravity-acp/conversation_summaries.db",
            "\(home)/.antigravity/conversation_summaries.db",
            "\(home)/Library/Application Support/antigravity/conversation_summaries.db",
            "\(home)/Library/Application Support/Antigravity/conversation_summaries.db",
            "\(home)/Library/Application Support/Antigravity ACP/conversation_summaries.db"
        ]
        
        // T3 Code runs Antigravity through its ACP adapter and stores the data
        // under a per-provider directory instead of ~/.gemini.
        let t3Root = "\(home)/.t3/userdata/providers/antigravity"
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: t3Root) {
            for entry in entries where !entry.hasPrefix(".") {
                candidates.append("\(t3Root)/\(entry)/antigravity-acp/conversation_summaries.db")
            }
        }
        
        var seen = Set<String>()
        return candidates.filter { path in
            guard seen.insert(path).inserted else { return false }
            return FileManager.default.fileExists(atPath: path)
        }
    }
    
    /// Reads every discovered Antigravity database and merges rows by
    /// conversation id, so a session copied between data directories is never
    /// counted twice. Internal so the merge can be tested with temporary DBs.
    static func readAntigravityRows(
        dbPaths: [String]
    ) -> (rows: [String: AntigravityTrendRow], latest: AntigravityTrendRow?) {
        var rowsByConversation: [String: AntigravityTrendRow] = [:]
        var latestRow: AntigravityTrendRow?
        
        for dbPath in dbPaths {
            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { continue }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 1_000)
            
            // `last_modified_time` is stored as UTC ("...+00:00"). Grouping with
            // plain date() bucketed usage by UTC day, while the UI compares against
            // local calendar days. In KST every event between 00:00 and 08:59 was
            // attributed to the previous day. Convert to local before grouping.
            let query = """
            SELECT conversation_id, title, step_count,
                   date(last_modified_time, 'localtime') as day,
                   last_modified_time
            FROM conversation_summaries
            WHERE datetime(last_modified_time) >= datetime('now', '-35 days')
            ORDER BY last_modified_time ASC;
            """
            
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let idPtr = sqlite3_column_text(stmt, 0),
                          let dayPtr = sqlite3_column_text(stmt, 3) else { continue }
                    
                    let id = String(cString: idPtr)
                    let steps = Int(sqlite3_column_int64(stmt, 2))
                    let day = String(cString: dayPtr)
                    let modified = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
                    let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    let row = AntigravityTrendRow(day: day, steps: steps, lastModified: modified, title: title)
                    
                    if let existing = rowsByConversation[id] {
                        if row.steps > existing.steps || (row.steps == existing.steps && row.lastModified > existing.lastModified) {
                            rowsByConversation[id] = row
                        }
                    } else {
                        rowsByConversation[id] = row
                    }
                }
                sqlite3_finalize(stmt)
            }
            
            // Keep the recent-session badge working even when the latest session
            // is older than the 35-day chart window.
            let latestQuery = "SELECT title, step_count, last_modified_time FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 1;"
            var latestStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, latestQuery, -1, &latestStmt, nil) == SQLITE_OK {
                if sqlite3_step(latestStmt) == SQLITE_ROW {
                    let steps = Int(sqlite3_column_int64(latestStmt, 1))
                    let modified = sqlite3_column_text(latestStmt, 2).map { String(cString: $0) } ?? ""
                    let title = sqlite3_column_text(latestStmt, 0).map { String(cString: $0) } ?? ""
                    let row = AntigravityTrendRow(day: "", steps: steps, lastModified: modified, title: title)
                    if latestRow == nil || modified > latestRow!.lastModified {
                        latestRow = row
                    }
                }
                sqlite3_finalize(latestStmt)
            }
        }
        
        return (rowsByConversation, latestRow)
    }
    
    private func fetchLocalUsageTrend() -> UsageTrendSummary {
        let dbPaths = Self.antigravitySummaryDatabasePaths()
        guard !dbPaths.isEmpty else { return UsageTrendSummary() }
        
        let merged = Self.readAntigravityRows(dbPaths: dbPaths)
        var stepsByDate: [String: Int] = [:]
        for row in merged.rows.values {
            stepsByDate[row.day, default: 0] += row.steps
        }
        let latestRow = merged.latest
        
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone.current
        
        let todayStr = formatter.string(from: now)
        let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        let yesterdayStr = formatter.string(from: yesterdayDate)
        
        // Antigravity only exposes step counts locally. Do not invent tokens or
        // dollar amounts from a steps→tokens multiplier: that produced numbers
        // that could never match any real usage figure. Report steps as steps.
        let todaySteps = stepsByDate[todayStr] ?? 0
        let todayTokens = todaySteps
        let todaySpend = 0.0
        
        let yesterdaySteps = stepsByDate[yesterdayStr] ?? 0
        let yesterdayTokens = yesterdaySteps
        let yesterdaySpend = 0.0
        
        var last30DaysSpend = 0.0
        var last30DaysTokens = 0
        var dailyTokenCounts: [Int] = []
        var dailyPoints: [DailyUsagePoint] = []
        
        let labelFormatter = DateFormatter()
        labelFormatter.dateFormat = "MM/dd"
        labelFormatter.timeZone = TimeZone.current
        
        for dayOffset in (0..<30).reversed() {
            if let targetDate = calendar.date(byAdding: .day, value: -dayOffset, to: now) {
                let dStr = formatter.string(from: targetDate)
                let lStr = labelFormatter.string(from: targetDate)
                let steps = stepsByDate[dStr] ?? 0
                last30DaysSpend += 0.0
                last30DaysTokens += steps
                dailyTokenCounts.append(steps)
                dailyPoints.append(DailyUsagePoint(dateString: dStr, dateLabel: lStr, spendUSD: 0.0, tokens: steps, normalized: 0.0))
            } else {
                dailyTokenCounts.append(0)
            }
        }
        
        let maxTokens = max(dailyTokenCounts.max() ?? 1, 1)
        let dailyBars = dailyTokenCounts.map { count -> Double in
            if count == 0 { return 0.0 }
            return Double(count) / Double(maxTokens)
        }
        
        var normalizedPoints: [DailyUsagePoint] = []
        for p in dailyPoints {
            let norm = p.tokens > 0 ? (Double(p.tokens) / Double(maxTokens)) : 0.0
            normalizedPoints.append(DailyUsagePoint(dateString: p.dateString, dateLabel: p.dateLabel, spendUSD: p.spendUSD, tokens: p.tokens, normalized: norm))
        }
        
        var peakLabel = ""
        var peakTok = 0
        if let peak = dailyPoints.max(by: { $0.tokens < $1.tokens }), peak.tokens > 0 {
            peakLabel = peak.dateLabel
            peakTok = peak.tokens
        }
        
        var recentLog = ""
        if let latest = latestRow {
            let cleanTitle = latest.title.count > 20 ? "\(latest.title.prefix(18))..." : latest.title
            recentLog = L10n.isKorean ? "최근 세션: \(cleanTitle) (\(latest.steps) steps)" : "Recent: \(cleanTitle) (\(latest.steps) steps)"
        }
        
        return UsageTrendSummary(
            todaySpendUSD: todaySpend,
            todayTokens: todayTokens,
            yesterdaySpendUSD: yesterdaySpend,
            yesterdayTokens: yesterdayTokens,
            last30DaysSpendUSD: last30DaysSpend,
            last30DaysTokens: last30DaysTokens,
            dailyBars: dailyBars,
            dailyPoints: normalizedPoints,
            dailyAvgSpendUSD: last30DaysSpend / 30.0,
            dailyAvgTokens: last30DaysTokens / 30,
            peakDateLabel: peakLabel,
            peakTokens: peakTok,
            recentActivityLog: recentLog,
            metricUnit: .steps,
            costAvailable: false
        )
    }
}
