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
            url: url.appendingPathComponent("storage/v1/render/image/public/covers/\(path)"),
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
        self.session = newSession
    }

    public func setSessionRefreshHandler(_ handler: (@Sendable (AuthSession) -> Void)?) {
        self.onSessionRefreshed = handler
    }

    /// Returns a session whose access token is not about to expire, refreshing first if needed.
    public func validSession() async throws -> AuthSession {
        guard let current = session else { throw SupabaseError.unauthenticated }
        if current.expiresAt.timeIntervalSinceNow > Self.refreshLeewaySeconds {
            return current
        }
        return try await refreshSession()
    }

    // MARK: - Auth

    public func signInWithPassword(email: String, password: String) async throws -> AuthSession {
        let url = config.url.appendingPathComponent("auth/v1/token")
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "grant_type", value: "password")]
        let body = try JSONSerialization.data(withJSONObject: ["email": email, "password": password])
        let resp = try await send(method: "POST", url: comps.url!, body: body, requireAuth: false)
        let session = try parseAuthResponse(resp.body)
        self.session = session
        return session
    }

    public func signInWithApple(idToken: String, nonce: String? = nil) async throws -> AuthSession {
        let url = config.url.appendingPathComponent("auth/v1/token")
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "grant_type", value: "id_token")]
        var payload: [String: Any] = ["provider": "apple", "id_token": idToken]
        if let nonce { payload["nonce"] = nonce }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let resp = try await send(method: "POST", url: comps.url!, body: body, requireAuth: false)
        let session = try parseAuthResponse(resp.body)
        self.session = session
        return session
    }

    public func refreshSession() async throws -> AuthSession {
        if let inFlight = refreshTask {
            return try await inFlight.value
        }
        guard let current = session else { throw SupabaseError.unauthenticated }
        guard !current.refreshToken.isEmpty else { throw SupabaseError.unauthenticated }
        let url = config.url.appendingPathComponent("auth/v1/token")
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "grant_type", value: "refresh_token")]
        let body = try JSONSerialization.data(withJSONObject: ["refresh_token": current.refreshToken])
        let refreshURL = comps.url!
        let task = Task<AuthSession, Error> {
            let resp = try await self.send(method: "POST", url: refreshURL, body: body, requireAuth: false)
            return try self.parseAuthResponse(resp.body)
        }
        refreshTask = task
        defer { refreshTask = nil }
        let refreshed = try await task.value
        self.session = refreshed
        onSessionRefreshed?(refreshed)
        return refreshed
    }

    public func signUp(email: String, password: String) async throws -> AuthSession? {
        let url = config.url.appendingPathComponent("auth/v1/signup")
        let body = try JSONSerialization.data(withJSONObject: ["email": email, "password": password])
        let resp = try await send(method: "POST", url: url, body: body, requireAuth: false)
        // When email confirmation is enabled, Supabase returns a user object with no access_token.
        if let session = try? parseAuthResponse(resp.body) {
            self.session = session
            return session
        }
        return nil
    }

    public func resetPasswordForEmail(_ email: String) async throws {
        let url = config.url.appendingPathComponent("auth/v1/recover")
        let body = try JSONSerialization.data(withJSONObject: ["email": email])
        _ = try await send(method: "POST", url: url, body: body, requireAuth: false)
    }

    public func signOut() async {
        if session != nil {
            let url = config.url.appendingPathComponent("auth/v1/logout")
            _ = try? await send(method: "POST", url: url, body: nil, requireAuth: true)
        }
        session = nil
    }

    // MARK: - PostgREST

    /// Builds a PostgREST URL. `URLComponents` leaves `+` unescaped in query values,
    /// but PostgREST (like any form decoder) reads a literal `+` as a space — which
    /// mangles timestamp filters such as `updated_at.gt.2026-07-08T12:00:00+00:00`.
    /// Escape it explicitly, as supabase-swift does.
    public static func restURL(base: URL, path: String, queryItems: [URLQueryItem]) -> URL {
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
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
        guard let range = resp.headers["content-range"],
              let total = range.split(separator: "/").last.flatMap({ Int($0) })
        else {
            throw SupabaseError.invalidResponse("missing Content-Range count for \(table)")
        }
        return total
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
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = config.url.appendingPathComponent("storage/v1/object/\(bucket)/\(cleanPath)")
        var headers = ["Content-Type": contentType]
        if upsert { headers["x-upsert"] = "true" }
        _ = try await send(method: "POST", url: url, extraHeaders: headers, body: data, requireAuth: true)
    }

    public func storageDownload(bucket: String, path: String) async throws -> Data {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = config.url.appendingPathComponent("storage/v1/object/authenticated/\(bucket)/\(cleanPath)")
        let resp = try await send(method: "GET", url: url, body: nil, requireAuth: true)
        return resp.body
    }

    public func storageSignedURL(bucket: String, path: String, expiresIn: Int = 3600) async throws -> URL {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = config.url.appendingPathComponent("storage/v1/object/sign/\(bucket)/\(cleanPath)")
        let body = try JSONSerialization.data(withJSONObject: ["expiresIn": expiresIn])
        let resp = try await send(method: "POST", url: url, body: body, requireAuth: true)
        guard let obj = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any],
              let signedPath = (obj["signedURL"] as? String) ?? (obj["signedUrl"] as? String)
        else {
            throw SupabaseError.invalidResponse("Missing signedURL in storage response")
        }
        if signedPath.hasPrefix("http://") || signedPath.hasPrefix("https://"), let full = URL(string: signedPath) {
            return full
        }
        let normalized = signedPath.hasPrefix("/storage/v1") ? signedPath : "/storage/v1\(signedPath.hasPrefix("/") ? "" : "/")\(signedPath)"
        guard let resolved = URL(string: normalized, relativeTo: config.url)?.absoluteURL else {
            throw SupabaseError.invalidResponse("Invalid signedURL: \(signedPath)")
        }
        return resolved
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
        var token = try await validSession().accessToken
        headers["Authorization"] = "Bearer \(token)"
        do {
            return try await perform(HTTPRequest(method: method, url: url, headers: headers, body: body))
        } catch SupabaseError.httpError(statusCode: 401, _) {
            // Token revoked or clock skew made our expiry estimate wrong: refresh once and retry.
            token = try await refreshSession().accessToken
            headers["Authorization"] = "Bearer \(token)"
            return try await perform(HTTPRequest(method: method, url: url, headers: headers, body: body))
        }
    }

    private func perform(_ req: HTTPRequest) async throws -> HTTPResponse {
        let resp = try await transport.send(req)
        guard (200..<300).contains(resp.statusCode) else {
            let msg = String(data: resp.body, encoding: .utf8) ?? ""
            throw SupabaseError.httpError(statusCode: resp.statusCode, message: msg)
        }
        return resp
    }

    private func parseAuthResponse(_ data: Data) throws -> AuthSession {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let accessToken = obj["access_token"] as? String,
              let refreshToken = obj["refresh_token"] as? String
        else {
            throw SupabaseError.invalidResponse("Missing tokens in auth response")
        }
        let expiresIn = (obj["expires_in"] as? Double) ?? 3600
        let user = obj["user"] as? [String: Any]
        let userId = (user?["id"] as? String) ?? JWTClaims.parse(accessToken: accessToken)?.userId ?? ""
        let email = (user?["email"] as? String) ?? JWTClaims.parse(accessToken: accessToken)?.email
        return AuthSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(expiresIn),
            userId: userId,
            email: email
        )
    }
}
