import CookYourBooksSync
import CryptoKit
import Foundation
import Security

enum AuthNonce {
    static func make() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { buffer in
            guard let address = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, address)
        }
        guard status == errSecSuccess else { throw PasswordRecoveryError.secureStorage }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

enum PasswordRecoveryError: LocalizedError {
    case secureStorage
    case invalidLink

    var errorDescription: String? {
        switch self {
        case .secureStorage: "The app couldn't prepare a secure sign-in request. Try again."
        case .invalidLink: "This reset link has expired or was requested on another device. Request a new link here."
        }
    }
}

struct PasswordRecoveryGrant: Decodable, Identifiable, Sendable {
    let accessToken: String
    let id = UUID()

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
    }
}

struct PasswordRecovery {
    static let redirectURL = "cookyourbooks://auth/recovery"
    let config: SupabaseConfig
    private let transport = URLSessionHTTPTransport()

    func sendLink(email: String) async throws {
        let verifier = try AuthNonce.make()
        let digest = SHA256.hash(data: Data(verifier.utf8))
        try store(verifier)
        _ = try await request(
            "POST", "recover",
            query: [URLQueryItem(name: "redirect_to", value: Self.redirectURL)],
            payload: ["email": email, "code_challenge": AuthNonce.base64URL(Data(digest)), "code_challenge_method": "s256"]
        )
    }

    static func handles(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "cookyourbooks"
            && url.host?.lowercased() == "auth"
            && url.path.lowercased() == "/recovery"
    }

    func exchange(_ url: URL) async throws -> PasswordRecoveryGrant {
        guard Self.handles(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PasswordRecoveryError.invalidLink
        }

        // Primary flow: PKCE (`?code=...`) with the verifier stored in Keychain when this
        // device requested the reset link.
        if let code = components.queryItems?.first(where: { $0.name == "code" })?.value, !code.isEmpty {
            guard let verifier = loadVerifier() else {
                throw PasswordRecoveryError.invalidLink
            }
            let data = try await request(
                "POST", "token", query: [URLQueryItem(name: "grant_type", value: "pkce")],
                payload: ["auth_code": code, "code_verifier": verifier]
            )
            _ = SecItemDelete(keychainQuery as CFDictionary)
            return try JSONDecoder().decode(PasswordRecoveryGrant.self, from: data)
        }

        // Fallback flow: implicit recovery links (`#access_token=...&type=recovery`),
        // e.g. generated from Supabase Dashboard or redirected from another device.
        if let fragment = components.percentEncodedFragment, !fragment.isEmpty {
            var fragComponents = URLComponents()
            fragComponents.percentEncodedQuery = fragment
            let items = fragComponents.queryItems ?? []
            let type = items.first(where: { $0.name == "type" })?.value
            let token = items.first(where: { $0.name == "access_token" })?.value
            if type == "recovery", let token, !token.isEmpty {
                return PasswordRecoveryGrant(accessToken: token)
            }
        }

        throw PasswordRecoveryError.invalidLink
    }

    func updatePassword(_ password: String, grant: PasswordRecoveryGrant) async throws {
        _ = try await request("PUT", "user", payload: ["password": password], bearer: grant.accessToken)
        _ = try? await request(
            "POST", "logout", query: [URLQueryItem(name: "scope", value: "local")],
            payload: [:], bearer: grant.accessToken
        )
    }

    private func request(
        _ method: String, _ path: String, query: [URLQueryItem] = [], payload: [String: String], bearer: String? = nil
    ) async throws -> Data {
        let url = SupabaseClient.restURL(base: config.url, path: "auth/v1/\(path)", queryItems: query)
        var headers = ["apikey": config.anonKey, "Content-Type": "application/json"]
        if let bearer { headers["Authorization"] = "Bearer \(bearer)" }
        let result = try await transport.send(HTTPRequest(
            method: method, url: url, headers: headers, body: try JSONEncoder().encode(payload)
        ))
        guard (200..<300).contains(result.statusCode) else {
            throw SupabaseError.httpError(statusCode: result.statusCode, message: String(decoding: result.body, as: UTF8.self))
        }
        return result.body
    }

    private var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.cookyourbooks.password-recovery",
            kSecAttrAccount as String: config.url.absoluteString,
        ]
    }

    private func store(_ verifier: String) throws {
        let attributes = [kSecValueData as String: Data(verifier.utf8)]
        let status = SecItemUpdate(keychainQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = keychainQuery
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item[kSecValueData as String] = Data(verifier.utf8)
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw PasswordRecoveryError.secureStorage }
        } else if status != errSecSuccess {
            throw PasswordRecoveryError.secureStorage
        }
    }

    private func loadVerifier() -> String? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
