import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPRequest: Sendable {
    public let method: String
    public let url: URL
    public let headers: [String: String]
    public let body: Data?

    public init(method: String = "GET", url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

public final class URLSessionHTTPTransport: HTTPTransport, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (k, v) in request.headers {
            urlRequest.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await session.data(for: urlRequest)
        let http = response as? HTTPURLResponse
        var hdrs: [String: String] = [:]
        if let all = http?.allHeaderFields {
            for (k, v) in all {
                hdrs[String(describing: k).lowercased()] = String(describing: v)
            }
        }
        return HTTPResponse(statusCode: http?.statusCode ?? 0, headers: hdrs, body: data)
    }
}

public struct SupabaseConfig: Sendable, Hashable {
    public let url: URL
    public let anonKey: String

    public init(url: URL, anonKey: String) {
        self.url = url
        self.anonKey = anonKey
    }

    /// Responsive image URL via Supabase Pro render transform (mirrors `coverUrl.ts`).
    public func coverImageURL(path: String, width: Int = 400, quality: Int = 80) -> URL {
        var comps = URLComponents(
            url: url.appending(path: "storage/v1/render/image/public/covers/\(path)", directoryHint: .notDirectory),
            resolvingAgainstBaseURL: false
        )!
        comps.queryItems = [
            URLQueryItem(name: "width", value: String(width)),
            URLQueryItem(name: "quality", value: String(quality)),
            URLQueryItem(name: "resize", value: "cover"),
        ]
        return comps.url ?? url
    }
}

public struct JWTClaims: Sendable, Hashable {
    public let userId: String
    public let email: String?
    public let householdId: String?
    public let isAdmin: Bool

    public static func parse(accessToken: String) -> JWTClaims? {
        let parts = accessToken.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sub = json["sub"] as? String
        else { return nil }
        return JWTClaims(
            userId: sub,
            email: json["email"] as? String,
            householdId: json["household_id"] as? String,
            isAdmin: (json["is_admin"] as? Bool) ?? false
        )
    }
}

public struct AuthSession: Sendable, Codable, Hashable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date
    public let userId: String
    public let email: String?

    public var claims: JWTClaims? { JWTClaims.parse(accessToken: accessToken) }
    public var householdId: String? { claims?.householdId }
    public var isAdmin: Bool { claims?.isAdmin ?? false }

    public init(accessToken: String, refreshToken: String, expiresAt: Date, userId: String, email: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.userId = userId
        self.email = email
    }
}

public enum SupabaseError: Error, Sendable, LocalizedError {
    case httpError(statusCode: Int, message: String)
    case unauthenticated
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .httpError(let code, let msg): "Supabase HTTP \(code): \(msg)"
        case .unauthenticated: "No active Supabase session"
        case .invalidResponse(let msg): "Invalid Supabase response: \(msg)"
        }
    }
}

