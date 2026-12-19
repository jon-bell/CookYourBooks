import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

// OAuth (PKCE) sign-in — the native equivalent of supabase-js
// `signInWithOAuth({ provider, options: { redirectTo } })` with
// `flowType: 'pkce'`:
//
//   1. Mint a high-entropy `code_verifier`, derive `code_challenge =
//      base64url(SHA256(verifier))` (RFC 7636 §4.2).
//   2. Open `GET /auth/v1/authorize?provider=…&redirect_to=…&code_challenge=…
//      &code_challenge_method=s256` in an `ASWebAuthenticationSession`.
//   3. GoTrue redirects to `redirect_to?code=<auth_code>` (or `?error=…`).
//   4. `POST /auth/v1/token?grant_type=pkce` with `{ auth_code, code_verifier }`.
//
// The hosted project must list `cookyourbooks://auth/callback` under
// Authentication → URL Configuration → Redirect URLs.

/// An OAuth identity provider enabled on the Supabase project.
public enum OAuthProvider: String, Sendable, Hashable, CaseIterable {
    case google
    case apple
}

/// Everything the host needs to drive one PKCE authorization round-trip.
public struct OAuthPKCERequest: Sendable, Hashable {
    public let provider: OAuthProvider
    /// The GoTrue `/auth/v1/authorize` URL to open in the web auth session.
    public let authorizeURL: URL
    /// Where GoTrue sends the browser back (`cookyourbooks://auth/callback`).
    public let redirectURL: URL
    /// Secret half of the PKCE pair — keep it in memory until the exchange.
    public let codeVerifier: String

    /// The scheme `ASWebAuthenticationSession` should intercept.
    public var callbackURLScheme: String { redirectURL.scheme ?? "cookyourbooks" }
}

public enum OAuthFlowError: Error, Sendable, Equatable, LocalizedError {
    /// The callback URL didn't target our redirect (scheme/host/path mismatch).
    case unexpectedCallback
    /// GoTrue (or the provider) redirected back with `error=…`.
    case provider(code: String, description: String?)
    /// The callback carried neither a `code` nor an `error`.
    case missingCode

    public var errorDescription: String? {
        switch self {
        case .unexpectedCallback:
            "The sign-in response didn't come back to CookYourBooks. Try again."
        case .provider(let code, let description):
            description?.nilIfBlank ?? "Sign-in failed (\(code))."
        case .missingCode:
            "The sign-in response was incomplete. Try again."
        }
    }
}

extension SupabaseClient {
    /// Default native OAuth redirect (registered as a `CFBundleURLSchemes` entry).
    public static let oauthCallbackURL = URL(string: "cookyourbooks://auth/callback")!

    // MARK: PKCE primitives

