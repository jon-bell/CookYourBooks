import Foundation

/// Typed deep-link routes for `cookyourbooks://…` and
/// `https://cookyourbooks.app/…` URLs, mirroring the web router:
///
/// | URL                                         | Route                         |
/// | ------------------------------------------- | ----------------------------- |
/// | `/household/join?token=…` (or `code=`)      | `.householdInvite(token)`     |
/// | `/r/<recipe-uuid>`                          | `.sharedRecipe(id)`           |
/// | `/collections/<id>`                         | `.collection(id)`             |
/// | `/collections/<id>/recipes/<recipe-id>`     | `.recipe(collectionId:recipeId:)` |
/// | `/share?type=<mime>&url=…[&url=…]`          | `.share(mimeType:values:)`    |
///
/// `cookyourbooks://auth/*` (OAuth callback, password recovery) is
/// deliberately *not* a `DeepLinkRoute`: `ASWebAuthenticationSession` handles
/// OAuth callbacks and `AppModel.handleDeepLink` stages `cookyourbooks://auth/recovery`
/// for `RootView` directly.
///
/// Parsing is pure and side-effect free so `AppModel.handleDeepLink` can
/// `switch` over the result. Share payload validation (app-group file
/// containment, link vs. text) stays in `AppModel`, which owns that policy.
enum DeepLinkRoute: Hashable, Sendable {
    case householdInvite(String)
    case sharedRecipe(String)
    case collection(String)
    case recipe(collectionId: String, recipeId: String)
    /// Raw `/share` parameters: the `type` MIME (defaults to `text/plain`)
    /// and every `url` value in order.
    case share(mimeType: String, values: [String])

    static let webHost = "cookyourbooks.app"
    static let appScheme = "cookyourbooks"

    /// Returns nil for URLs that aren't ours or don't name a known route.
    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased()
        else { return nil }
        let host = components.host?.lowercased()
        // Keep the original case of path *values* (ids/tokens); compare keywords lowercased.
        let rawPath = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let segments: [String]
        switch scheme {
        case Self.appScheme:
            segments = (host.map { [$0] } ?? []) + rawPath
        case "https" where (host == Self.webHost || host == "www.\(Self.webHost)")
            && components.user == nil && components.password == nil && components.port == nil:
            segments = rawPath
        default:
            return nil
        }
        let keywords = segments.map { $0.lowercased() }
        let query = components.queryItems ?? []
        func param(_ names: String...) -> String? {
            for name in names {
                if let value = query.first(where: { $0.name == name })?.value?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                    return value
                }
            }
            return nil
        }

        switch keywords.first {
        case "household" where keywords.count == 2 && keywords[1] == "join":
            guard let token = param("token", "code") else { return nil }
            self = .householdInvite(token)
        case "r" where segments.count == 2:
            let id = segments[1].lowercased()
            guard Self.isUUID(id) else { return nil }
            self = .sharedRecipe(id)
        case "collections" where segments.count == 2:
            guard Self.isSafeId(segments[1]) else { return nil }
            self = .collection(segments[1])
        case "collections" where segments.count == 4 && keywords[2] == "recipes":
            guard Self.isSafeId(segments[1]), Self.isSafeId(segments[3]) else { return nil }
            self = .recipe(collectionId: segments[1], recipeId: segments[3])
        case "share" where segments.count == 1:
            let values = query.filter { $0.name == "url" }.compactMap(\.value)
            guard let first = values.first, !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            self = .share(mimeType: param("type")?.lowercased() ?? "text/plain", values: values)
        default:
            return nil
        }
    }

    /// Canonical web URL for sharing a recipe (`/r/:recipeId`).
    static func sharedRecipeURL(recipeId: String) -> URL {
        URL(string: "https://\(webHost)/r/\(recipeId.lowercased())")!
    }

    /// `UUID_RE` from `SharedRecipePage.tsx`.
    static func isUUID(_ value: String) -> Bool {
        value.range(
            of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#,
            options: .regularExpression
        ) != nil
    }

    /// Ids are UUIDs server-side, but local-only rows may use other opaque
    /// strings; accept any short token without path/query metacharacters.
    private static func isSafeId(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 64
            && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
    }
}

/// Small helper the app shell can hold to stage a parsed route until the UI
/// is ready (e.g. until sign-in finishes), then hand it off exactly once.
struct DeepLinkRouter: Sendable {
    private(set) var pending: DeepLinkRoute?

    /// Parses and stages `url`; returns the route (nil if unrecognized).
    @discardableResult
    mutating func receive(_ url: URL) -> DeepLinkRoute? {
        guard let route = DeepLinkRoute(url: url) else { return nil }
        pending = route
        return route
    }

    /// Returns and clears the staged route.
    mutating func consume() -> DeepLinkRoute? {
        defer { pending = nil }
        return pending
    }

    /// Routes that make sense without an account: a shared recipe can be
    /// viewed signed out (RLS admits public collections). Everything else
    /// waits for a session.
    static func requiresSession(_ route: DeepLinkRoute) -> Bool {
        if case .sharedRecipe = route { return false }
        return true
    }
}
