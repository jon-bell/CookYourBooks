import CookYourBooksSync
import Foundation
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
    @State private var invitePreview: (token: String, value: HouseholdInvitePreview)?
    @State private var previewRequest: UUID?
    @State private var reloadRequest: UUID?
    @State private var autoPreview = false

    // In-household state
    @State private var inviteURL: URL?
    @State private var showSharingSheet = false
    @State private var confirmDisableSharing = false
    @State private var confirmLeave = false
    @State private var confirmDelete = false
    @State private var confirmRemove = false
    @State private var confirmTransfer = false
    @State private var memberToRemove: HouseholdMember?
    @State private var memberToPromote: HouseholdMember?
    @State private var renameDraft = ""
    @State private var showRename = false

    // ToS gate (opened when an RPC answers TOS_NOT_ACCEPTED:)
    @State private var showTosGate = false
    @State private var pendingTos: PendingTos?

    private struct PendingTos {
        let ownerId: String
        let retry: @MainActor () async -> Void
    }

    private var isOffline: Bool { model.session?.accessToken.isEmpty != false }

    var body: some View {
        Form {
            if isOffline {
                Section {
                    SettingsMessage(text: "Household sharing needs a signed-in account. Sign in to create or join a household.", kind: .info)
                }
            } else if !loaded {
                Section {
                    if error == nil {
                        ProgressView("Loading household…")
                    } else {
                        Button("Reload Household") { Task { await reload() } }
                    }
                }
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
        .task(id: model.session?.userId) {
            await reload()
            consumePendingInvite(model.pendingHouseholdInviteToken)
        }
        .refreshable { await reload() }
        .onChange(of: model.pendingHouseholdInviteToken, initial: true) { _, token in
            consumePendingInvite(token)
        }
        .onChange(of: busy) { _, isBusy in
            if !isBusy, autoPreview { Task { await previewPendingInvite() } }
        }
        .sheet(isPresented: $showSharingSheet) {
            LibrarySharingAttestationSheet { attestation in
                await setSharing(enabled: true, attestation: attestation)
            }
        }
        .sheet(isPresented: $showTosGate, onDismiss: { pendingTos = nil }) {
            AcceptTosSheet {
                guard let pendingTos, model.session?.userId == pendingTos.ownerId else {
                    throw SupabaseError.unauthenticated
                }
                try await model.supabaseClient.acceptTos(version: LegalContent.currentTosVersion)
                self.pendingTos = nil
                showTosGate = false
                guard model.session?.userId == pendingTos.ownerId else { return }
                await pendingTos.retry()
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
            isPresented: $confirmRemove,
            titleVisibility: .visible,
            presenting: memberToRemove
        ) { member in
            Button("Remove", role: .destructive) { Task { await remove(member) } }
        } message: { member in
            Text("\(member.label) will lose access to household libraries.")
        }
        .confirmationDialog(
            "Make \(memberToPromote?.label ?? "member") the owner?",
            isPresented: $confirmTransfer,
            titleVisibility: .visible,
            presenting: memberToPromote
        ) { member in
            Button("Transfer ownership") { Task { await transfer(to: member) } }
        } message: { _ in
            Text("You'll become a regular member. Only the owner can invite, remove members, or delete the household.")
        }
    }

    // MARK: - No household

    @ViewBuilder
    private var noHouseholdSections: some View {
        Section {
            Text("A household can have up to six members. Creating or joining shares your entire library with them. You can turn sharing off in Household settings.")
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
                    .disabled(trimmedToken == nil)
                Spacer()
                Button("Join Household") { Task { await join() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmedToken == nil || previewBlocksJoin)
            }
        }

        Section("Create a household") {
            TextField("Household name", text: $newName)
            Button("Create Household") { Task { await create() } }
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var trimmedToken: String? { householdInviteToken(from: joinToken) }

    private var preview: HouseholdInvitePreview? {
        guard let invitePreview, invitePreview.token == trimmedToken else { return nil }
        return invitePreview.value
    }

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

        HouseholdOcrSection(household: hh)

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
                    confirmTransfer = true
                } label: {
                    Label("Make Owner", systemImage: "crown")
                }
                Button(role: .destructive) {
                    memberToRemove = member
                    confirmRemove = true
                } label: {
                    Label("Remove from Household", systemImage: "person.badge.minus")
                }
            }
        }
        #if os(iOS)
        .swipeActions {
            if hh.isOwner && !isMe {
                Button("Remove", role: .destructive) {
                    memberToRemove = member
                    confirmRemove = true
                }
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
        guard !isOffline, let token, token == model.pendingHouseholdInviteToken else { return }
        model.pendingHouseholdInviteToken = nil
        guard householdInviteToken(from: token) != nil else {
            error = "That invite link is missing a valid code."
            return
        }
        joinToken = token
        autoPreview = true
        if loaded, !busy, reloadRequest == nil {
            Task { await previewPendingInvite() }
        }
    }

    private func previewPendingInvite() async {
        guard autoPreview else { return }
        autoPreview = false
        if household != nil {
            notice = "Leave your current household before joining another."
        } else {
            await previewInvite()
        }
    }

    private func reload() async {
        guard !isOffline else { return }
        let request = UUID()
        let userId = model.currentOwnerId
        reloadRequest = request
        defer { if reloadRequest == request { reloadRequest = nil } }
        do {
            let client = model.supabaseClient
            let hh = try await client.fetchMyHousehold()
            let cooldown = hh == nil ? try await client.fetchHouseholdCooldown() : nil
            guard reloadRequest == request, model.currentOwnerId == userId, !Task.isCancelled else { return }
            if household?.household.id != hh?.household.id || hh?.isOwner != true {
                inviteURL = nil
                invites = []
            }
            household = hh
            self.cooldown = cooldown
            error = nil
            loaded = true
            if let hh, hh.isOwner {
                let ownerInvites = try await client.listHouseholdInvites(householdId: hh.household.id)
                guard reloadRequest == request, model.currentOwnerId == userId, !Task.isCancelled else { return }
                invites = ownerInvites
                if let inviteURL, !ownerInvites.contains(where: {
                    $0.isPending && householdInviteToken(from: inviteURL.absoluteString) == $0.token
                }) {
                    self.inviteURL = nil
                }
            }
            await previewPendingInvite()
        } catch {
            guard reloadRequest == request, model.currentOwnerId == userId, !Task.isCancelled else { return }
            self.error = supabaseUserMessage(error)
        }
    }

    private func perform(allowTosGate: Bool = true, _ work: @escaping @MainActor () async throws -> Void) async {
        guard !busy, !isOffline else { return }
        let ownerId = model.currentOwnerId
        reloadRequest = nil
        previewRequest = nil
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        do {
            try await work()
        } catch let err where allowTosGate && isTosNotAcceptedError(err) {
            guard model.currentOwnerId == ownerId else { return }
            pendingTos = PendingTos(ownerId: ownerId) {
                await perform(allowTosGate: false, work)
            }
            showTosGate = true
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    /// The RPC has committed. Let any pull using the old membership finish
    /// before evicting rows and starting a pull with the new claim.
    private func finishMembershipChange(leaving: Bool = false, removing userId: String? = nil) async {
        let ownerId = model.currentOwnerId
        var refreshError: Error?
        do {
            try await model.refreshSession()
        } catch {
            refreshError = error
        }
        do {
            try await model.waitForCurrentSync()
            guard model.currentOwnerId == ownerId else { return }
            if let repo = model.repository {
                if leaving {
                    try repo.purgeUnreadableHouseholdContent(householdId: nil, sharingOwnerIds: [])
                } else if let userId, let household {
                    let keep = household.members.filter { $0.userId != userId && $0.userId != ownerId && $0.libraryShared }
                    try repo.purgeUnreadableHouseholdContent(householdId: household.household.id, sharingOwnerIds: keep.map(\.userId))
                }
                try repo.resetHouseholdWatermarks(ownerId: ownerId)
            }
            if leaving || userId != nil { await model.searchEngine?.invalidateVectors() }
            if let refreshError { throw refreshError }
            try await model.waitForCurrentSync()
            guard model.currentOwnerId == ownerId else { return }
            await model.syncNow()
            await reload()
            if let syncError = model.lastSyncError { error = syncError }
        } catch {
            await reload()
            self.error = "Household changed. This device couldn't finish refreshing: \(supabaseUserMessage(error))"
        }
    }

    private func create() async {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        await perform {
            try await model.supabaseClient.createHousehold(name: name)
            newName = ""
            await finishMembershipChange()
            notice = "Household created. Invite members below."
        }
    }

    private func previewInvite() async {
        guard let token = trimmedToken, !isOffline else { return }
        let request = UUID()
        previewRequest = request
        invitePreview = nil
        error = nil
        do {
            let result = try await model.supabaseClient.previewHouseholdInvite(token: token)
            guard previewRequest == request, trimmedToken == token, !Task.isCancelled else { return }
            invitePreview = result.map { (token, $0) }
            if result == nil { error = "That invite code wasn't found." }
        } catch {
            guard previewRequest == request, trimmedToken == token, !Task.isCancelled else { return }
            self.error = supabaseUserMessage(error)
        }
    }

    private func join() async {
        guard let token = trimmedToken, !previewBlocksJoin else { return }
        await perform {
            try await model.supabaseClient.acceptHouseholdInvite(token: token)
            if trimmedToken == token {
                joinToken = ""
                invitePreview = nil
            }
            await finishMembershipChange()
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
            if let inviteURL, householdInviteToken(from: inviteURL.absoluteString) == invite.token {
                self.inviteURL = nil
            }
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
            await finishMembershipChange()
            notice = enabled ? "Your library is now shared with the household." : "You've stopped sharing your library."
        }
    }

    private func leave() async {
        await perform {
            try await model.supabaseClient.leaveHousehold()
            inviteURL = nil
            await finishMembershipChange(leaving: true)
            notice = "You've left the household."
        }
    }

    private func deleteHousehold() async {
        guard let hh = household else { return }
        await perform {
            try await model.supabaseClient.deleteHousehold(householdId: hh.household.id)
            inviteURL = nil
            await finishMembershipChange(leaving: true)
            notice = "Household deleted."
        }
    }

    private func remove(_ member: HouseholdMember) async {
        await perform {
            try await model.supabaseClient.removeHouseholdMember(userId: member.userId)
            await finishMembershipChange(removing: member.userId)
        }
    }

    private func transfer(to member: HouseholdMember) async {
        await perform {
            try await model.supabaseClient.transferHouseholdOwnership(newOwnerId: member.userId)
            await finishMembershipChange()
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

// MARK: - Shared OCR (web `HouseholdOcrSection`)

/// Owner-only control to share one OCR setup (provider / model / prompt /
/// fallback + one member's API key) with the whole household, so members
/// without their own key can still run bulk imports. Members see a read-only
/// status card. The key itself never leaves Vault — the row only points at
/// `key_owner_id`, and the worker resolves the key at run time.
struct HouseholdOcrSection: View {
    @Environment(AppModel.self) private var model
    let household: MyHousehold

    @State private var config: HouseholdOcrConfig?
    @State private var loadedFor: String?
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var notice: String?
    @State private var isSaving = false
    @State private var reload = 0

    // Owner form (seeded from the saved config once it loads).
    @State private var provider: OcrProvider = .gemini
    @State private var modelName: String = ""
    @State private var prompt = ""
    @State private var fallbackProvider: OcrProvider?
    @State private var fallbackModel = ""
    /// "" ⇒ "Me (the owner)" (the RPC defaults `p_key_owner_id` to the caller).
    @State private var keyOwnerId = ""

    private var loadKey: String { "\(household.household.id)|\(model.currentOwnerId)|\(reload)" }
    private var isLoaded: Bool { loadedFor == loadKey }
    private var enabled: Bool { config?.ocrShareEnabled ?? false }
    private var myUserId: String? { model.session?.userId }

    private var keyOwnerName: String {
        guard let id = config?.keyOwnerId, !id.isEmpty else { return "a member" }
        if id == myUserId { return "your" }
        return household.members.first { $0.userId == id }.map { "\($0.label)'s" } ?? "a member's"
    }

    var body: some View {
        Group {
            if household.isOwner {
                ownerSections
            } else {
                memberSection
            }
        }
        .task(id: loadKey) { await load() }
    }

    // MARK: Member (read-only)

    private var memberSection: some View {
        Section {
            if !isLoaded && loadError == nil {
                ProgressView()
            } else if let loadError {
                SettingsMessage(text: loadError)
                Button("Retry") { reload += 1 }
            } else if let config, config.ocrShareEnabled {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(Color.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Shared OCR is on").font(.headline)
                        Text("\(household.household.name) shares OCR using \(keyOwnerName) key — you can import without configuring your own.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Provider", value: config.provider.label)
                LabeledContent("Model", value: config.model)
                if let fallback = config.fallbackProvider {
                    LabeledContent("Fallback", value: [fallback.label, config.fallbackModel].compactMap { $0 }.joined(separator: " · "))
                }
                if let prompt = config.prompt, !prompt.isEmpty {
                    LabeledContent("Prompt", value: "Custom")
                }
            } else {
                Label("The household owner hasn't shared an OCR setup.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Shared OCR")
        }
    }

    // MARK: Owner (editable)

    @ViewBuilder
    private var ownerSections: some View {
        Section {
            HStack {
                Text("Status")
                Spacer()
                Text(enabled ? "Sharing on" : "Sharing off")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .foregroundStyle(enabled ? Color.green : Color.secondary)
                    .background(enabled ? Color.green.opacity(0.12) : Color.secondary.opacity(0.12), in: Capsule())
            }
            if !isLoaded && loadError == nil {
                ProgressView()
            }
            if let loadError {
                SettingsMessage(text: loadError)
                Button("Retry") { reload += 1 }
            }

            Picker("Provider", selection: $provider) {
                ForEach(OcrProvider.allCases) { Text($0.label).tag($0) }
            }
            TextField("Model", text: $modelName, prompt: Text(provider.defaultModel))
                .settingsPlainInput()
            TextField("Prompt (optional)", text: $prompt, prompt: Text("Leave blank to use the built-in recipe prompt."), axis: .vertical)
                .lineLimit(2...6)

            Picker("Fallback provider", selection: $fallbackProvider) {
                Text("None").tag(OcrProvider?.none)
                ForEach(OcrProvider.allCases) { Text($0.label).tag(OcrProvider?.some($0)) }
            }
            if let fallbackProvider {
                TextField("Fallback model", text: $fallbackModel, prompt: Text(fallbackProvider.defaultModel))
                    .settingsPlainInput()
            }

            Picker("Whose key to use", selection: $keyOwnerId) {
                Text("Me (the owner)").tag("")
                ForEach(household.members.filter { $0.leftAt == nil && $0.userId != myUserId }) { member in
                    Text(member.label).tag(member.userId)
                }
            }

            if let saveError { SettingsMessage(text: saveError) }
            if let notice { SettingsMessage(text: notice, kind: .success) }

            HStack {
                if enabled {
                    Button("Turn Off", role: .destructive) { Task { await save(enabled: false) } }
                        .buttonStyle(.bordered)
                        .disabled(isSaving || !isLoaded)
                }
                Spacer()
                Button {
                    Task { await save(enabled: true) }
                } label: {
                    if isSaving {
                        ProgressView()
                    } else {
                        Text(enabled ? "Save Changes" : "Share OCR")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving || !isLoaded)
            }
        } header: {
            Text("Shared OCR")
        } footer: {
            Text("Share one OCR setup with everyone in \(household.household.name). Members who haven't added their own key import using the key owner's account. Costs bill to the key owner's provider, and the key owner needs a saved key for the chosen provider.")
        }
    }

    // MARK: Actions

    private func load() async {
        let key = loadKey
        loadError = nil
        do {
            let cfg = try await model.supabaseClient.fetchHouseholdOcrConfig()
            guard !Task.isCancelled, key == loadKey else { return }
            apply(cfg)
            loadedFor = key
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled, key == loadKey { loadError = supabaseUserMessage(error) }
        }
    }

    private func apply(_ cfg: HouseholdOcrConfig?) {
        // A stale row from a previous household is ignored.
        let cfg = cfg?.householdId == household.household.id ? cfg : nil
        config = cfg
        guard let cfg else { return }
        provider = cfg.provider
        modelName = cfg.model
        prompt = cfg.prompt ?? ""
        fallbackProvider = cfg.fallbackProvider
        fallbackModel = cfg.fallbackModel ?? ""
        keyOwnerId = normalizedKeyOwner(cfg.keyOwnerId)
    }

    /// Maps the saved key owner onto a picker tag. Anyone who isn't a
    /// *current* member other than me — a departed member, or an id we
    /// can't resolve — collapses to "" (the active household owner):
    /// the picker can't show them, and `set_household_ocr_config` rejects
    /// a key owner who isn't an active member.
    private func normalizedKeyOwner(_ id: String?) -> String {
        guard let id, !id.isEmpty, id != myUserId,
              household.members.contains(where: { $0.userId == id && $0.leftAt == nil }) else {
            return ""
        }
        return id
    }

    private func save(enabled nextEnabled: Bool) async {
        guard household.isOwner, !isSaving else { return }
        let key = loadKey
        isSaving = true
        saveError = nil
        notice = nil
        defer { isSaving = false }
        do {
            try await model.supabaseClient.setHouseholdOcrConfig(
                householdId: household.household.id,
                enabled: nextEnabled,
                provider: provider,
                model: modelName,
                prompt: prompt,
                fallbackProvider: fallbackProvider,
                fallbackModel: fallbackModel,
                // Turning off never needs a key owner: nil lets the RPC
                // default to the active owner, so a departed member saved
                // as key owner can't block disabling.
                keyOwnerId: nextEnabled ? (normalizedKeyOwner(keyOwnerId).isEmpty ? nil : keyOwnerId) : nil
            )
            guard key == loadKey else { return }
            let cfg = try await model.supabaseClient.fetchHouseholdOcrConfig()
            guard key == loadKey else { return }
            apply(cfg)
            notice = nextEnabled ? "Shared OCR saved." : "Shared OCR turned off."
        } catch {
            if key == loadKey { saveError = supabaseUserMessage(error) }
        }
    }
}

// MARK: - Terms of Service gate

/// Native `AcceptTosGate`: shown when a sharing/publishing RPC answers
/// `TOS_NOT_ACCEPTED:`. Accepting records `accept_tos(CURRENT_TOS_VERSION)`.
struct AcceptTosSheet: View {
    let onAccept: @MainActor () async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var agreed = false
    @State private var accepting = false
    @State private var error: String?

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
                if let error { Section { SettingsMessage(text: error) } }
            }
            .formStyle(.grouped)
            .navigationTitle("Terms of Service")
            .settingsInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(accepting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(accepting ? "Accepting…" : "Accept") {
                        Task {
                            guard agreed, !accepting else { return }
                            accepting = true
                            defer { accepting = false }
                            do {
                                try await onAccept()
                            } catch {
                                self.error = supabaseUserMessage(error)
                            }
                        }
                    }
                    .disabled(!agreed || accepting)
                }
            }
        }
        .interactiveDismissDisabled(accepting)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}
