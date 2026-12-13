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
        let dollars = Decimal(micros) / 1_000_000
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        f.maximumFractionDigits = micros != 0 && micros.magnitude < 10_000 ? 6 : 2
        f.minimumFractionDigits = 2
        return f.string(from: NSDecimalNumber(decimal: dollars)) ?? "$\(dollars)"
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

/// Invite links open the web join page on any device.
enum WebLinks {
    static func householdInvite(token: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "cookyourbooks.app"
        parts.path = "/household/join"
        parts.queryItems = [URLQueryItem(name: "token", value: token)]
        return parts.url
    }
}

extension AppModel {
    /// A concurrent request to sync is ignored by AppModel while a cycle runs.
    func waitForCurrentSync() async throws {
        while isSyncing {
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
