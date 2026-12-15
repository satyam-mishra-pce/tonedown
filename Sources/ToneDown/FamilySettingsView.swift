import AppKit
import SwiftUI
import ToneDownKit

/// Settings > Family: set up the lock, unlock, read what happened.
struct FamilySettings: View {
    @Bindable var model: AppModel
    @Bindable var family: FamilyModel
    @Bindable var licensing = LicenceModel.shared

    var body: some View {
        Form {
            if family.policy == nil && !family.isLockedAccount {
                SetupSections(model: model, family: family)
            } else if family.isUnlocked {
                UnlockedSections(family: family)
            } else {
                LockedSections(family: family)
            }
            if let error = family.error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
                .transition(Style.row)
            }
        }
        .formStyle(.grouped)
        .animation(Style.motion, value: family.isUnlocked)
        .animation(Style.motion, value: family.policy == nil)
        .animation(Style.motion, value: family.error)
        .animation(Style.motion, value: family.working)
        .animation(Style.motion, value: family.discardNotice)
        .animation(Style.motion, value: family.hasNewNotes)
        .animation(Style.motion, value: family.hasPendingSettings)
        .animation(Style.motion, value: family.hasUnsavedChanges)
        .animation(Style.motion, value: family.markNotesRead)
        .animation(Style.motion, value: family.recordProblem)
        .animation(Style.motion, value: family.problems)
        .animation(Style.motion, value: licensing.access)
        .animation(Style.motion, value: family.changesNeedLicence)
        .onAppear { family.refresh() }
    }
}

// MARK: - Licence

/// Shown when this copy can't use Family setup: a build from source, or the
/// official download before its licence is entered. A locked child account
/// never sees it.
private struct LicenceSection: View {
    @Bindable var family: FamilyModel
    @Bindable var licensing: LicenceModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let access = licensing.access
        if !access.canUseFamily && !family.isEnforcing {
            Section {
                LabeledContent {
                    if access == .locked {
                        HStack(spacing: Style.Space.s) {
                            Button("Enter Licence\u{2026}") {
                                NSApp.activate()
                                openWindow(id: LicenceModel.windowID)
                            }
                            if licensing.buyURL != nil {
                                Button("Buy") { licensing.buy() }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: Style.Space.s) {
                        Image(systemName: access == .developer ? "hammer" : "key")
                            .foregroundStyle(.secondary)
                            .frame(width: Style.iconColumn)
                        RowLabel(title: access == .developer ? "Not in builds from source" : "Needs your licence",
                                 note: access == .developer
                                     ? "Family setup comes with the paid download."
                                     : "Enter the key from your receipt email.",
                                 info: family.policy == nil ? nil
                                     : "The lock keeps working as it is. Changing it needs a licensed copy. Reading notes and turning family setup off work without one.")
                    }
                }
            } header: {
                Text("Licence")
            }
            .transition(Style.row)
        }
    }
}

/// The first row of each state: a big icon, what's going on in a few
/// words, and the one action.
private struct StateRow<Action: View>: View {
    let symbol: String
    let title: String
    var note: String?
    var info: String?
    var working = false
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(spacing: Style.Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
                .contentTransition(.symbolEffect(.replace))
                .bounceOnAppear()
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Style.Space.xs) {
                    Text(title).font(Style.bodyEmphasis)
                    if let info { InfoButton(info) }
                }
                if let note {
                    Text(note).note()
                        .contentTransition(.opacity)
                }
            }
            Spacer(minLength: Style.Space.s)
            if working {
                ProgressView().controlSize(.small)
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
            action()
        }
        .padding(.vertical, Style.Space.xs)
    }
}

// MARK: - Setting up

private struct SetupSections: View {
    let model: AppModel
    @Bindable var family: FamilyModel

    private var ready: Bool {
        family.problems.isEmpty && family.appIsInApplications && LicenceModel.shared.access.canUseFamily
    }