    /// 43-char base64url verifier from 32 CSPRNG bytes (RFC 7636 §4.1 allows 43…128).
    /// `SystemRandomNumberGenerator` is cryptographically secure on Apple
    /// platforms (`arc4random_buf`) and Linux (`getrandom`).
    public static func makePKCECodeVerifier() -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        return base64URLEncoded(Data(bytes))
    }

    /// `S256` challenge: `base64url(SHA256(ascii(verifier)))`, unpadded.
    public static func pkceCodeChallenge(for verifier: String) -> String {
        base64URLEncoded(sha256(Data(verifier.utf8)))
    }

    static func base64URLEncoded(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func sha256(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: data))
        #else
        return Data(PortableSHA256.hash([UInt8](data)))
        #endif
    }

    // MARK: Authorize URL

    /// Builds the `/auth/v1/authorize` request for `provider`. Pass a
    /// `codeVerifier` only in tests; production callers let it be minted.
    public nonisolated func makeOAuthRequest(
        provider: OAuthProvider,
        redirectTo: URL = SupabaseClient.oauthCallbackURL,
        scopes: String? = nil,
        codeVerifier: String? = nil
    ) -> OAuthPKCERequest {
        let verifier = codeVerifier ?? Self.makePKCECodeVerifier()
        var items = [
            URLQueryItem(name: "provider", value: provider.rawValue),
            URLQueryItem(name: "redirect_to", value: redirectTo.absoluteString),
        ]
        if let scopes = scopes?.nilIfBlank {
            items.append(URLQueryItem(name: "scopes", value: scopes))
        }
        // supabase-js sends the method lowercase; GoTrue parses it case-insensitively.
        items.append(URLQueryItem(name: "code_challenge", value: Self.pkceCodeChallenge(for: verifier)))
        items.append(URLQueryItem(name: "code_challenge_method", value: "s256"))
        let url = Self.restURL(base: config.url, path: "auth/v1/authorize", queryItems: items)
        return OAuthPKCERequest(provider: provider, authorizeURL: url, redirectURL: redirectTo, codeVerifier: verifier)
    }

    /// Extracts the `code` from GoTrue's redirect, surfacing `error` /
    /// `error_description` (query or fragment, as GoTrue may use either).
    public static func oauthAuthCode(
        fromCallback url: URL,
        expectedRedirect: URL = SupabaseClient.oauthCallbackURL
    ) throws -> String {
        guard url.scheme?.lowercased() == expectedRedirect.scheme?.lowercased(),
              url.host?.lowercased() == expectedRedirect.host?.lowercased(),
              normalizedPath(url) == normalizedPath(expectedRedirect)
        else { throw OAuthFlowError.unexpectedCallback }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var params: [String: String] = [:]
        if let fragment = components?.percentEncodedFragment, !fragment.isEmpty {
            var frag = URLComponents()
            frag.percentEncodedQuery = fragment
            for item in frag.queryItems ?? [] { params[item.name] = item.value }
        }
        for item in components?.queryItems ?? [] { params[item.name] = item.value }

        if let error = params["error"]?.nilIfBlank ?? params["error_code"]?.nilIfBlank {
            throw OAuthFlowError.provider(code: error, description: params["error_description"])
        }
        guard let code = params["code"]?.nilIfBlank else { throw OAuthFlowError.missingCode }
        return code
    }

    private static func normalizedPath(_ url: URL) -> String {
        let path = url.path
        return path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
    }

    // MARK: Token exchange

    /// `POST /auth/v1/token?grant_type=pkce` — trades the one-time `auth_code`
    /// for a session and installs it on this client.
    @discardableResult
    public func exchangeCodeForSession(authCode: String, codeVerifier: String) async throws -> AuthSession {
        let generation = sessionGeneration
        let url = Self.restURL(
            base: config.url, path: "auth/v1/token",
            queryItems: [URLQueryItem(name: "grant_type", value: "pkce")]
        )
        let body = try JSONSerialization.data(withJSONObject: [
            "auth_code": authCode,
            "code_verifier": codeVerifier,
        ])
        let resp = try await send(method: "POST", url: url, body: body, requireAuth: false)
        try Task.checkCancellation()
        guard sessionGeneration == generation else { throw CancellationError() }
        let newSession = try Self.parseOAuthSession(resp.body)
        setSession(newSession)
        return newSession
    }

    /// Convenience: parse the callback and exchange in one step.
    @discardableResult
    public func completeOAuth(callbackURL: URL, request: OAuthPKCERequest) async throws -> AuthSession {
        let code = try Self.oauthAuthCode(fromCallback: callbackURL, expectedRedirect: request.redirectURL)
        return try await exchangeCodeForSession(authCode: code, codeVerifier: request.codeVerifier)
    }

    static func parseOAuthSession(_ data: Data) throws -> AuthSession {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let accessToken = obj["access_token"] as? String, !accessToken.isEmpty,
              let refreshToken = obj["refresh_token"] as? String, !refreshToken.isEmpty
        else { throw SupabaseError.invalidResponse("Missing tokens in auth response") }
        let expiresIn = (obj["expires_in"] as? Double) ?? 3600
        let user = obj["user"] as? [String: Any]
        let claims = JWTClaims.parse(accessToken: accessToken)
        guard let userId = (user?["id"] as? String) ?? claims?.userId, !userId.isEmpty else {
            throw SupabaseError.invalidResponse("Missing account ID in auth response")
        }
        return AuthSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(expiresIn),
            userId: userId,
            email: (user?["email"] as? String) ?? claims?.email
        )
    }
}

private extension String {
    var nilIfBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}

// MARK: - Portable SHA-256 (Linux CI, where CryptoKit is unavailable)

/// FIPS 180-4 SHA-256. Only compiled into the hash path when CryptoKit is
/// missing, but always built so the RFC 7636 vector test covers it everywhere.
enum PortableSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hash(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        var data = message
        let bitLength = UInt64(message.count) &* 8
        data.append(0x80)
        while data.count % 64 != 56 { data.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift))) }

        var w = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: data.count, by: 64) {
            for i in 0..<16 {
                let j = chunk + i * 4
                w[i] = UInt32(data[j]) << 24 | UInt32(data[j + 1]) << 16 | UInt32(data[j + 2]) << 8 | UInt32(data[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1
                d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
            h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
        }
        return h.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> UInt32(24 - $0 * 8)) } }
    }

    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
}
