import CookYourBooksSync
import SwiftUI

/// Household sharing — native port of `HouseholdPage.tsx` / `HouseholdJoinPage.tsx`.
///
/// Every membership transition (create / join / leave / delete / sharing toggle)
/// re-mints the session so the `household_id` JWT claim — which drives RLS
/// household visibility — updates immediately, then runs a sync so co-members'
/// content appears (or is evicted) right away.
struct HouseholdView: View {
    @Environment(AppModel.self) private var model

    @State private var household: MyHousehold?
    @State private var invites: [HouseholdInvite] = []
    @State private var cooldown: HouseholdCooldown?
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?
    @State private var notice: String?

    // No-household state
    @State private var newName = ""
    @State private var joinToken = ""
    @State private var preview: HouseholdInvitePreview?

    // In-household state
    @State private var inviteURL: URL?
    @State private var showSharingSheet = false
    @State private var confirmDisableSharing = false
    @State private var confirmLeave = false
    @State private var confirmDelete = false
    @State private var memberToRemove: HouseholdMember?
    @State private var memberToPromote: HouseholdMember?
    @State private var renameDraft = ""
    @State private var showRename = false

    // ToS gate (opened when an RPC answers TOS_NOT_ACCEPTED:)
    @State private var showTosGate = false
    @State private var retryAfterTos: (@MainActor () async -> Void)?

    private var isOffline: Bool { model.session?.accessToken.isEmpty != false }