    var body: some View {
        Section {
            StateRow(symbol: "figure.and.child.holdinghands",
                     title: "Lock a child's account",
                     note: "ToneDown stays on. Changes need your password.",
                     info: "ToneDown starts at every login there and restarts if it's quit. It's a deterrent: someone with an administrator's password or another account can get round it.") {
                EmptyView()
            }
        }

        AccountsSection(family: family, title: "Accounts")

        LicenceSection(family: family, licensing: LicenceModel.shared)

        Section("Before you lock") {
            CheckRow(ok: family.appIsInApplications,
                     title: family.appIsInApplications ? "In Applications" : "Move ToneDown to Applications",
                     info: family.appIsInApplications ? nil : "Then open it from there and come back to this tab.")
            CheckRow(ok: model.driverInstalled, optional: true,
                     title: model.driverInstalled ? "Audio driver installed" : "Audio driver",
                     note: model.driverInstalled ? nil : "Optional",
                     info: model.driverInstalled ? nil : "Install it in General so video stays in sync in the locked accounts.")
        }

        Section {
            LabeledContent {
                HStack(spacing: Style.Space.s) {
                    if family.working {
                        ProgressView().controlSize(.small)
                            .transition(.opacity.combined(with: .scale(scale: 0.6)))
                    }
                    Button("Lock ToneDown…") { Task { await family.setUp() } }
                        .buttonStyle(.glassProminent)
                        .tint(Color.bleep)
                        .disabled(!ready || family.working)
                }
            } label: {
                RowLabel(title: "Uses the settings in the other tabs",
                         info: "macOS asks for an administrator's name and password. Then open ToneDown once in the child's account to allow System Audio Recording there.")
            }
        }
    }
}

/// A switch for each of the Mac's accounts. Only standard accounts can be
/// locked.
private struct AccountsSection: View {
    @Bindable var family: FamilyModel
    let title: String

    var body: some View {
        Section {
            if family.macAccounts.isEmpty {
                Text("Looking for accounts…").foregroundStyle(.secondary)
            }
            ForEach(family.macAccounts) { account in
                let chosen = family.chosenAccounts.contains(account.name)
                Toggle(isOn: binding(account.name)) {
                    RowLabel(title: account.fullName.isEmpty ? account.name : account.fullName,
                             note: subtitle(account))
                }
                // An administrator could undo the lock. Still switchable
                // off if it was chosen before.
                .disabled(account.isAdmin && !chosen)
            }
            ForEach(Array(family.problems.enumerated()), id: \.offset) { _, problem in
                if let line = Self.line(problem) {
                    HStack(spacing: Style.Space.xs) {
                        Label(line, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        InfoButton(AccountCheck.explanation(problem))
                    }
                    .transition(Style.row)
                }
            }
        } header: {
            HStack(spacing: Style.Space.xs) {
                Text(title)
                InfoButton("Only standard accounts can be locked. An administrator could undo the lock.")
            }
        }
    }

    private static func line(_ problem: AccountCheck.Problem) -> String? {
        switch problem {
        case .noneChosen: nil
        case .administrator(let account): "\(account.fullName.isEmpty ? account.name : account.fullName) is an administrator"
        case .unknown(let name): "\(name) isn't on this Mac"
        }
    }

    private func subtitle(_ account: MacAccount) -> String {
        var parts = [account.isAdmin ? "Administrator" : "Standard"]
        if account.name == family.account { parts.append("you") }
        return parts.joined(separator: " · ")
    }

    private func binding(_ name: String) -> Binding<Bool> {
        Binding {
            family.chosenAccounts.contains(name)
        } set: { on in
            if on { family.chosenAccounts.insert(name) } else { family.chosenAccounts.remove(name) }
        }
    }
}

/// Done, to do, or optional, in one short line.
private struct CheckRow: View {
    let ok: Bool
    var optional = false
    let title: String
    var note: String?
    var info: String?

    var body: some View {
        HStack(spacing: Style.Space.s) {
            Image(systemName: ok ? "checkmark.circle.fill" : optional ? "circle.dashed" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? .green : optional ? .secondary : .orange)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: ok)
                .frame(width: Style.iconColumn)
            Text(title)
            if let note { Text(note).note() }
            if let info { InfoButton(info) }
        }
        .animation(Style.quick, value: ok)
    }
}

