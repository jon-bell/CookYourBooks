import CookYourBooksSync
import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

// Small cross-platform helpers shared by the Settings + Household screens.

enum SettingsPasteboard {
    @MainActor
    static func copy(_ string: String) {
        #if os(iOS)
        UIPasteboard.general.string = string
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }
}

extension View {
    /// `.navigationBarTitleDisplayMode(.inline)` on iOS; a no-op on macOS.
    @ViewBuilder
    func settingsInlineTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// Disables autocapitalization / autocorrection for tokens, keys, URLs, slugs.
    @ViewBuilder
    func settingsPlainInput() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self.autocorrectionDisabled()
        #endif
    }

    /// Numeric keyboard on iOS.
    @ViewBuilder
    func settingsDecimalInput() -> some View {
        #if os(iOS)
        self.keyboardType(.decimalPad)
        #else
        self
        #endif
    }
}

/// Inline error / status message row.
struct SettingsMessage: View {
    enum Kind { case error, success, info }
    let text: String
    var kind: Kind = .error

    var body: some View {
        Label {
            Text(text).font(.callout).textSelection(.enabled)
        } icon: {
            Image(systemName: icon)
        }
        .foregroundStyle(color)
    }

    private var icon: String {
        switch kind {
        case .error: "exclamationmark.triangle.fill"
        case .success: "checkmark.circle.fill"
        case .info: "info.circle"
        }
    }

    private var color: Color {
        switch kind {
        case .error: .red
        case .success: .green
        case .info: .secondary
        }
    }
}

enum SettingsFormat {
    static func usd(micros: Int64) -> String {
        let dollars = Double(micros) / 1_000_000
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        f.maximumFractionDigits = dollars != 0 && abs(dollars) < 0.01 ? 4 : 2
        f.minimumFractionDigits = 2
        return f.string(from: NSNumber(value: dollars)) ?? String(format: "$%.2f", dollars)
    }

    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func count(_ n: Int64) -> String {
        n.formatted(.number)
    }

    /// Relative-ish timestamp for a PostgREST `timestamptz` string.
    static func timestamp(_ raw: String) -> String {
        guard let date = parseSupabaseTimestamp(raw) else { return raw }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func relative(_ raw: String) -> String {
        guard let date = parseSupabaseTimestamp(raw) else { return raw }
        return date.formatted(.relative(presentation: .named))
    }
}

/// Build/device facts used by feedback diagnostics.
enum AppBuildInfo {
    static var release: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        return "\(version) (\(build))"
    }

    /// Free-text `feedback_reports.platform` value for the native app.
    static var platform: String {
        #if os(iOS)
        "native-ios"
        #elseif os(macOS)
        "native-macos"
        #else
        "native"
        #endif
    }
}

/// Web base URL for links that must open on any device (invite links).
enum WebLinks {
    static let base = URL(string: "https://cookyourbooks.app")!

    static func householdInvite(token: String) -> URL {
        var comps = URLComponents(url: base.appendingPathComponent("household/join"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        return comps.url!
    }

    static func appHouseholdInvite(token: String) -> URL {
        var comps = URLComponents()
        comps.scheme = "cookyourbooks"
        comps.host = "household"
        comps.path = "/join"
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        return comps.url!
    }

    /// Accepts a bare token or any pasted invite link (`…?token=` / `…?code=`).
    static func extractInviteToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comps = URLComponents(string: trimmed),
           let token = comps.queryItems?.first(where: { $0.name == "token" || $0.name == "code" })?.value,
           !token.isEmpty {
            return token
        }
        return trimmed
    }
}
