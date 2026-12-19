import AuthenticationServices
import CookYourBooksSync
import CryptoKit
import SwiftUI

struct AuthView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case signIn = "Sign In"
        case signUp = "Create Account"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var mode: Mode = .signIn
    @State private var email = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var infoMessage: String?
    @State private var showingForgotPassword = false
    @State private var recoveryGrant: PasswordRecoveryGrant?
    @State private var appleNonce: String?
    @State private var authorizingApple = false
    @State private var authorizingGoogle = false
    @FocusState private var focus: Field?

    private enum Field: Hashable { case email, password, confirmation }
    private var credentialsLocked: Bool { isBusy || authorizingApple || authorizingGoogle }
    private var recovery: PasswordRecovery { PasswordRecovery(config: model.supabaseClient.config) }

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        guard !credentialsLocked, Self.validEmail(trimmedEmail), !password.isEmpty else { return false }
        if mode == .signUp { return password.count >= 6 && password == confirmPassword }
        return true
    }

    /// User-driven mode switches clear stale feedback; programmatic switches
    /// (e.g. back to Sign In after a confirmation email) keep it.
    private var userModeBinding: Binding<Mode> {
        Binding(
            get: { mode },
            set: { newValue in
                mode = newValue
                password = ""
                confirmPassword = ""
                errorMessage = nil
                infoMessage = nil
            }
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                header

                Picker("Mode", selection: userModeBinding) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 340)
                .disabled(credentialsLocked)

                credentialsForm

                SignInWithAppleButton(mode == .signIn ? .signIn : .signUp) { request in
                    startAppleSignIn(request)
                } onCompletion: { result in
                    handleAppleSignIn(result)
                }
                .frame(maxWidth: 340, minHeight: 44, maxHeight: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .disabled(credentialsLocked)

                googleButton

                Button("Continue Offline (Local Library)") {
                    isBusy = true
                    Task {
                        defer { isBusy = false }
                        await model.continueOffline()
                    }
                }
                .buttonStyle(.plain)
                .disabled(credentialsLocked)
                .foregroundStyle(.secondary)
                .font(.footnote)
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showingForgotPassword) {
            ForgotPasswordSheet(initialEmail: trimmedEmail, recovery: recovery) { sentTo in
                infoMessage = "If an account exists for \(sentTo), a password reset link is on its way. Check your inbox."
                errorMessage = nil
            }
        }
        .sheet(item: $recoveryGrant) { grant in
            NewPasswordSheet(recovery: recovery, grant: grant) {
                mode = .signIn
                password = ""
                confirmPassword = ""
                infoMessage = "Your password was updated. Sign in with your new password."
                focus = .email
            }
        }
        .onOpenURL { url in
            guard PasswordRecovery.handles(url), !credentialsLocked, recoveryGrant == nil else { return }
            isBusy = true
            errorMessage = nil
            infoMessage = nil
            Task {
                defer { isBusy = false }
                do {
                    recoveryGrant = try await recovery.exchange(url)
                    showingForgotPassword = false
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
        .onChange(of: email) { _, _ in errorMessage = nil }
        .onChange(of: password) { _, _ in errorMessage = nil }
        .onChange(of: confirmPassword) { _, _ in errorMessage = nil }
    }

    private var googleButton: some View {
        Button(action: signInWithGoogle) {
            HStack(spacing: 8) {
                if authorizingGoogle {
                    ProgressView().controlSize(.small)
                } else {
                    Text("G")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.blue)
                }
                Text("Continue with Google")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.primary)
            }
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.35), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 340)
        .disabled(credentialsLocked)
        .accessibilityLabel("Continue with Google")
    }

    private var header: some View {
        VStack(spacing: 8) {
            Image(systemName: "books.vertical.fill")
                .font(.system(size: 52))
                .foregroundStyle(.orange)
            Text("CookYourBooks")
                .font(.largeTitle.bold())
            Text(mode == .signIn ? "Your cookbooks, fast & offline-first." : "Create an account to sync your library everywhere.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var credentialsForm: some View {
        VStack(spacing: 12) {
            Group {
                TextField("Email", text: $email)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .email)
                    .submitLabel(.next)
                    #if os(iOS)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                    #endif
                    .onSubmit { focus = .password }

                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .password)
                    .submitLabel(mode == .signUp ? .next : .go)
                    #if os(iOS)
                    .textContentType(mode == .signUp ? .newPassword : .password)
                    #endif
                    .onSubmit {
                        if mode == .signUp { focus = .confirmation } else { submit() }
                    }

                if mode == .signUp {
                    SecureField("Confirm Password", text: $confirmPassword)
                        .textFieldStyle(.roundedBorder)
                        .focused($focus, equals: .confirmation)
                        .submitLabel(.go)
                        #if os(iOS)
                        .textContentType(.newPassword)
                        #endif
                        .onSubmit { submit() }
                    if !password.isEmpty && password.count < 6 {
                        hint("Passwords must be at least 6 characters.")
                    } else if !confirmPassword.isEmpty && confirmPassword != password {
                        hint("Passwords don't match.")
                    }
                }
            }
            .disabled(credentialsLocked)

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            if let infoMessage {
                Label(infoMessage, systemImage: "envelope.badge")
                    .font(.footnote)
                    .foregroundStyle(.green)
                    .multilineTextAlignment(.center)
            }

            Button(action: submit) {
                Group {
                    if isBusy {
                        ProgressView()
                    } else {
                        Text(mode == .signIn ? "Sign In" : "Create Account")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(!canSubmit)
            .keyboardShortcut(.defaultAction)

            if mode == .signIn {
                Button("Forgot password?") {
                    errorMessage = nil
                    infoMessage = nil
                    showingForgotPassword = true
                }
                    .disabled(credentialsLocked)
                    .buttonStyle(.plain)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: 340)
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func submit() {
        guard canSubmit else { return }
        isBusy = true
        errorMessage = nil
        infoMessage = nil
        let submittedEmail = trimmedEmail
        let submittedMode = mode
        let submittedPassword = password
        focus = nil
        Task {
            defer { isBusy = false }
            do {
                switch submittedMode {
                case .signIn:
                    try await model.signIn(email: submittedEmail, password: submittedPassword)
                case .signUp:
                    let signedIn = try await model.signUp(email: submittedEmail, password: submittedPassword)
                    if !signedIn {
                        mode = .signIn
                        password = ""
                        confirmPassword = ""
                        infoMessage = "Almost there! We sent a confirmation link to \(submittedEmail). Open it, then sign in here."
                    }
                }
            } catch {
                errorMessage = Self.friendly(error)
            }
        }
    }

    static func friendly(_ error: any Error) -> String {
        let raw = error.localizedDescription
        let lower = raw.lowercased()
        if lower.contains("invalid login credentials") || lower.contains("invalid_grant") {
            return "That email and password don't match. Try again or reset your password."
        }
        if lower.contains("email not confirmed") {
            return "Please confirm your email first — check your inbox for the link."
        }
        if lower.contains("already registered") || lower.contains("user_already_exists") {
            return "An account with that email already exists. Try signing in."
        }
        return raw
    }

    static func validEmail(_ input: String) -> Bool {
        let parts = input.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty } && !input.contains(where: \.isWhitespace)
    }

    /// Google OAuth via GoTrue's PKCE flow in an `ASWebAuthenticationSession`
    /// (works on iOS and macOS). The callback (`cookyourbooks://auth/callback`)
    /// is intercepted by the session itself, so it never reaches `onOpenURL`.
    private func signInWithGoogle() {
        guard !credentialsLocked else { return }
        authorizingGoogle = true
        errorMessage = nil
        infoMessage = nil
        focus = nil
        let request = model.supabaseClient.makeOAuthRequest(provider: .google)
        let session = webAuthenticationSession
        // Claimed before the browser opens: any sign-in / sign-out / offline switch that
        // finishes meanwhile (e.g. from another macOS window) supersedes this callback.
        let attempt = model.beginExternalAuthAttempt()
        Task {
            defer { authorizingGoogle = false }
            do {
                let callback: URL
                if #available(iOS 17.4, macOS 14.4, *) {
                    callback = try await session.authenticate(
                        using: request.authorizeURL,
                        callback: .customScheme(request.callbackURLScheme),
                        preferredBrowserSession: .shared,
                        additionalHeaderFields: [:]
                    )
                } else {
                    callback = try await session.authenticate(
                        using: request.authorizeURL,
                        callbackURLScheme: request.callbackURLScheme,
                        preferredBrowserSession: .shared
                    )
                }
                let code = try SupabaseClient.oauthAuthCode(fromCallback: callback, expectedRedirect: request.redirectURL)
                try await model.signInWithGoogle(authCode: code, codeVerifier: request.codeVerifier, attempt: attempt)
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                return
            } catch is CancellationError {
                return
            } catch {
                errorMessage = Self.friendly(error)
            }
        }
    }

    private func startAppleSignIn(_ request: ASAuthorizationAppleIDRequest) {
        authorizingApple = true
        errorMessage = nil
        infoMessage = nil
        focus = nil
        do {
            let nonce = try AuthNonce.make()
            appleNonce = nonce
            request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
            request.requestedScopes = [.email]
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func handleAppleSignIn(_ result: Result<ASAuthorization, Error>) {
        authorizingApple = false
        let nonce = appleNonce
        appleNonce = nil
        guard let nonce else { return }

        switch result {
        case .success(let auth):
            guard let credential = auth.credential as? ASAuthorizationAppleIDCredential,
                  let tokenData = credential.identityToken,
                  let idToken = String(data: tokenData, encoding: .utf8)
            else {
                errorMessage = "Could not read Apple identity token."
                return
            }
            isBusy = true
            Task {
                defer { isBusy = false }
                do {
                    try await model.signInWithApple(idToken: idToken, nonce: nonce)
                } catch {
                    errorMessage = Self.friendly(error)
                }
            }
        case .failure(let error):
            if let authError = error as? ASAuthorizationError, authError.code == .canceled { return }
            errorMessage = error.localizedDescription
        }
    }

}

private struct ForgotPasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    let initialEmail: String
    let recovery: PasswordRecovery
    let onSent: (String) -> Void

    @State private var email = ""
    @State private var isBusy = false
    @State private var errorMessage: String?

    private var trimmed: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Email", text: $email)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                        .disabled(isBusy)
                        .onSubmit(send)
                } footer: {
                    Text("Open the email link on this device to choose a new password.")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).font(.footnote)
                    }
                }
            }
            .navigationTitle("Reset Password")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isBusy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isBusy {
                        ProgressView()
                    } else {
                        Button("Send Link") { send() }
                            .disabled(!AuthView.validEmail(trimmed))
                    }
                }
            }
        }
        .onAppear { email = initialEmail }
        .onChange(of: email) { _, _ in errorMessage = nil }
        .interactiveDismissDisabled(isBusy)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 220)
        #endif
    }

    private func send() {
        guard !isBusy, AuthView.validEmail(trimmed) else { return }
        isBusy = true
        errorMessage = nil
        let target = trimmed
        Task {
            defer { isBusy = false }
            do {
                try await recovery.sendLink(email: target)
                onSent(target)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct NewPasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    let recovery: PasswordRecovery
    let grant: PasswordRecoveryGrant
    let onSaved: () -> Void
    @State private var password = ""
    @State private var confirmation = ""
    @State private var isSaving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                SecureField("New Password", text: $password)
                    #if os(iOS)
                    .textContentType(.newPassword)
                    #endif
                SecureField("Confirm New Password", text: $confirmation)
                    #if os(iOS)
                    .textContentType(.newPassword)
                    #endif
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                } else {
                    Text("Use at least six characters and enter the same password twice.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(isSaving)
            .navigationTitle("Choose a New Password")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(isSaving || password.count < 6 || password != confirmation)
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 240)
        #endif
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        let newPassword = password
        Task {
            defer { isSaving = false }
            do {
                try await recovery.updatePassword(newPassword, grant: grant)
                onSaved()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