// MARK: - Locked

private struct LockedSections: View {
    @Bindable var family: FamilyModel

    var body: some View {
        Section {
            StateRow(symbol: "lock.fill",
                     title: family.isLockedAccount ? "Locked by a parent" : "Family setup is on",
                     note: family.isLockedAccount ? "Filtering stays on." : "Unlock to read notes or make changes.",
                     info: "The name and password go to macOS, not to ToneDown.",
                     working: family.working) {
                Button("Unlock…") { Task { await family.unlock() } }
                    .disabled(family.working)
            }
        }
        LicenceSection(family: family, licensing: LicenceModel.shared)
        if let discarded = family.discardNotice {
            Section {
                Label(discarded, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .transition(Style.row)
        }
        if !family.isLockedAccount, let policy = family.policy {
            Section("Locked accounts") {
                ForEach(policy.accounts, id: \.self) { name in
                    LabeledContent(family.fullName(of: name)) {
                        Text(family.status(of: name)).foregroundStyle(.secondary)
                    }
                }
            }
        }
        if case .unreadable = family.loaded {
            Section {
                HStack(spacing: Style.Space.xs) {
                    Label("Can't read the family settings", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    InfoButton("Every standard account is locked with the default settings. Unlock, turn family setup off, then set it up again.")
                }
            }
        }
    }
}

// MARK: - Unlocked

private struct UnlockedSections: View {
    @Bindable var family: FamilyModel
    @State private var confirmingTurnOff = false

    var body: some View {
        Section {
            StateRow(symbol: "lock.open.fill",
                     title: "Unlocked by \(family.unlockedBy ?? "an administrator")",
                     note: family.changesNeedLicence ? "This copy has no licence, so these changes can't be saved."
                         : family.hasUnsavedChanges ? "You have unsaved changes." : "Changes apply when you lock.",
                     info: "Closing Settings, or 15 minutes passing, locks again and throws away unsaved changes.",
                     working: family.working) {
                if family.changesNeedLicence {
                    Button("Lock Without Saving") { family.lockDiscarding() }
                        .disabled(family.working)
                } else {
                    Button(family.hasUnsavedChanges ? "Save and Lock…" : "Lock") { Task { await family.lock() } }
                        .contentTransition(.interpolate)
                        .disabled(family.working)
                }
            }
            if family.hasNewNotes {
                LabeledContent {
                    Button(family.markNotesRead ? "Marked" : "Mark as Read") { family.markNotesAsRead() }
                        .contentTransition(.interpolate)
                        .disabled(family.markNotesRead)
                } label: {
                    RowLabel(title: "New notes", info: "Notes stay new until you save and lock.")
                }
                .transition(Style.row)
            }
        }

        LicenceSection(family: family, licensing: LicenceModel.shared)

        if let policy = family.policy {
            ForEach(orderedAccounts(policy), id: \.self) { name in
                NotesSection(family: family, name: name, several: policy.accounts.count > 1)
            }
        }
        if let problem = family.recordProblem {
            Section {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .transition(Style.row)
        }

        AccountsSection(family: family, title: "Locked accounts")

        Section {
            if !family.isLockedAccount {
                LabeledContent {
                    Button(family.hasPendingSettings ? "Added" : "Use My Settings") {
                        family.useMySettingsForLockedAccounts()
                    }
                    .contentTransition(.interpolate)
                    .disabled(family.hasPendingSettings)
                } label: {
                    RowLabel(title: "Give them my settings",
                             info: "Copies the settings in the other tabs to the locked accounts when you lock. Or unlock in the child's account and change them there.")
                }
            }
            LabeledContent {
                Button("Turn Off…", role: .destructive) { confirmingTurnOff = true }
                    .foregroundStyle(.red)
                    .disabled(family.working)
            } label: {
                RowLabel(title: "Turn off family setup",
                         info: "Removes the lock and the notes from every account. Each account goes back to its own settings.")
            }
        }
        .confirmationDialog("Turn off family setup?", isPresented: $confirmingTurnOff) {
            Button("Turn Off", role: .destructive) { Task { await family.turnOff() } }
        } message: {
            Text("The notes are deleted too.")
        }
    }

    /// This account first, if it's locked.
    private func orderedAccounts(_ policy: FamilyPolicy) -> [String] {
        policy.accounts.sorted { a, b in
            if a == family.account { return true }
            if b == family.account { return false }
            return a < b
        }
    }
}

/// What happened in one account while the parent was away.
private struct NotesSection: View {
    let family: FamilyModel
    let name: String
    let several: Bool
    @State private var showEarlier = false

    var body: some View {
        let notes = family.notes(for: name)
        Section {
            if notes.new.isEmpty {
                Text("Nothing new").foregroundStyle(.secondary)
            }
            ForEach(Array(notes.new.prefix(50).enumerated()), id: \.offset) { _, record in
                NoteRow(record: record)
            }
            if !notes.earlier.isEmpty {
                DisclosureRow(title: "Earlier", isExpanded: $showEarlier)
                if showEarlier {
                    ForEach(Array(notes.earlier.enumerated()), id: \.offset) { _, record in
                        NoteRow(record: record).opacity(0.7)
                    }
                    .transition(Style.row)
                }
            }
        } header: {
            HStack(spacing: Style.Space.xs) {
                Text(several ? family.fullName(of: name) : "Notes")
                if let unreadable = family.records[name]?.unreadable, unreadable > 0 {
                    InfoButton("\(unreadable) line\(unreadable == 1 ? "" : "s") in the record aren't ToneDown's. Anyone can add to it, but only an administrator can remove anything.")
                }
                Spacer()
                Text(family.status(of: name)).font(Style.secondary).foregroundStyle(.secondary)
            }
        }
    }
}

private struct NoteRow: View {
    let record: FamilyRecord

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Style.Space.s) {
            Image(systemName: record.isWarning ? "exclamationmark.circle" : "lock.open")
                .foregroundStyle(record.isWarning ? .orange : .secondary)
                .frame(width: Style.iconColumn)
            Text(record.summary())
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Style.Space.s)
            Text(record.time.formatted(date: .abbreviated, time: .shortened)).note()
        }
    }
}

// MARK: - Lock bar

/// Along the bottom of Settings in a locked account, like the padlock in
/// System Settings. Unlocking and saving both show macOS's administrator
/// prompt.
struct LockBar: View {
    @Bindable var family: FamilyModel