/// Lightweight, Swift-6-native Supabase client covering Auth, PostgREST, RPC,
/// Edge Functions (including binary MessagePack `library-snapshot`), and Storage.
public actor SupabaseClient {
    /// Refresh the access token when it is within this many seconds of expiry.
    public static let refreshLeewaySeconds: TimeInterval = 60

    public nonisolated let config: SupabaseConfig
    private let transport: any HTTPTransport
    public private(set) var session: AuthSession?
    private(set) var sessionGeneration = 0
    @TaskLocal static var expectedSessionGeneration: Int?
    /// Single-flight refresh so concurrent requests share one `refresh_token` exchange
    /// (Supabase rotates refresh tokens, so a second concurrent exchange would fail).
    private var refreshTask: Task<AuthSession, Error>?
    /// Invoked after every successful token refresh so the host can persist the
    /// rotated session (e.g. back to the Keychain).
    private var onSessionRefreshed: (@Sendable (AuthSession) -> Void)?

    public init(config: SupabaseConfig, transport: any HTTPTransport = URLSessionHTTPTransport(), session: AuthSession? = nil) {
        self.config = config
        self.transport = transport
        self.session = session
    }

    public func setSession(_ newSession: AuthSession?) {
        sessionGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        self.session = newSession
    }

    public func setSessionRefreshHandler(_ handler: (@Sendable (AuthSession) -> Void)?) {
        self.onSessionRefreshed = handler
    }

    /// Returns a session whose access token is not about to expire, refreshing first if needed.
    public func validSession() async throws -> AuthSession {
        try checkSessionGeneration(Self.expectedSessionGeneration ?? sessionGeneration)
        guard let current = session, !current.accessToken.isEmpty else { throw SupabaseError.unauthenticated }
        if current.expiresAt.timeIntervalSinceNow > Self.refreshLeewaySeconds {
            return current
        }
        return try await refreshSession()
    }

    // MARK: - Auth

    public func signInWithPassword(email: String, password: String) async throws -> AuthSession {
        let generation = sessionGeneration
        let url = config.url.appendingPathComponent("auth/v1/token")
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "grant_type", value: "password")]
        let body = try JSONSerialization.data(withJSONObject: ["email": email, "password": password])
        let resp = try await send(method: "POST", url: comps.url!, body: body, requireAuth: false)
        try checkSessionGeneration(generation)
        let session = try parseAuthResponse(resp.body)
        setSession(session)
        return session
    }

    public func signInWithApple(idToken: String, nonce: String? = nil) async throws -> AuthSession {
        let generation = sessionGeneration
        let url = config.url.appendingPathComponent("auth/v1/token")
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "grant_type", value: "id_token")]
        var payload: [String: Any] = ["provider": "apple", "id_token": idToken]
        if let nonce { payload["nonce"] = nonce }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let resp = try await send(method: "POST", url: comps.url!, body: body, requireAuth: false)
        try checkSessionGeneration(generation)
        let session = try parseAuthResponse(resp.body)
        setSession(session)
        return session
    }

    public func refreshSession() async throws -> AuthSession {
        if let inFlight = refreshTask { return try await inFlight.value }
        guard let current = session else { throw SupabaseError.unauthenticated }
        guard !current.refreshToken.isEmpty else { throw SupabaseError.unauthenticated }
        let generation = sessionGeneration
        let url = config.url.appendingPathComponent("auth/v1/token")
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "grant_type", value: "refresh_token")]
        let body = try JSONSerialization.data(withJSONObject: ["refresh_token": current.refreshToken])
        let refreshURL = comps.url!
        let task = Task<AuthSession, Error> {
            defer {
                if self.sessionGeneration == generation { self.refreshTask = nil }
            }
            let resp = try await self.send(method: "POST", url: refreshURL, body: body, requireAuth: false)
            try self.checkSessionGeneration(generation)
            let refreshed = try self.parseAuthResponse(resp.body)
            guard refreshed.userId == current.userId else {
                throw SupabaseError.invalidResponse("A token refresh changed the account")
            }
            self.session = refreshed
            self.onSessionRefreshed?(refreshed)
            return refreshed
        }
        refreshTask = task
        return try await task.value
    }

    public func signUp(email: String, password: String) async throws -> AuthSession? {
        let generation = sessionGeneration
        let url = config.url.appendingPathComponent("auth/v1/signup")
        let body = try JSONSerialization.data(withJSONObject: ["email": email, "password": password])
        let resp = try await send(method: "POST", url: url, body: body, requireAuth: false)
        try checkSessionGeneration(generation)
        if let user = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any],
           user["access_token"] == nil, user["refresh_token"] == nil,
           let id = user["id"] as? String, !id.isEmpty {
            // Email confirmation is enabled, and GoTrue returned just the user.
            return nil
        }
        let session = try parseAuthResponse(resp.body)
        setSession(session)
        return session
    }

    public func resetPasswordForEmail(_ email: String) async throws {
        let url = config.url.appendingPathComponent("auth/v1/recover")
        let body = try JSONSerialization.data(withJSONObject: ["email": email])
        _ = try await send(method: "POST", url: url, body: body, requireAuth: false)
    }

    public func signOut() async {
        let previousSession = session
        setSession(nil)
        if let accessToken = previousSession?.accessToken, !accessToken.isEmpty {
            let url = Self.restURL(
                base: config.url, path: "auth/v1/logout",
                queryItems: [URLQueryItem(name: "scope", value: "local")]
            )
            _ = try? await send(
                method: "POST", url: url, extraHeaders: ["Authorization": "Bearer \(accessToken)"],
                body: nil, requireAuth: false
            )
        }
    }

    // MARK: - PostgREST

    /// Builds a PostgREST URL. `URLComponents` leaves `+` unescaped in query values,
    /// but PostgREST (like any form decoder) reads a literal `+` as a space — which
    /// mangles timestamp filters such as `updated_at.gt.2026-07-08T12:00:00+00:00`.
    /// Escape it explicitly, as supabase-swift does.
    public static func restURL(base: URL, path: String, queryItems: [URLQueryItem]) -> URL {
        var comps = URLComponents(url: base.appending(path: path, directoryHint: .notDirectory), resolvingAgainstBaseURL: false)!
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
            comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return comps.url!
    }

    public func restSelect(table: String, queryItems: [URLQueryItem]) async throws -> Data {
        let url = Self.restURL(base: config.url, path: "rest/v1/\(table)", queryItems: queryItems)
        let resp = try await send(method: "GET", url: url, body: nil, requireAuth: true)
        return resp.body
    }

    /// Exact row count for a filtered table (`Prefer: count=exact`, parsed from `Content-Range`).
    public func restCount(table: String, queryItems: [URLQueryItem]) async throws -> Int {
        var items = queryItems
        items.append(URLQueryItem(name: "select", value: "*"))
        items.append(URLQueryItem(name: "limit", value: "1"))
        let url = Self.restURL(base: config.url, path: "rest/v1/\(table)", queryItems: items)
        let resp = try await send(
            method: "HEAD",
            url: url,
            extraHeaders: ["Prefer": "count=exact"],
            body: nil,
            requireAuth: true
        )
        guard let range = resp.headers.first(where: { $0.key.lowercased() == "content-range" })?.value,
              let slash = range.lastIndex(of: "/"),
              let total = Int(range[range.index(after: slash)...]), total >= 0
        else {
            throw SupabaseError.invalidResponse("missing Content-Range count for \(table)")
        }
        return total
    }

    /// Batched row counts returned by `public.sync_entity_counts(p_household_id, p_co_member_ids)`.
    public struct SyncEntityCounts: Sendable, Equatable {
        public let own: [String: Int]
        public let household: [String: Int]?

        public init(own: [String: Int], household: [String: Int]?) {
            self.own = own
            self.household = household
        }
    }

    /// Single-RPC alternative to 7-13 `HEAD count=exact` calls during delete reconciliation.
    /// Returns `nil` if the server returned an unrecognized shape (e.g. a mock or pre-migration server).
    public func syncEntityCounts(householdId: String?, coMemberIds: [String]) async throws -> SyncEntityCounts? {
        var payload: [String: Any] = [:]
        if let householdId, !householdId.isEmpty, !coMemberIds.isEmpty {
            payload["p_household_id"] = householdId
            payload["p_co_member_ids"] = coMemberIds
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await rpc("sync_entity_counts", jsonBody: body)
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ownRaw = root["own"] as? [String: Any]
        else {
            return nil
        }
        let own = Self.parseCountMap(ownRaw)
        guard !own.isEmpty else { return nil }
        let household: [String: Int]?
        if let hhRaw = root["household"] as? [String: Any] {
            household = Self.parseCountMap(hhRaw)
        } else {
            household = nil
        }
        return SyncEntityCounts(own: own, household: household)
    }

    private static func parseCountMap(_ raw: [String: Any]) -> [String: Int] {
        var out: [String: Int] = [:]
        out.reserveCapacity(raw.count)
        for (key, value) in raw {
            if value is Bool { continue }
            if let n = value as? Int, n >= 0 {
                out[key] = n
            } else if let num = value as? NSNumber, num.intValue >= 0 {
                out[key] = num.intValue
            }
        }
        return out
    }

    @discardableResult
    public func restInsert(table: String, jsonBody: Data, returnRepresentation: Bool = true) async throws -> Data {
        let url = Self.restURL(base: config.url, path: "rest/v1/\(table)", queryItems: [])
        let prefer = returnRepresentation ? "return=representation" : "return=minimal"
        let resp = try await send(
            method: "POST",
            url: url,
            extraHeaders: ["Prefer": prefer],
            body: jsonBody,
            requireAuth: true
        )
        return resp.body
    }

    public func restUpsert(table: String, jsonBody: Data, onConflict: String? = nil) async throws {
        let url = Self.restURL(
            base: config.url,
            path: "rest/v1/\(table)",
            queryItems: onConflict.map { [URLQueryItem(name: "on_conflict", value: $0)] } ?? []
        )
        _ = try await send(
            method: "POST",
            url: url,
            extraHeaders: ["Prefer": "resolution=merge-duplicates,return=minimal"],
            body: jsonBody,
            requireAuth: true
        )
    }

    public func restUpdate(table: String, filterQuery: [URLQueryItem], jsonBody: Data) async throws {
        let url = Self.restURL(base: config.url, path: "rest/v1/\(table)", queryItems: filterQuery)
        _ = try await send(
            method: "PATCH",
            url: url,
            extraHeaders: ["Prefer": "return=minimal"],
            body: jsonBody,
            requireAuth: true
        )
    }

    public func restDelete(table: String, filterQuery: [URLQueryItem]) async throws {
        let url = Self.restURL(base: config.url, path: "rest/v1/\(table)", queryItems: filterQuery)
        _ = try await send(
            method: "DELETE",
            url: url,
            extraHeaders: ["Prefer": "return=minimal"],
            body: nil,
            requireAuth: true
        )
    }

    // MARK: - Postgres RPCs

    @discardableResult
    public func rpc(_ name: String, jsonBody: Data) async throws -> Data {
        let url = config.url.appendingPathComponent("rest/v1/rpc/\(name)")
        let resp = try await send(method: "POST", url: url, body: jsonBody, requireAuth: true)
        return resp.body
    }

    // MARK: - Edge Functions (including binary MessagePack)

    public func invokeFunction(_ name: String, jsonBody: Data) async throws -> Data {
        let url = config.url.appendingPathComponent("functions/v1/\(name)")
        let resp = try await send(method: "POST", url: url, body: jsonBody, requireAuth: true)
        return resp.body
    }

    public func invokeFunction(_ name: String, jsonPayload: [String: String]) async throws -> Data {
        let body = try JSONEncoder().encode(jsonPayload)
        return try await invokeFunction(name, jsonBody: body)
    }

    // MARK: - Storage

    public func storageUpload(
        bucket: String,
        path: String,
        data: Data,
        contentType: String,
        upsert: Bool = true
    ) async throws {
        let url = storageObjectURL(route: "object", bucket: bucket, path: path)
        var headers = ["Content-Type": contentType]
        if upsert { headers["x-upsert"] = "true" }
        _ = try await send(method: "POST", url: url, extraHeaders: headers, body: data, requireAuth: true)
    }

    public func storageDownload(bucket: String, path: String) async throws -> Data {
        let url = storageObjectURL(route: "object/authenticated", bucket: bucket, path: path)
        let resp = try await send(method: "GET", url: url, body: nil, requireAuth: true)
        return resp.body
    }

    public func storageSignedURL(bucket: String, path: String, expiresIn: Int = 3600) async throws -> URL {
        let url = storageObjectURL(route: "object/sign", bucket: bucket, path: path)
        let body = try JSONSerialization.data(withJSONObject: ["expiresIn": expiresIn])
        let resp = try await send(method: "POST", url: url, body: body, requireAuth: true)
        guard let obj = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any],
              let signedPath = (obj["signedURL"] as? String) ?? (obj["signedUrl"] as? String),
              let signed = URLComponents(string: signedPath)
        else {
            throw SupabaseError.invalidResponse("Missing signedURL in storage response")
        }
        if let scheme = signed.scheme?.lowercased() {
            guard ["http", "https"].contains(scheme), signed.host != nil, let full = signed.url else {
                throw SupabaseError.invalidResponse("Invalid absolute storage URL")
            }
            return full
        }
        guard signed.host == nil, var base = URLComponents(url: config.url, resolvingAgainstBaseURL: false) else {
            throw SupabaseError.invalidResponse("Invalid relative storage URL")
        }
        let signedRoute = "/" + signed.percentEncodedPath.drop(while: { $0 == "/" })
        let storagePath = signedRoute.hasPrefix("/storage/v1/") ? signedRoute : "/storage/v1" + signedRoute
        guard storagePath.hasPrefix("/storage/v1/object/sign/") else {
            throw SupabaseError.invalidResponse("Unexpected signed storage route")
        }
        let basePath = base.percentEncodedPath
        base.percentEncodedPath = (basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath) + storagePath
        base.percentEncodedQuery = signed.percentEncodedQuery
        guard let resolved = base.url else { throw SupabaseError.invalidResponse("Invalid signed storage URL") }
        return resolved
    }

    private func storageObjectURL(route: String, bucket: String, path: String) -> URL {
        let objectPath = path.drop(while: { $0 == "/" })
        return config.url
            .appending(path: "storage/v1/\(route)", directoryHint: .notDirectory)
            .appending(component: bucket, directoryHint: .notDirectory)
            .appending(path: objectPath, directoryHint: .notDirectory)
    }

    // MARK: - Internal

    func send(
        method: String,
        url: URL,
        extraHeaders: [String: String] = [:],
        body: Data?,
        requireAuth: Bool
    ) async throws -> HTTPResponse {
        var headers: [String: String] = [
            "apikey": config.anonKey,
            "Content-Type": "application/json",
            "x-client-info": "cookyourbooks-swift/1.0",
        ]
        for (k, v) in extraHeaders { headers[k] = v }

        guard requireAuth else {
            return try await perform(HTTPRequest(method: method, url: url, headers: headers, body: body))
        }

        // Proactively refresh an expired / about-to-expire access token (e.g. a
        // Keychain-restored session from hours ago) before spending a request on a 401.
        let generation = Self.expectedSessionGeneration ?? sessionGeneration
        let requestSession = try await validSession()
        try checkSessionGeneration(generation)
        headers["Authorization"] = "Bearer \(requestSession.accessToken)"
        let response: HTTPResponse
        do {
            response = try await perform(HTTPRequest(method: method, url: url, headers: headers, body: body))
        } catch SupabaseError.httpError(statusCode: 401, _) {
            try checkSessionGeneration(generation)
            // A concurrent request may already have refreshed the rejected token.
            let retrySession: AuthSession
            if let current = session, current.accessToken != requestSession.accessToken {
                retrySession = try await validSession()
            } else {
                retrySession = try await refreshSession()
            }
            try checkSessionGeneration(generation)
            headers["Authorization"] = "Bearer \(retrySession.accessToken)"
            response = try await perform(HTTPRequest(method: method, url: url, headers: headers, body: body))
        }
        try checkSessionGeneration(generation)
        return response
    }

    private func checkSessionGeneration(_ generation: Int) throws {
        try Task.checkCancellation()
        guard sessionGeneration == generation else { throw CancellationError() }
    }

    private func perform(_ req: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let resp = try await transport.send(req)
        try Task.checkCancellation()
        guard (200..<300).contains(resp.statusCode) else {
            let msg = String(data: resp.body, encoding: .utf8) ?? ""
            throw SupabaseError.httpError(statusCode: resp.statusCode, message: msg)
        }
        return resp
    }

    private func parseAuthResponse(_ data: Data) throws -> AuthSession {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let accessToken = obj["access_token"] as? String,
              !accessToken.isEmpty,
              let refreshToken = obj["refresh_token"] as? String, !refreshToken.isEmpty
        else {
            throw SupabaseError.invalidResponse("Missing tokens in auth response")
        }
        let expiresIn = (obj["expires_in"] as? Double) ?? 3600
        let user = obj["user"] as? [String: Any]
        let claims = JWTClaims.parse(accessToken: accessToken)
        guard let userId = (user?["id"] as? String) ?? claims?.userId, !userId.isEmpty else {
            throw SupabaseError.invalidResponse("Missing account ID in auth response")
        }
        let email = (user?["email"] as? String) ?? claims?.email
        return AuthSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(expiresIn),
            userId: userId,
            email: email
        )
    }
}
