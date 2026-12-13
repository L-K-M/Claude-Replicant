import SwiftUI
import AppKit

struct ContentView: View {
    @Bindable var manager: ProfileManager

    @State private var selection: Set<UUID> = []
    @State private var editingID: UUID?
    @State private var editingDraft = ""
    @State private var pendingDeleteIDs: Set<UUID> = []
    @State private var showingDeleteConfirm = false
    @State private var pendingTrash: UnlistedProfileData?
    @State private var showingTrashConfirm = false
    @State private var signInCheck: SignInCheck?
    @Environment(\.undoManager) private var envUndoManager
    @Environment(\.openSettings) private var openSettings
    @FocusState private var nameFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ForEach(manager.listedApps.filter { manager.lastKnownBundleStatus(for: $0) != .available }) { app in
                bundleBanner(for: app)
                Divider()
            }
            UpdateBanners(manager: manager)

            List(selection: $selection) {
                // Built-in Default entries sit outside the reorderable
                // ForEach, so they always stay pinned at the top.
                Section("Default") {
                    ForEach(manager.builtInProfiles) { profile in
                        row(for: profile)
                    }
                }

                Section("Profiles") {
                    ForEach(manager.profiles) { profile in
                        row(for: profile)
                    }
                    .onMove(perform: moveProfiles)

                    if manager.profiles.isEmpty {
                        emptyState
                            .frame(maxWidth: .infinity)
                            .listRowSeparator(.hidden)
                    }
                }

                if !manager.unlistedData.isEmpty {
                    unlistedDataSection
                }
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: UUID.self, menu: contextMenuContent, primaryAction: openProfiles)
            .onKeyPress(.return, phases: .down, action: renameOnReturn)
        }
        .frame(minWidth: 460, minHeight: 320)
        // The running count belongs under the window title, where the
        // README says it is; a toolbar status item needed padding hacks
        // inside macOS 26's glass capsules.
        .navigationTitle(AppBranding.name)
        .navigationSubtitle(manager.statusSummary)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    ForEach(ManagedApp.allCases) { app in
                        Button(app.newProfileTitle) { newProfile(app) }
                    }
                } label: {
                    Label("New Profile", systemImage: "plus")
                }
                .help("New Profile (⌘N for Claude, ⌥⌘N for ChatGPT)")
            }
        }
        .task { await manager.monitorRunningProcesses() }
        .alert("Something went wrong", isPresented: errorBinding) {
            Button("OK", role: .cancel) { manager.clearError() }
        } message: {
            Text(manager.lastError ?? "")
        }
        .alert(trashAlertTitle, isPresented: $showingTrashConfirm, presenting: pendingTrash) { data in
            Button("Move to Trash", role: .destructive) { performTrash(data) }
            Button("Cancel", role: .cancel) {}
        } message: { data in
            Text("It holds that \(data.app.name) account's sign-in, settings, and local history. Undo (⌘Z) puts it back until you empty the Trash.")
        }
        .alert(deleteAlertTitle, isPresented: $showingDeleteConfirm) {
            Button("Delete", role: .destructive, action: performDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteAlertMessage)
        }
        .alert(signInCheck?.title ?? "", isPresented: signInCheckBinding, presenting: signInCheck) { check in
            Button("Quit Others and Start") { quitOthersAndStart(check) }
            Button("Start Anyway") { manager.open(id: check.profile.id) }
            Button("Cancel", role: .cancel) {}
        } message: { check in
            Text(check.message)
        }
        .focusedSceneValue(\.profileCommands, commandContext)
        .onAppear {
            syncCommandContext()
            createPendingProfile()
        }
        // With the menu bar item the app outlives this window; the Profiles
        // menu must not act on a selection nobody can see.
        .onDisappear { ProfileCommandCenter.shared.context = ProfileCommandContext() }
        .onChange(of: commandContextSignature) { _, _ in syncCommandContext() }
        .onChange(of: nameFieldFocused) { _, focused in
            // Clicking elsewhere commits an in-progress rename, like Finder.
            if !focused { commitEditing() }
        }
    }

    private func row(for profile: ClaudeProfile) -> some View {
        ProfileRowView(
            manager: manager,
            profile: profile,
            isEditing: editingID == profile.id,
            draft: $editingDraft,
            nameFieldFocused: $nameFieldFocused,
            commitEditing: commitEditing,
            cancelEditing: cancelEditing,
            requestStart: { open(profile) },
            requestRename: { beginRename(profile.id) },
            requestDelete: { requestDelete([profile.id]) },
            requestColor: { setColor($0, for: profile.id) }
        )
        .tag(profile.id)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Isolated Profiles", systemImage: "person.2")
        } description: {
            Text("Default Claude uses your normal login.\nAdd an isolated Claude or ChatGPT profile to run another account alongside it.")
        } actions: {
            ForEach(ManagedApp.allCases) { app in
                Button(app.newProfileTitle) { newProfile(app) }
            }
        }
    }

    /// Shown while a listed app is missing, another app, or a build that cannot run profiles.
    private func bundleBanner(for app: ManagedApp) -> some View {
        let path = MacPlatform.homeRelativePath(of: manager.bundleURL(for: app))
        let title: String
        let detail: String
        switch manager.lastKnownBundleStatus(for: app) {
        case .unsupported:
            title = "\(app.bundleName) cannot run profiles"
            detail = "The app at \(path) is an unsupported build, such as ChatGPT Classic. Install the current \(app.productName) app or locate it."
        case .otherApp:
            title = "The chosen \(app.bundleName) is not \(app.productName)"
            detail = "The app at \(path) is not \(app.productName). \(app.name) profiles cannot start until you locate it."
        case .missing, .available:
            title = "\(app.bundleName) was not found"
            let locations = manager.hasBundleOverride(for: app) ? "Expected at \(path)." : "Checked /Applications and ~/Applications."
            detail = "\(locations) \(app.name) profiles cannot start until you locate it."
        }
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Locate \(app.bundleName)…") { locateBundle(for: app) }
            Button("Settings…") { openSettings() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: Menu commands

    private var selectedProfiles: [ClaudeProfile] {
        manager.listedProfiles.filter { selection.contains($0.id) }
    }

    private var commandContext: ProfileCommandContext {
        let targets = selectedProfiles
        let deletables = targets.filter { !$0.isDefault }
        let runningTargets = targets.filter { manager.isRunning(id: $0.id) }
        // Stop also cancels a start queued behind a quitting instance.
        let stoppableTargets = targets.filter { [.running, .restarting].contains(manager.state(of: $0.id)) }
        let restartableTargets = runningTargets.filter(canRestart)
        var context = ProfileCommandContext()
        context.hasWindow = true
        context.selectionCount = targets.count
        context.canOpen = !targets.isEmpty
        context.canStop = !stoppableTargets.isEmpty
        context.canRestart = !restartableTargets.isEmpty
        context.canRename = editingID == nil && targets.count == 1 && !targets[0].isDefault
        context.canReveal = !targets.isEmpty
        context.canCopyPath = targets.count == 1
        context.canDelete = !deletables.isEmpty
        let launchableApps = manager.listedApps.filter { manager.lastKnownBundleStatus(for: $0) == .available }
        context.canStartAll = manager.listedProfiles.contains {
            launchableApps.contains($0.app) && !manager.isRunning(id: $0.id)
        }
        context.canStopAll = manager.listedProfiles.contains { [.running, .restarting].contains(manager.state(of: $0.id)) }
        context.openTitle = targets.count == 1 ? "Open “\(targets[0].label)”" : "Open \(targets.count) Profiles"
        context.stopTitle = stoppableTargets.count == 1 ? "Stop “\(stoppableTargets[0].label)”" : "Stop \(stoppableTargets.count) Profiles"
        context.restartTitle = restartableTargets.count == 1 ? "Restart “\(restartableTargets[0].label)”" : "Restart \(restartableTargets.count) Profiles"
        context.deleteTitle = deleteTitle(for: deletables)
        context.newProfile = newProfile
        context.openSelected = { openProfiles(selection) }
        context.stopSelected = { stopProfiles(selection) }
        context.restartSelected = { restartProfiles(selection) }
        context.renameSelected = {
            if targets.count == 1 { beginRename(targets[0].id) }
        }
        context.deleteSelected = { requestDelete(selection) }
        context.revealSelected = { reveal(selection) }
        context.copyPathSelected = {
            if targets.count == 1 { MacPlatform.copyPathToPasteboard(targets[0].dataDirectory) }
        }
        context.startAll = manager.startAll
        context.stopAll = manager.stopAll
        return context
    }

    /// Everything the command context depends on, so `onChange` republishes
    /// it to the shared command center on every relevant state change.
    private var commandContextSignature: String {
        let selectionPart = selection.sorted { $0.uuidString < $1.uuidString }
            .map(\.uuidString).joined()
        // The folder can change without the label (re-slugged before first start).
        let profilePart = manager.profiles.map { "\($0.id.uuidString)=\($0.label)@\($0.dataDirectory.path)" }.joined()
        let runningPart = manager.runningProfileIDs.sorted { $0.uuidString < $1.uuidString }
            .map(\.uuidString).joined()
        let restartingPart = manager.listedProfiles.filter { manager.state(of: $0.id) == .restarting }
            .map(\.id.uuidString).joined()
        let editingPart = editingID?.uuidString ?? ""
        let bundlePart = ManagedApp.allCases.map { "\(manager.lastKnownBundleStatus(for: $0))" }.joined(separator: ",")
        return [selectionPart, editingPart, profilePart, runningPart, restartingPart, bundlePart]
            .joined(separator: "|")
    }

    private func syncCommandContext() {
        ProfileCommandCenter.shared.context = commandContext
    }

    private func deleteTitle(for deletables: [ClaudeProfile]) -> String {
        if deletables.count == 1 {
            return "Delete “\(deletables[0].label)”…"
        }
        return "Delete \(deletables.count) Profiles…"
    }

    @ViewBuilder
    private func contextMenuContent(for ids: Set<UUID>) -> some View {
        let targets = manager.listedProfiles.filter { ids.contains($0.id) }
        if targets.isEmpty {
            ForEach(ManagedApp.allCases) { app in
                Button(app.newProfileTitle) { newProfile(app) }
            }
        } else {
            if targets.count == 1 {
                Button("Open “\(targets[0].label)”") { openProfiles(ids) }
            } else {
                Button("Open \(targets.count) Profiles") { openProfiles(ids) }
            }
            if targets.contains(where: { [.running, .restarting].contains(manager.state(of: $0.id)) }) {
                Button("Stop") { stopProfiles(ids) }
            }
            if targets.contains(where: canRestart) {
                Button("Restart") { restartProfiles(ids) }
            }
            if targets.contains(where: { [.stopping, .restarting].contains(manager.state(of: $0.id)) }) {
                Button("Force Quit") { forceQuitProfiles(ids) }
            }
            Divider()
            if targets.count == 1, !targets[0].isDefault {
                Button("Rename…") { beginRename(targets[0].id) }
                ProfileColorMenu(profile: targets[0]) { setColor($0, for: targets[0].id) }
            }
            if targets.count == 1 {
                Toggle("Open at Launch", isOn: Binding(
                    get: { manager.opensAtLaunch(id: targets[0].id) },
                    set: { manager.setOpensAtLaunch($0, id: targets[0].id) }
                ))
            }
            Button("Reveal in Finder") { reveal(ids) }
            if targets.count == 1 {
                Button("Copy Data Folder Path") {
                    MacPlatform.copyPathToPasteboard(targets[0].dataDirectory)
                }
                if let exports = targets[0].terminalExports {
                    Button("Copy Terminal Environment") {
                        MacPlatform.copyToPasteboard(exports)
                    }
                    .help(ProfileRowView.terminalEnvironmentHelp(for: targets[0].app))
                }
            }
            let deletables = targets.filter { !$0.isDefault }
            if !deletables.isEmpty {
                Divider()
                Button(deleteTitle(for: deletables), role: .destructive) {
                    requestDelete(ids)
                }
            }
        }
    }

    // MARK: Actions

    private func newProfile(_ app: ManagedApp) {
        var created: ClaudeProfile?
        performProfileEdit("New Profile") {
            created = try manager.addUntitledProfile(for: app)
        }
        if let created {
            selection = [created.id]
            beginRename(created.id)
        }
    }

    /// File > New Profile chosen while the window was closed. Deferred a
    /// turn so the window's profile list has loaded.
    private func createPendingProfile() {
        guard let app = ProfileCommandCenter.shared.pendingNewProfile else { return }
        ProfileCommandCenter.shared.pendingNewProfile = nil
        DispatchQueue.main.async { newProfile(app) }
    }

    /// "Open" acts like double-clicking a file: start a stopped instance or
    /// bring a running one to the front. Never stops a running profile, and
    /// never fires while a rename text field is active.
    private func openProfiles(_ ids: Set<UUID>) {
        guard editingID == nil else { return }
        let targets = manager.listedProfiles.filter { ids.contains($0.id) }
        if targets.count == 1 {
            open(targets[0])
            return
        }
        for profile in targets {
            manager.open(id: profile.id)
        }
    }

    /// A profile's first start is its sign-in, and the browser's callback
    /// can reach another running instance of the same app instead. Offer
    /// to quit those first.
    private func open(_ profile: ClaudeProfile) {
        let others = manager.otherRunningProfiles(sameAppAs: profile.id)
        guard !manager.isRunning(id: profile.id), manager.needsSignIn(id: profile.id), !others.isEmpty else {
            manager.open(id: profile.id)
            return
        }
        signInCheck = SignInCheck(profile: profile, others: others)
    }

    private func quitOthersAndStart(_ check: SignInCheck) {
        for other in check.others {
            manager.stop(id: other.id)
        }
        manager.open(id: check.profile.id)
    }

    private var signInCheckBinding: Binding<Bool> {
        Binding(
            get: { signInCheck != nil },
            set: { if !$0 { signInCheck = nil } }
        )
    }

    private func stopProfiles(_ ids: Set<UUID>) {
        for profile in manager.listedProfiles where ids.contains(profile.id) {
            manager.stop(id: profile.id)
        }
    }

    /// Restarts only running entries; stopped ones stay stopped.
    private func restartProfiles(_ ids: Set<UUID>) {
        for profile in manager.listedProfiles where ids.contains(profile.id) && canRestart(profile) {
            manager.restart(id: profile.id)
        }
    }

    /// Kills instances that are taking too long to quit.
    private func forceQuitProfiles(_ ids: Set<UUID>) {
        for profile in manager.listedProfiles where ids.contains(profile.id) {
            manager.forceQuit(id: profile.id)
        }
    }

    /// Restart quits first, so offer it only while the app can start again.
    private func canRestart(_ profile: ClaudeProfile) -> Bool {
        manager.isRunning(id: profile.id) && manager.lastKnownBundleStatus(for: profile.app) == .available
    }

    private func reveal(_ ids: Set<UUID>) {
        let urls = manager.listedProfiles
            .filter { ids.contains($0.id) }
            .map(\.dataDirectory)
        MacPlatform.revealInFinder(urls)
    }

    private func locateBundle(for app: ManagedApp) {
        MacPlatform.chooseApplicationBundle(named: app.bundleName) { url in
            if let url { manager.setBundleURL(url, for: app) }
        }
    }

    // MARK: Inline rename

    private func beginRename(_ id: UUID) {
        guard let profile = manager.listedProfiles.first(where: { $0.id == id }),
              !profile.isDefault else { return }
        editingID = id
        editingDraft = profile.label
        nameFieldFocused = true
        // Select the whole name so typing replaces it, like a Finder rename.
        DispatchQueue.main.async {
            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
        }
    }

    /// Return renames the selected profile, like Finder. Handled by the
    /// list rather than the menu so it never fires in other windows. Only a
    /// plain Return: ⌘Return opens and ⇧⌘Return stops through the menu.
    private func renameOnReturn(_ press: KeyPress) -> KeyPress.Result {
        let targets = selectedProfiles
        guard press.modifiers.isDisjoint(with: [.command, .shift, .option, .control]),
              editingID == nil, targets.count == 1, !targets[0].isDefault else { return .ignored }
        beginRename(targets[0].id)
        return .handled
    }

    private func commitEditing() {
        guard let id = editingID else { return }
        // An emptied name keeps the old one, like Finder, instead of an error alert.
        guard ClaudeProfile.normalizedLabel(editingDraft) != nil else {
            cancelEditing()
            return
        }
        editingID = nil
        nameFieldFocused = false
        performProfileEdit("Rename Profile") {
            try manager.renameProfile(id: id, to: editingDraft)
        }
    }

    private func cancelEditing() {
        editingID = nil
        nameFieldFocused = false
    }

    private func setColor(_ color: ProfileColor?, for id: UUID) {
        performProfileEdit("Change Color") {
            try manager.setColor(color, forProfile: id)
        }
    }

    // MARK: Delete

    private func requestDelete(_ ids: Set<UUID>) {
        let deletable = ids.filter { !ClaudeProfile.isBuiltIn(id: $0) }
        guard !deletable.isEmpty else { return }
        pendingDeleteIDs = deletable
        showingDeleteConfirm = true
    }

    private var pendingDeleteProfiles: [ClaudeProfile] {
        manager.listedProfiles.filter { pendingDeleteIDs.contains($0.id) }
    }

    private var deleteAlertTitle: String {
        let targets = pendingDeleteProfiles
        if targets.count == 1 {
            return "Delete “\(targets[0].label)”?"
        }
        return "Delete \(targets.count) Profiles?"
    }

    private var deleteAlertMessage: String {
        let targets = pendingDeleteProfiles
        let running = targets.filter { manager.isRunning(id: $0.id) }.count
        var parts: [String] = []
        if running == 1 {
            parts.append("It is currently running and will be quit first.")
        } else if running > 1 {
            parts.append("\(running) of them are currently running and will be quit first.")
        }
        parts.append("This only removes \(targets.count == 1 ? "it" : "them") from the list. The data stays on disk under Unlisted Data, where you can restore it or move it to the Trash.")
        return parts.joined(separator: " ")
    }

    private func performDelete() {
        let ids = pendingDeleteIDs
        pendingDeleteIDs = []
        selection.subtract(ids)
        performProfileEdit(ids.count > 1 ? "Delete Profiles" : "Delete Profile") {
            for id in ids {
                try manager.removeProfile(id: id)
            }
        }
    }

    // MARK: Unlisted data

    /// Data folders no profile uses, such as a deleted profile's. Rows are
    /// untagged, so they are not part of the profile selection.
    private var unlistedDataSection: some View {
        Section {
            ForEach(manager.unlistedData) { data in
                UnlistedDataRow(
                    data: data,
                    restore: { restoreUnlistedData(data) },
                    moveToTrash: {
                        pendingTrash = data
                        showingTrashConfirm = true
                    }
                )
            }
        } header: {
            Text("Unlisted Data")
        } footer: {
            Text("Folders no profile uses, such as a deleted profile's. Restore one to use that account again.")
        }
    }

    private func restoreUnlistedData(_ data: UnlistedProfileData) {
        var restored: ClaudeProfile?
        performProfileEdit("Restore Profile") {
            restored = try manager.restoreUnlistedData(at: data.directory)
        }
        if let restored { selection = [restored.id] }
    }

    private var trashAlertTitle: String {
        "Move “\(pendingTrash?.directory.lastPathComponent ?? "")” to the Trash?"
    }

    private func performTrash(_ data: UnlistedProfileData) {
        do {
            let trashed = try manager.trashUnlistedData(at: data.directory)
            guard let undoManager else { return }
            Self.registerPutBack(on: undoManager, manager: manager, trashed: trashed, original: data.directory)
        } catch {
            manager.report(error)
        }
    }

    /// Undo moves the folder back from the Trash; redo trashes it again.
    private static func registerPutBack(on undoManager: UndoManager, manager: ProfileManager, trashed: URL, original: URL) {
        undoManager.registerUndo(withTarget: manager) { manager in
            MainActor.assumeIsolated {
                do {
                    try manager.putBackTrashedData(from: trashed, to: original)
                } catch {
                    manager.report(error)
                    return
                }
                registerTrash(on: undoManager, manager: manager, original: original)
            }
        }
        undoManager.setActionName("Move to Trash")
    }

    private static func registerTrash(on undoManager: UndoManager, manager: ProfileManager, original: URL) {
        undoManager.registerUndo(withTarget: manager) { manager in
            MainActor.assumeIsolated {
                do {
                    let trashed = try manager.trashUnlistedData(at: original)
                    registerPutBack(on: undoManager, manager: manager, trashed: trashed, original: original)
                } catch {
                    manager.report(error)
                }
            }
        }
        undoManager.setActionName("Move to Trash")
    }

    // MARK: Undo plumbing

    private func moveProfiles(from source: IndexSet, to destination: Int) {
        performProfileEdit("Reorder Profiles") {
            try manager.moveProfiles(fromOffsets: source, toOffset: destination)
        }
    }

    /// Runs a mutation and registers a snapshot restore on the window's
    /// undo manager. Undo restores the profile list; process state (running
    /// instances) is deliberately not part of it.
    private func performProfileEdit(_ actionName: String, _ mutate: () throws -> Void) {
        let before = manager.profiles
        do {
            try mutate()
        } catch {
            manager.report(error)
            return
        }
        guard manager.profiles != before else { return }
        registerRestore(before, name: actionName)
    }

    /// The window's own undo manager is the canonical place for edits: the
    /// Edit menu's Undo/Redo items route to it through the responder chain,
    /// and it lazily exists for every NSWindow. The environment value is a
    /// (possibly bridged) shortcut to the same object when populated.
    private var undoManager: UndoManager? {
        envUndoManager ?? NSApp.keyWindow?.undoManager ?? NSApp.mainWindow?.undoManager
    }

    private func registerRestore(_ target: [ClaudeProfile], name: String) {
        guard let undoManager else { return }
        Self.registerRestore(on: undoManager, manager: manager, target: target, name: name)
    }

    private static func registerRestore(
        on undoManager: UndoManager,
        manager: ProfileManager,
        target: [ClaudeProfile],
        name: String
    ) {
        let snapshotBefore = manager.profiles
        undoManager.registerUndo(withTarget: manager) { manager in
            // registerUndo handlers are nonisolated; undo is only ever
            // triggered from the menu bar or a shortcut on the main thread.
            MainActor.assumeIsolated {
                // A refused restore changed nothing; there is nothing to redo.
                guard manager.restoreProfiles(target) else { return }
                // Registered while undoing, this becomes the redo action.
                registerRestore(on: undoManager, manager: manager, target: snapshotBefore, name: name)
            }
        }
        undoManager.setActionName(name)
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { manager.lastError != nil },
            set: { if !$0 { manager.clearError() } }
        )
    }
}

/// A first start while other instances of the same app are running.
private struct SignInCheck {
    let profile: ClaudeProfile
    let others: [ClaudeProfile]

    var title: String {
        "Quit other \(profile.app.name) instances before signing in?"
    }

    var message: String {
        let names = others.map { "“\($0.label)”" }.joined(separator: ", ")
        return "“\(profile.label)” has not been signed in yet. Sign-in links from your browser can open in a running instance (\(names)) instead of this one. Quit Others stops them; their logins are kept."
    }
}