    var body: some View {
        HStack(spacing: Style.Space.m) {
            IconButton(symbol: family.isUnlocked ? "lock.open.fill" : "lock.fill",
                       help: family.isUnlocked ? (family.changesNeedLicence ? "Lock without saving"
                           : family.hasUnsavedChanges ? "Save and lock" : "Lock") : "Unlock") {
                if family.isUnlocked && family.changesNeedLicence {
                    family.lockDiscarding()
                } else {
                    Task { family.isUnlocked ? await family.lock() : await family.unlock() }
                }
            }
            .contentTransition(.symbolEffect(.replace))
            .disabled(family.working)
            VStack(alignment: .leading, spacing: 2) {
                if !family.isUnlocked, let discarded = family.discardNotice {
                    Text(discarded).foregroundStyle(.orange)
                        .transition(Style.row)
                }
                Text(message).foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .font(Style.body)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if family.working {
                ProgressView().controlSize(.small)
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .animation(Style.quick, value: family.isUnlocked)
        .animation(Style.motion, value: family.hasUnsavedChanges)
        .animation(Style.motion, value: family.discardNotice)
        .animation(Style.motion, value: family.working)
        .padding(.horizontal, Style.formInset)
        .padding(.vertical, Style.Space.m)
        .background(.bar)
    }

    private var message: String {
        if !family.isUnlocked { return "Locked by a parent. Click the lock to make changes." }
        if family.changesNeedLicence {
            return "This copy has no licence, so changes can't be saved. Click the lock to lock without saving."
        }
        return family.hasUnsavedChanges ? "Click the lock to save your changes." : "Click the lock to lock again."
    }
}