    var body: some View {
        Form {
            if isOffline {
                Section {
                    SettingsMessage(text: "Household sharing needs a signed-in account. Sign in to create or join a household.", kind: .info)
                }
            } else if !loaded {
                Section { ProgressView("Loading household…") }
            } else if let household {
                inHouseholdSections(household)
            } else {
                noHouseholdSections
            }

            if let error {
                Section { SettingsMessage(text: error) }
            }
            if let notice {
                Section { SettingsMessage(text: notice, kind: .success) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Household")
        .settingsInlineTitle()
        .disabled(busy)
        .overlay {
            if busy { ProgressView().controlSize(.large) }
        }
        .task { await reload() }
        .refreshable { await reload() }
        .onChange(of: model.pendingHouseholdInviteToken, initial: true) { _, token in
            consumePendingInvite(token)
        }
        .sheet(isPresented: $showSharingSheet) {
            LibrarySharingAttestationSheet { attestation in
                await setSharing(enabled: true, attestation: attestation)
            }
        }
        .sheet(isPresented: $showTosGate) {
            AcceptTosSheet {
                showTosGate = false
                await perform {
                    try await model.supabaseClient.acceptTos()
                }
                if let retry = retryAfterTos {
                    retryAfterTos = nil
                    await retry()
                }
            }
        }
        .alert("Rename household", isPresented: $showRename) {
            TextField("Name", text: $renameDraft)
            Button("Cancel", role: .cancel) {}
            Button("Save") { Task { await rename() } }
        }
        .confirmationDialog("Stop sharing your library?", isPresented: $confirmDisableSharing, titleVisibility: .visible) {
            Button("Stop sharing", role: .destructive) {
                Task { await setSharing(enabled: false, attestation: nil) }
            }
        } message: {
            Text("Household members will no longer see your collections and recipes. Your own library is unaffected.")
        }
        .confirmationDialog("Leave household?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave household", role: .destructive) { Task { await leave() } }
        } message: {
            Text("You'll stop seeing members' libraries and they'll stop seeing yours. A cooldown may apply before you can join another household.")
        }
        .confirmationDialog("Delete household?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete household", role: .destructive) { Task { await deleteHousehold() } }
        } message: {
            Text("Every member is removed and sharing stops for everyone. Nobody's recipes are deleted.")
        }
        .confirmationDialog(
            "Remove \(memberToRemove?.label ?? "member")?",
            isPresented: Binding(get: { memberToRemove != nil }, set: { if !$0 { memberToRemove = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let m = memberToRemove { Task { await remove(m) } }
            }
        }
        .confirmationDialog(
            "Make \(memberToPromote?.label ?? "member") the owner?",
            isPresented: Binding(get: { memberToPromote != nil }, set: { if !$0 { memberToPromote = nil } }),
            titleVisibility: .visible
        ) {
            Button("Transfer ownership") {
                if let m = memberToPromote { Task { await transfer(to: m) } }
            }
        } message: {
            Text("You'll become a regular member. Only the owner can invite, remove members, or delete the household.")
        }
    }

    // MARK: - No household

    @ViewBuilder
    private var noHouseholdSections: some View {
        Section {
            Text("Create a household to share recipe collections with up to 6 family members. Members see each other's libraries; nobody can edit anyone else's recipes.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }

        if let cooldown, let date = parseSupabaseTimestamp(cooldown.eligibleAt) {
            Section {
                SettingsMessage(
                    text: "You recently left a household. You can create or join another \(date.formatted(.relative(presentation: .named))).",
                    kind: .info
                )
            }
        }

        Section("Join with an invite") {
            TextField("Invite link or code", text: $joinToken)
                .settingsPlainInput()
                .onChange(of: joinToken) { _, _ in preview = nil }
            if let preview {
                VStack(alignment: .leading, spacing: 4) {
                    Text(preview.householdName).font(.headline)
                    if let by = preview.invitedByName {
                        Text("Invited by \(by)").font(.caption).foregroundStyle(.secondary)
                    }
                    if preview.revoked {
                        SettingsMessage(text: "This invite was revoked.")
                    } else if preview.used {
                        SettingsMessage(text: "This invite has already been used.")
                    } else if preview.isExpired {
                        SettingsMessage(text: "This invite has expired.")
                    } else {
                        Text("Expires \(SettingsFormat.relative(preview.expiresAt))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button("Preview") { Task { await previewInvite() } }
                    .disabled(trimmedToken.isEmpty)
                Spacer()
                Button("Join Household") { Task { await join() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmedToken.isEmpty || previewBlocksJoin)
            }
        }

        Section("Create a household") {
            TextField("Household name", text: $newName)
            Button("Create Household") { Task { await create() } }
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var trimmedToken: String { WebLinks.extractInviteToken(joinToken) }

    private var previewBlocksJoin: Bool {
        guard let preview else { return false }
        return preview.revoked || preview.used || preview.isExpired
    }

    // MARK: - In household

    @ViewBuilder
    private func inHouseholdSections(_ hh: MyHousehold) -> some View {
        Section {
            LabeledContent("Name") {
                HStack {
                    Text(hh.household.name)
                    if hh.isOwner {
                        Button {
                            renameDraft = hh.household.name
                            showRename = true
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Rename household")
                    }
                }
            }
            LabeledContent("Your role", value: hh.isOwner ? "Owner" : "Member")
            LabeledContent("Members", value: "\(hh.members.count) of \(hh.household.maxMembers)")
        }

        Section {
            ForEach(hh.members) { member in
                memberRow(member, household: hh)
            }
        } header: {
            Text("Members")
        } footer: {
            if hh.isOwner {
                Text("Long-press (or right-click) a member to remove them or transfer ownership.")
            }
        }

        Section {
            Toggle(isOn: Binding(
                get: { hh.libraryShared },
                set: { newValue in
                    if newValue { showSharingSheet = true } else { confirmDisableSharing = true }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Share my library")
                    Text(hh.libraryShared
                         ? "Members can read every collection and recipe you own."
                         : "Members can't see your library.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Library sharing")
        } footer: {
            Text("Sharing is library-wide. Turning it on requires a one-time attestation that you have the rights to share your content.")
        }

        if hh.isOwner {
            inviteSection(hh)
        }

        Section {
            NavigationLink {
                HouseholdAuditLogView()
            } label: {
                Label("Activity log", systemImage: "list.bullet.rectangle")
            }
        }

        Section {
            if hh.isOwner {
                Button("Delete Household", role: .destructive) { confirmDelete = true }
                if hh.members.count > 1 {
                    Text("To leave instead, transfer ownership to another member first.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Leave Household", role: .destructive) { confirmLeave = true }
                }
            } else {
                Button("Leave Household", role: .destructive) { confirmLeave = true }
            }
        }
    }

    @ViewBuilder
    private func memberRow(_ member: HouseholdMember, household hh: MyHousehold) -> some View {
        let isMe = member.userId == model.session?.userId
        HStack {
            Image(systemName: member.role == .owner ? "crown.fill" : "person.fill")
                .foregroundStyle(member.role == .owner ? .yellow : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(isMe ? "\(member.label) (you)" : member.label)
                Text(member.libraryShared ? "Sharing library" : "Not sharing")
                    .font(.caption)
                    .foregroundStyle(member.libraryShared ? .green : .secondary)
            }
            Spacer()
            Text(member.role == .owner ? "Owner" : "Member")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .contextMenu {
            if hh.isOwner && !isMe {
                Button {
                    memberToPromote = member
                } label: {
                    Label("Make Owner", systemImage: "crown")
                }
                Button(role: .destructive) {
                    memberToRemove = member
                } label: {
                    Label("Remove from Household", systemImage: "person.badge.minus")
                }
            }
        }
        #if os(iOS)
        .swipeActions {
            if hh.isOwner && !isMe {
                Button("Remove", role: .destructive) { memberToRemove = member }
            }
        }
        #endif
    }

    @ViewBuilder
    private func inviteSection(_ hh: MyHousehold) -> some View {
        Section {
            if let inviteURL {
                Text(inviteURL.absoluteString)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(2)
                HStack {
                    ShareLink(
                        item: inviteURL,
                        subject: Text("Join my CookYourBooks household"),
                        message: Text("Join \"\(hh.household.name)\" on CookYourBooks: \(inviteURL.absoluteString)")
                    ) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    Spacer()
                    Button {
                        SettingsPasteboard.copy(inviteURL.absoluteString)
                        notice = "Invite link copied."
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button(inviteURL == nil ? "Create Invite Link" : "Create Another Link") {
                Task { await createInvite(hh) }
            }
            .disabled(hh.members.count >= hh.household.maxMembers)

            let pending = invites.filter(\.isPending)
            if !pending.isEmpty {
                ForEach(pending) { invite in
                    HStack {
                        VStack(alignment: .leading) {
                            Text("…\(invite.token.suffix(6))").font(.callout.monospaced())
                            Text("Expires \(SettingsFormat.relative(invite.expiresAt))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Revoke", role: .destructive) { Task { await revoke(invite) } }
                            .buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            Text("Invite members")
        } footer: {
            Text("Invite links are single-use and expire after 7 days. The person you invite opens the link or pastes it under Settings → Household.")
        }
    }

    // MARK: - Actions

    private func consumePendingInvite(_ token: String?) {
        guard let token, !token.isEmpty else { return }
        joinToken = token
        model.pendingHouseholdInviteToken = nil
        if loaded, household == nil {
            Task { await previewInvite() }
        }
    }

    private func reload() async {
        guard !isOffline else { loaded = true; return }
        do {
            let hh = try await model.supabaseClient.fetchMyHousehold()
            household = hh
            if let hh, hh.isOwner {
                invites = (try? await model.supabaseClient.listHouseholdInvites(householdId: hh.household.id)) ?? []
            } else {
                invites = []
            }
            cooldown = hh == nil ? (try? await model.supabaseClient.fetchHouseholdCooldown()) : nil
            error = nil
        } catch {
            self.error = supabaseUserMessage(error)
        }
        loaded = true
        if household == nil, !trimmedToken.isEmpty, preview == nil {
            await previewInvite()
        }
    }

    /// Runs `work`, routing a ToS rejection to the ToS gate (then retrying `work`).
    private func perform(_ work: @escaping @MainActor () async throws -> Void) async {
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        do {
            try await work()
        } catch let err where isTosNotAcceptedError(err) {
            retryAfterTos = { await perform(work) }
            showTosGate = true
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    /// Re-mint the JWT so the `household_id` claim reflects the new membership,
    /// then pull. Best-effort, like `refreshClaims()` on the web.
    private func refreshClaimsAndSync() async {
        try? await model.refreshSession()
        await model.syncNow()
    }

    private func create() async {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        await perform {
            try await model.supabaseClient.createHousehold(name: name)
            newName = ""
            await refreshClaimsAndSync()
            await reload()
            notice = "Household created. Invite members below."
        }
    }

    private func previewInvite() async {
        let token = trimmedToken
        guard !token.isEmpty else { return }
        do {
            preview = try await model.supabaseClient.previewHouseholdInvite(token: token)
            if preview == nil { error = "That invite code wasn't found." }
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    private func join() async {
        let token = trimmedToken
        await perform {
            try await model.supabaseClient.acceptHouseholdInvite(token: token)
            joinToken = ""
            preview = nil
            await refreshClaimsAndSync()
            await reload()
            notice = "You've joined the household."
        }
    }

    private func rename() async {
        guard let hh = household else { return }
        let name = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        await perform {
            try await model.supabaseClient.renameHousehold(householdId: hh.household.id, name: name)
            await reload()
        }
    }

    private func createInvite(_ hh: MyHousehold) async {
        await perform {
            let token = try await model.supabaseClient.createHouseholdInvite(householdId: hh.household.id)
            inviteURL = WebLinks.householdInvite(token: token)
            invites = (try? await model.supabaseClient.listHouseholdInvites(householdId: hh.household.id)) ?? invites
        }
    }

    private func revoke(_ invite: HouseholdInvite) async {
        await perform {
            try await model.supabaseClient.revokeHouseholdInvite(inviteId: invite.id)
            if inviteURL?.absoluteString.contains(invite.token) == true { inviteURL = nil }
            await reload()
        }
    }

    private func setSharing(enabled: Bool, attestation: String?) async {
        guard let hh = household else { return }
        await perform {
            try await model.supabaseClient.setLibrarySharing(
                householdId: hh.household.id,
                enabled: enabled,
                attestation: attestation
            )
            await refreshClaimsAndSync()
            await reload()
            notice = enabled ? "Your library is now shared with the household." : "You've stopped sharing your library."
        }
    }

    private func leave() async {
        await perform {
            try await model.supabaseClient.leaveHousehold()
            inviteURL = nil
            await refreshClaimsAndSync()
            await reload()
            notice = "You've left the household."
        }
    }

    private func deleteHousehold() async {
        guard let hh = household else { return }
        await perform {
            try await model.supabaseClient.deleteHousehold(householdId: hh.household.id)
            inviteURL = nil
            await refreshClaimsAndSync()
            await reload()
            notice = "Household deleted."
        }
    }

    private func remove(_ member: HouseholdMember) async {
        await perform {
            try await model.supabaseClient.removeHouseholdMember(userId: member.userId)
            await model.syncNow()
            await reload()
        }
    }

    private func transfer(to member: HouseholdMember) async {
        await perform {
            try await model.supabaseClient.transferHouseholdOwnership(newOwnerId: member.userId)
            await reload()
        }
    }
}

// MARK: - Library sharing attestation

/// One-time rights attestation required to turn library sharing on
/// (port of the dialog in `LibrarySharingSection.tsx`).
private struct LibrarySharingAttestationSheet: View {
    let onConfirm: @MainActor (String) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var attestation = defaultLibraryShareAttestation
    @State private var checked = false
    @State private var showTerms = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Everyone in your household will be able to read every collection and recipe in your library. They can't edit or delete anything.")
                        .font(.callout)
                }
                Section("Attestation") {
                    TextEditor(text: $attestation)
                        .frame(minHeight: 80)
                    Toggle("I confirm the statement above is true", isOn: $checked)
                }
                Section {
                    Button("Read the Terms of Service") { showTerms = true }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Share your library")
            .settingsInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Share") {
                        let text = attestation.trimmingCharacters(in: .whitespacesAndNewlines)
                        dismiss()
                        Task { await onConfirm(text) }
                    }
                    .disabled(!checked || attestation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .sheet(isPresented: $showTerms) {
                NavigationStack {
                    LegalDocView(doc: LegalContent.terms)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showTerms = false }
                            }
                        }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}

// MARK: - Terms of Service gate

/// Native `AcceptTosGate`: shown when a sharing/publishing RPC answers
/// `TOS_NOT_ACCEPTED:`. Accepting records `accept_tos(CURRENT_TOS_VERSION)`.
struct AcceptTosSheet: View {
    let onAccept: @MainActor () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var agreed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Sharing requires accepting the current Terms of Service (version \(LegalContent.currentTosVersion), updated \(LegalContent.lastUpdated)).")
                        .font(.callout)
                }
                Section("Documents") {
                    NavigationLink("Terms of Service") { LegalDocView(doc: LegalContent.terms) }
                    NavigationLink("Acceptable Use Policy") { LegalDocView(doc: LegalContent.aup) }
                    NavigationLink("Privacy Policy") { LegalDocView(doc: LegalContent.privacy) }
                }
                Section {
                    Toggle("I have read and agree to the Terms of Service and Acceptable Use Policy", isOn: $agreed)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Terms of Service")
            .settingsInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Accept") {
                        Task { await onAccept() }
                    }
                    .disabled(!agreed)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}
