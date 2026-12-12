import AuthenticationServices
import SwiftUI

struct AuthView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case signIn = "Sign In"
        case signUp = "Create Account"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @State private var mode: Mode = .signIn
    @State private var email = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var infoMessage: String?
    @State private var showingForgotPassword = false

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        guard !isBusy, !trimmedEmail.isEmpty, !password.isEmpty else { return false }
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

                credentialsForm

                SignInWithAppleButton(mode == .signIn ? .signIn : .signUp) { request in
                    request.requestedScopes = [.email, .fullName]
                } onCompletion: { result in
                    handleAppleSignIn(result)
                }
                .frame(maxWidth: 340, minHeight: 44, maxHeight: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                Button("Continue Offline (Local Library)") {
                    Task { await model.continueOffline() }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .font(.footnote)
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showingForgotPassword) {
            ForgotPasswordSheet(initialEmail: trimmedEmail) { sentTo in
                infoMessage = "If an account exists for \(sentTo), a password reset link is on its way. Check your inbox."
                errorMessage = nil
            }
        }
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
            TextField("Email", text: $email)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                #endif
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .textContentType(mode == .signUp ? .newPassword : .password)
                #endif
                .onSubmit { if canSubmit && mode == .signIn { submit() } }

            if mode == .signUp {
                SecureField("Confirm Password", text: $confirmPassword)
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .textContentType(.newPassword)
                    #endif
                if !password.isEmpty && password.count < 6 {
                    hint("Passwords must be at least 6 characters.")
                } else if !confirmPassword.isEmpty && confirmPassword != password {
                    hint("Passwords don't match.")
                }
            }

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
                Button("Forgot password?") { showingForgotPassword = true }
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
        Task {
            defer { isBusy = false }
            do {
                switch submittedMode {
                case .signIn:
                    try await model.signIn(email: submittedEmail, password: password)
                case .signUp:
                    let signedIn = try await model.signUp(email: submittedEmail, password: password)
                    if !signedIn {
                        mode = .signIn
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

    private func handleAppleSignIn(_ result: Result<ASAuthorization, Error>) {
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
            errorMessage = nil
            Task {
                defer { isBusy = false }
                do {
                    try await model.signInWithApple(idToken: idToken, nonce: nil)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            if let authError = error as? ASAuthorizationError, authError.code == .canceled { return }
            errorMessage = error.localizedDescription
        }
    }
}

private struct ForgotPasswordSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let initialEmail: String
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
                } footer: {
                    Text("We'll email you a link to choose a new password.")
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
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isBusy {
                        ProgressView()
                    } else {
                        Button("Send Link") { send() }
                            .disabled(!trimmed.contains("@"))
                    }
                }
            }
        }
        .onAppear { email = initialEmail }
        .frame(minWidth: 360, minHeight: 220)
    }

    private func send() {
        isBusy = true
        errorMessage = nil
        let target = trimmed
        Task {
            defer { isBusy = false }
            do {
                try await model.resetPassword(email: target)
                onSent(target)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
