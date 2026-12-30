import XCTest
@testable import claude_many

/// Records launches instead of spawning real processes, so the manager's
/// behavior can be tested without touching Claude. Only ever touched from
/// the main actor (the manager and the tests are both main-actor isolated),
/// so unchecked Sendable is safe here.
final class FakeClaudeLauncher: ClaudeLauncher, @unchecked Sendable {
    struct LaunchRecord: Equatable {
        let app: ManagedApp
        let executable: URL
        let location: ClaudeInstanceLocation
        var dataDirectory: URL? { location.dataDirectory }
    }

    private(set) var launches: [LaunchRecord] = []
    private(set) var launchedHandles: [FakeClaudeProcess] = []
    var shouldThrow: (any Error)?
    /// Handles `runningHandles(app:executables:)` returns for their app,
    /// simulating live processes discovered at load time (e.g. left over
    /// from a relaunch).
    var runningHandlesToReturn: [FakeClaudeProcess] = []
    /// When true, a launched process is already dead by the time launch()
    /// returns (it exited before the manager could attach its handler).
    var launchReturnsDeadHandle = false
    private(set) var discoveryCalls = 0
    private(set) var activatedPIDs: [Int32] = []
    /// When set, launch() throws this error once that many launches have
    /// already succeeded — a later profile failing while earlier ones started.
    var errorAfterLaunchCount: (count: Int, error: any Error)?

    func launch(app: ManagedApp, executable: URL, location: ClaudeInstanceLocation) throws -> ClaudeProcessHandle {
        if let errorAfterLaunchCount, launches.count >= errorAfterLaunchCount.count {
            throw errorAfterLaunchCount.error
        }
        if let shouldThrow { throw shouldThrow }
        launches.append(LaunchRecord(app: app, executable: executable, location: location))
        let handle = FakeClaudeProcess(app: app, dataDirectory: location.dataDirectory)
        launchedHandles.append(handle)
        if launchReturnsDeadHandle {
            handle.simulateExit()
        }
        return handle
    }

    func runningHandles(app: ManagedApp, executables: [URL]) -> [ClaudeProcessHandle] {
        discoveryCalls += 1
        return runningHandlesToReturn.filter { $0.app == app }
    }

    func activate(handle: ClaudeProcessHandle) {
        activatedPIDs.append(handle.processIdentifier)
    }
}

/// A minimal app bundle: the folders and the Info.plist identity the
/// manager checks before it starts or discovers an app.
enum TestBundle {
    static let claudeIdentifier = "com.anthropic.claudefordesktop"

    static func make(at bundle: URL, identifier: String = claudeIdentifier) throws {
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS", isDirectory: true),
                                                withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier],
                                                      format: .xml, options: 0)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
    }
}

final class FakeClaudeProcess: ClaudeProcessHandle, @unchecked Sendable {
    var processIdentifier: Int32 { 4242 }
    let app: ManagedApp
    let dataDirectory: URL?
    private(set) var terminationRequested = false
    private(set) var signaled = false
    private(set) var forceKilled = false
    private(set) var exited = false
    /// A process stuck in the kernel, which not even SIGKILL ends.
    var survivesKill = false
    var terminationHandler: (@Sendable () -> Void)?

    /// Models reality: SIGTERM leaves the process alive until it actually
    /// exits, so terminate() does not end the process by itself.
    var isRunning: Bool { !exited }

    init(app: ManagedApp = .claude, dataDirectory: URL? = nil) {
        self.app = app
        self.dataDirectory = dataDirectory
    }

    func terminate() { terminationRequested = true }
    func sendTerminationSignal() { signaled = true }
    func terminateForcefully() {
        forceKilled = true
        if !survivesKill { exited = true }
    }

    /// Simulates the process exiting on its own (after SIGTERM or on its own).
    func simulateExit() {
        exited = true
        terminationHandler?()
    }
}

@MainActor
final class ProfileManagerTests: XCTestCase {
    private var tempDir: URL!
    private var launcher: FakeClaudeLauncher!
    private var manager: ProfileManager!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-many-mgr-\(UUID().uuidString)", isDirectory: true)
        defaultsSuiteName = "claude-many-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        launcher = FakeClaudeLauncher()
        manager = makeManager()
    }

    override func tearDown() async throws {
        manager.stopAll()
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeManager() -> ProfileManager {
        ProfileManager(
            store: ProfileStore(fileURL: tempDir.appendingPathComponent("profiles.json")),
            launcher: launcher,
            claudeBundleURL: tempDir.appendingPathComponent("Claude.app"),
            defaults: defaults,
            dataRootDirectory: tempDir.appendingPathComponent("Profiles")
        )
    }

    private var applicationDirectories: ApplicationDirectories {
        ApplicationDirectories(system: tempDir.appendingPathComponent("Applications", isDirectory: true),
                               user: tempDir.appendingPathComponent("Home/Applications", isDirectory: true))
    }

    private func makeManagerWithoutBundleOverride() -> ProfileManager {
        ProfileManager(
            store: ProfileStore(fileURL: tempDir.appendingPathComponent("profiles.json")),
            launcher: launcher,
            applicationDirectories: applicationDirectories,
            defaults: defaults,
            dataRootDirectory: tempDir.appendingPathComponent("Profiles")
        )
    }

    private func makeBundle() throws {
        try TestBundle.make(at: tempDir.appendingPathComponent("Claude.app", isDirectory: true))
    }

    // MARK: Slugging

    func testSlugGeneration() {
        XCTAssertEqual(ProfileManager.slug(for: "My Work"), "my-work")
        XCTAssertEqual(ProfileManager.slug(for: "My  Work!! (2)"), "my-work-2")
        XCTAssertEqual(ProfileManager.slug(for: "Ötzi's äccount"), "ötzi-s-äccount")
        XCTAssertEqual(ProfileManager.slug(for: "   "), "profile")
        XCTAssertEqual(ProfileManager.slug(for: "Claude"), "claude")
        // A combining mark with no letter before it would fuse with a dash.
        XCTAssertEqual(ProfileManager.slug(for: "Work \u{301}"), "work")
        XCTAssertEqual(ProfileManager.slug(for: "\u{301}Work"), "work")
        XCTAssertEqual(ProfileManager.slug(for: "a -\u{301}b"), "a-b")
        // A halfwidth sound mark is a letter (Lm) that still fuses with a dash.
        XCTAssertEqual(ProfileManager.slug(for: "Work-\u{FF9E}"), "work")
    }

    func testVeryLongNamesStillGetAFolderTheFileSystemAccepts() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: String(repeating: "Ångström ", count: 40))

        // The URL may come back decomposed on macOS ("å" as a + ring); compare precomposed.
        let name = profile.dataDirectory.lastPathComponent.precomposedStringWithCanonicalMapping
        XCTAssertLessThanOrEqual(name.utf8.count, ProfileManager.maximumSlugLength)
        XCTAssertFalse(name.hasSuffix("-"))
        XCTAssertNoThrow(try manager.start(id: profile.id), "the folder is created on first start")
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.dataDirectory.path))
        // The name as the file system stored it, decomposed or not, stays well under 255 bytes.
        let stored = try FileManager.default.contentsOfDirectory(atPath: manager.dataRootDirectory.path)
        XCTAssertEqual(stored.count, 1)
        XCTAssertLessThan(try XCTUnwrap(stored.first).utf8.count, 255)
    }

    func testProfilesSavedWithAnOverlongFolderAreRepairedOnLoad() throws {
        try makeBundle()
        let overlong = manager.dataRootDirectory.appendingPathComponent(String(repeating: "work", count: 70), isDirectory: true)
        let saved = ClaudeProfile(label: String(repeating: "Work", count: 70), dataDirectory: overlong)
        try manager.store.save([saved])

        let reloaded = makeManager()
        reloaded.load()

        let repaired = try XCTUnwrap(reloaded.profiles.first)
        XCTAssertEqual(repaired.id, saved.id)
        XCTAssertEqual(repaired.dataDirectory.lastPathComponent.utf8.count, ProfileManager.maximumSlugLength)
        XCTAssertEqual(try reloaded.store.load(), [repaired], "the repair is saved")
        XCTAssertNoThrow(try reloaded.start(id: saved.id))
    }

    func testARepairedFolderNeverTakesAnExistingFolder() throws {
        let label = String(repeating: "Work", count: 70)
        let overlong = manager.dataRootDirectory.appendingPathComponent(String(repeating: "work", count: 70), isDirectory: true)
        // Another account's data already sits under the capped name.
        let capped = manager.dataRootDirectory.appendingPathComponent(ProfileManager.slug(for: label), isDirectory: true)
        try FileManager.default.createDirectory(at: capped, withIntermediateDirectories: true)
        try manager.store.save([ClaudeProfile(label: label, dataDirectory: overlong)])

        let reloaded = makeManager()
        reloaded.load()

        let repaired = try XCTUnwrap(reloaded.profiles.first).dataDirectory
        XCTAssertEqual(repaired.lastPathComponent, capped.lastPathComponent + "-2")
    }

    func testARepairedFolderNeverTakesAnotherProfilesFolderName() throws {
        let label = String(repeating: "Work", count: 70)
        let overlong = manager.dataRootDirectory.appendingPathComponent(String(repeating: "work", count: 70), isDirectory: true)
        // Saved, never started: its folder does not exist yet.
        let capped = manager.dataRootDirectory.appendingPathComponent(ProfileManager.slug(for: label), isDirectory: true)
        try manager.store.save([ClaudeProfile(label: "Other", dataDirectory: capped),
                                ClaudeProfile(label: label, dataDirectory: overlong)])

        let reloaded = makeManager()
        reloaded.load()

        XCTAssertEqual(reloaded.profiles.map(\.dataDirectory.lastPathComponent),
                       [capped.lastPathComponent, capped.lastPathComponent + "-2"])
    }

    func testLegalFolderNamesAreNeverRepaired() throws {
        // A capped name plus a uniqueness suffix is longer than the cap but valid.
        let suffixed = manager.dataRootDirectory.appendingPathComponent(
            String(repeating: "a", count: ProfileManager.maximumSlugLength) + "-2", isDirectory: true)
        let started = manager.dataRootDirectory.appendingPathComponent(String(repeating: "b", count: 200), isDirectory: true)
        try FileManager.default.createDirectory(at: started, withIntermediateDirectories: true)
        // 172 bytes precomposed, 258 decomposed: over the limit as measured, yet it exists with data.
        let inUse = manager.dataRootDirectory.appendingPathComponent(String(repeating: "å", count: 86), isDirectory: true)
        try FileManager.default.createDirectory(at: inUse, withIntermediateDirectories: true)
        let saved = [ClaudeProfile(label: "Never started", dataDirectory: suffixed),
                     ClaudeProfile(label: "Started", dataDirectory: started),
                     ClaudeProfile(label: "Started with marks", dataDirectory: inUse)]
        try manager.store.save(saved)

        let reloaded = makeManager()
        reloaded.load()
        reloaded.load()

        XCTAssertEqual(reloaded.profiles.map(\.dataDirectory), saved.map(\.dataDirectory))
    }

    func testLongNamesSharingAPrefixGetSeparateFolders() throws {
        let prefix = String(repeating: "a", count: ProfileManager.maximumSlugLength)
        let first = try manager.addProfile(named: prefix + " one")
        let second = try manager.addProfile(named: prefix + " two")
        XCTAssertNotEqual(first.dataDirectory, second.dataDirectory)
        XCTAssertEqual(second.dataDirectory.lastPathComponent, prefix + "-2")
    }

    func testCappedSlugsNeverEndInADashOrComeOutEmpty() {
        XCTAssertEqual(ProfileManager.slug(for: String(repeating: "a", count: 63) + " bc"),
                       String(repeating: "a", count: 63))
        // One character made of a letter and many combining marks is longer than the cap.
        let stacked = "e" + String(repeating: "\u{0301}", count: 40)
        XCTAssertEqual(ProfileManager.slug(for: stacked), "profile",
                       "an empty slug would put the profile in the shared Profiles folder")
    }

    // MARK: Add / rename / remove

    func testAddProfileCreatesUniqueDataDirsUnderProfilesRoot() throws {
        let p1 = try manager.addProfile(named: "Work")
        let p2 = try manager.addProfile(named: "Personal")
        let p3 = try manager.addProfile(named: "Work") // same label -> unique dir

        XCTAssertEqual(manager.profiles.count, 3)
        let slash = CharacterSet(charactersIn: "/")
        XCTAssertEqual(p1.dataDirectory.deletingLastPathComponent().path.trimmingCharacters(in: slash),
                       manager.dataRootDirectory.path.trimmingCharacters(in: slash))
        XCTAssertEqual(p2.dataDirectory.lastPathComponent, "personal")
        XCTAssertEqual(p3.dataDirectory.lastPathComponent, "work-2")
        XCTAssertNotEqual(p1.dataDirectory, p2.dataDirectory)
        XCTAssertNotEqual(p1.dataDirectory, p3.dataDirectory)
        XCTAssertTrue(p1.dataDirectory.path.hasPrefix(tempDir.path), "data dirs must stay in the scratch root")
    }

    func testAddProfileRejectsEmptyName() {
        XCTAssertThrowsError(try manager.addProfile(named: "   ")) { error in
            XCTAssertEqual(error as? ProfileManagerError, .invalidLabel)
        }
        XCTAssertEqual(manager.profiles.count, 0)
    }

    func testAddProfilePersistsImmediately() throws {
        let profile = try manager.addProfile(named: "Persisted")
        let reloaded = ProfileManager(store: manager.store, launcher: launcher, claudeBundleURL: manager.bundleURL(for: .claude))
        reloaded.load()
        XCTAssertEqual(reloaded.profiles, [profile])
    }

    func testRenameProfile() throws {
        let profile = try manager.addProfile(named: "Before")
        try FileManager.default.createDirectory(at: profile.dataDirectory, withIntermediateDirectories: true)
        try manager.renameProfile(id: profile.id, to: "After")
        XCTAssertEqual(manager.profiles.first?.label, "After")
        XCTAssertEqual(manager.profiles.first?.dataDirectory, profile.dataDirectory, "renaming must not move the data dir")
    }

    func testNamesAreTrimmedAndBlankNamesAreNoNames() {
        XCTAssertEqual(ClaudeProfile.normalizedLabel("  Work \n"), "Work")
        XCTAssertNil(ClaudeProfile.normalizedLabel(""))
        XCTAssertNil(ClaudeProfile.normalizedLabel(" \t\n "), "the rename field reverts on this instead of failing")
    }

    func testRenameBeforeFirstStartNamesTheDataFolderAfterTheProfile() throws {
        try FileManager.default.createDirectory(at: manager.dataRootDirectory.appendingPathComponent("work"),
                                                withIntermediateDirectories: true)
        let profile = try manager.addUntitledProfile(for: .claude)

        try manager.renameProfile(id: profile.id, to: "Work")

        let renamed = try XCTUnwrap(manager.profiles.first)
        XCTAssertEqual(renamed.id, profile.id)
        XCTAssertEqual(renamed.dataDirectory.lastPathComponent, "work-2", "an existing folder is never reused")
        XCTAssertEqual(try manager.store.load(), [renamed])
    }

    func testARenameThatAlreadyFitsKeepsItsNumberedFolder() throws {
        try manager.addProfile(named: "Work")
        let second = try manager.addUntitledProfile(for: .claude)
        try manager.renameProfile(id: second.id, to: "Work")
        let numbered = try XCTUnwrap(manager.profiles.last).dataDirectory
        XCTAssertEqual(numbered.lastPathComponent, "work-2")

        try manager.renameProfile(id: second.id, to: "work")
        XCTAssertEqual(manager.profiles.last?.dataDirectory, numbered, "work-2 already fits; no new folder name")
    }

    func testRenameToTheSameSlugKeepsTheDataFolder() throws {
        let profile = try manager.addProfile(named: "Work")
        try manager.renameProfile(id: profile.id, to: "work")
        XCTAssertEqual(manager.profiles.first?.dataDirectory, profile.dataDirectory)
    }

    func testUndoNeverLeavesTwoProfilesInOneFolder() throws {
        try makeBundle()
        let first = try manager.addUntitledProfile(for: .claude)
        let second = try manager.addProfile(named: "Work")
        let beforeSecondRename = manager.profiles
        try manager.renameProfile(id: second.id, to: "Play")
        let beforeFirstRename = manager.profiles
        // "work" was given up, but undo may need it back, so it stays reserved and
        // the first profile gets "work-2".
        try manager.renameProfile(id: first.id, to: "Work")
        try manager.start(id: first.id)
        let folderInUse = try XCTUnwrap(manager.profiles.first { $0.id == first.id }).dataDirectory

        manager.restoreProfiles(beforeFirstRename)
        manager.restoreProfiles(beforeSecondRename)

        let folders = manager.profiles.map(\.dataDirectory.path)
        XCTAssertEqual(Set(folders).count, folders.count, "each profile needs its own folder: \(folders)")
        XCTAssertEqual(manager.profiles.first { $0.id == first.id }?.dataDirectory, folderInUse,
                       "the running profile keeps the folder it uses")
        XCTAssertEqual(manager.profiles.first { $0.id == second.id }?.label, "Work")
        XCTAssertEqual(try manager.store.load().map(\.dataDirectory), manager.profiles.map(\.dataDirectory))
    }

    func testUndoKeepsTheUsedFolderWhenTheOldNameExistsToo() throws {
        try makeBundle()
        let profile = try manager.addUntitledProfile(for: .claude)
        let beforeRename = manager.profiles
        try manager.renameProfile(id: profile.id, to: "Work")
        try manager.start(id: profile.id)
        let folderInUse = try XCTUnwrap(manager.profiles.first).dataDirectory
        // A later profile used the freed placeholder folder and was deleted; its data stays.
        try FileManager.default.createDirectory(at: try XCTUnwrap(beforeRename.first).dataDirectory,
                                                withIntermediateDirectories: true)

        manager.restoreProfiles(beforeRename)

        XCTAssertEqual(manager.profiles.first?.dataDirectory, folderInUse,
                       "undo must not move a profile into another profile's leftover data")
    }

    func testUndoNeverRestoresAFolderThatAppearedSince() throws {
        let profile = try manager.addUntitledProfile(for: .claude)
        let beforeRename = manager.profiles
        try manager.renameProfile(id: profile.id, to: "Work")
        let renamedFolder = try XCTUnwrap(manager.profiles.first).dataDirectory
        // Something else created the old folder in the meantime, e.g. a restored backup.
        try FileManager.default.createDirectory(at: profile.dataDirectory, withIntermediateDirectories: true)

        manager.restoreProfiles(beforeRename)

        XCTAssertEqual(manager.profiles.first?.label, profile.label)
        XCTAssertEqual(manager.profiles.first?.dataDirectory, renamedFolder)
    }

    func testUndoNeverPointsAProfileAtAnotherProfilesLeftoverFolder() throws {
        try makeBundle()
        let first = try manager.addUntitledProfile(for: .claude)
        let beforeRename = manager.profiles
        try manager.renameProfile(id: first.id, to: "Work")
        // A second untitled profile must not get the folder name the first one gave up.
        let second = try manager.addUntitledProfile(for: .claude)
        XCTAssertEqual(second.dataDirectory.lastPathComponent, "new-claude-profile-2",
                       "a folder name is never handed out twice in a session")
        try manager.start(id: second.id)
        manager.stop(id: second.id)
        try manager.removeProfile(id: second.id)

        manager.restoreProfiles(beforeRename)

        XCTAssertNotEqual(manager.profiles.first?.dataDirectory, second.dataDirectory,
                          "undo must never bind a profile to another account's data")
    }

    func testRenameNeverRepointsARunningProfile() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        // The folder was trashed in Finder while the instance runs.
        try FileManager.default.removeItem(at: profile.dataDirectory)

        try manager.renameProfile(id: profile.id, to: "Personal")
        XCTAssertEqual(manager.profiles.first?.dataDirectory, profile.dataDirectory)
    }

    func testUndoingARenameKeepsTheFolderAStartedProfileUses() throws {
        try makeBundle()
        let profile = try manager.addUntitledProfile(for: .claude)
        let beforeRename = manager.profiles
        try manager.renameProfile(id: profile.id, to: "Work")
        try manager.start(id: profile.id)
        let folderInUse = try XCTUnwrap(manager.profiles.first).dataDirectory

        manager.restoreProfiles(beforeRename)

        XCTAssertEqual(manager.profiles.first?.label, profile.label)
        XCTAssertEqual(manager.profiles.first?.dataDirectory, folderInUse,
                       "undo must not point a started profile at a folder it never used")
        XCTAssertTrue(manager.isRunning(id: profile.id))
    }

    func testRenameProfileRejectsEmptyName() throws {
        let profile = try manager.addProfile(named: "Before")
        XCTAssertThrowsError(try manager.renameProfile(id: profile.id, to: " ")) { error in
            XCTAssertEqual(error as? ProfileManagerError, .invalidLabel)
        }
        XCTAssertEqual(manager.profiles.first?.label, "Before")
    }

    func testRemoveProfileStopsItFirst() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Temp")
        try manager.start(id: profile.id)
        XCTAssertTrue(manager.isRunning(id: profile.id))

        try manager.removeProfile(id: profile.id)
        XCTAssertEqual(manager.profiles, [])
        XCTAssertFalse(manager.isRunning(id: profile.id))
        XCTAssertTrue(launcher.launchedHandles.last?.terminationRequested == true, "running profile must be stopped on removal")
    }

    func testRemoveProfileKeepsDataDirectoryOnDisk() throws {
        let profile = try manager.addProfile(named: "KeepMe")
        try FileManager.default.createDirectory(at: profile.dataDirectory, withIntermediateDirectories: true)
        try manager.removeProfile(id: profile.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.dataDirectory.path))
    }

    // MARK: Start

    func testStartFailsWithFriendlyErrorWhenBundleMissing() throws {
        let profile = try manager.addProfile(named: "X")
        XCTAssertThrowsError(try manager.start(id: profile.id)) { error in
            XCTAssertEqual(error as? ProfileManagerError,
                           .bundleMissing(app: .claude, path: tempDir.appendingPathComponent("Claude.app").path))
        }
        XCTAssertEqual(launcher.launches.count, 0)
        XCTAssertFalse(manager.isRunning(id: profile.id))
    }

    func testStartLaunchesWithProfileDataDirectory() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Env Check")
        try manager.start(id: profile.id)

        XCTAssertTrue(manager.isRunning(id: profile.id))
        XCTAssertEqual(launcher.launches.count, 1)
        let record = try XCTUnwrap(launcher.launches.first)
        XCTAssertEqual(record.executable.path,
                       tempDir.appendingPathComponent("Claude.app/Contents/MacOS/Claude").path)
        XCTAssertEqual(record.dataDirectory, profile.dataDirectory)
    }

    func testStartCreatesDataDirectoryLazily() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Lazy")
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.dataDirectory.path))
        try manager.start(id: profile.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.dataDirectory.path))
    }

    func testStartIsIdempotentWhileRunning() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Once")
        try manager.start(id: profile.id)
        try manager.start(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 1)
    }

    func testStartUnknownProfileThrows() {
        XCTAssertThrowsError(try manager.start(id: UUID())) { error in
            XCTAssertEqual(error as? ProfileManagerError, .profileNotFound)
        }
    }

    func testStartAfterExternalExitCanRestart() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Restart")
        try manager.start(id: profile.id)
        let handle = launcher.launchedHandles.first!

        handle.simulateExit()
        let expectation = expectation(description: "termination observed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2)
        XCTAssertFalse(manager.isRunning(id: profile.id))

        try manager.start(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 2)
        XCTAssertTrue(manager.isRunning(id: profile.id))
    }

    func testQuickStopStartCannotLaunchDuplicateWhileOldProcessAlive() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Quick")
        try manager.start(id: profile.id)
        let first = try XCTUnwrap(launcher.launchedHandles.first)

        manager.stop(id: profile.id)
        XCTAssertFalse(manager.isRunning(id: profile.id), "stop reports stopped immediately")
        XCTAssertTrue(first.isRunning, "fake models the SIGTERM grace window: the old process is still alive")

        XCTAssertThrowsError(try manager.start(id: profile.id)) { error in
            XCTAssertEqual(error as? ProfileManagerError, .stopInProgress)
        }
        XCTAssertEqual(launcher.launches.count, 1, "no duplicate may be launched into a data dir the old process still owns")

        first.simulateExit()
        let expectation = expectation(description: "termination observed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2)

        try manager.start(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 2, "start works once the old process has actually exited")
        XCTAssertTrue(manager.isRunning(id: profile.id))
    }

    func testStartReconcilesProcessThatExitedBeforeHandlerAssignment() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "FastExit")
        launcher.launchReturnsDeadHandle = true

        try manager.start(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertFalse(manager.isRunning(id: profile.id),
                       "a process that died before the handler was attached must not stick as Running")

        launcher.launchReturnsDeadHandle = false
        try manager.start(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 2, "the profile must be startable again")
        XCTAssertTrue(manager.isRunning(id: profile.id))
    }

    // MARK: Stopping and restart

    /// Runs the termination handler's hop to the main queue.
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testStoppingIsShownUntilTheOldProcessExits() async throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        XCTAssertEqual(manager.state(of: profile.id), .running)

        manager.stop(id: profile.id)
        XCTAssertEqual(manager.state(of: profile.id), .stopping)
        XCTAssertFalse(manager.isRunning(id: profile.id))

        try XCTUnwrap(launcher.launchedHandles.first).simulateExit()
        await drainMainQueue()
        XCTAssertEqual(manager.state(of: profile.id), .stopped)
    }

    func testRestartStartsAgainOnceTheOldProcessExits() async throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        let first = try XCTUnwrap(launcher.launchedHandles.first)

        manager.restart(id: profile.id)
        XCTAssertTrue(first.terminationRequested)
        XCTAssertEqual(manager.state(of: profile.id), .restarting)
        XCTAssertEqual(launcher.launches.count, 1, "never two instances in one data folder")

        first.simulateExit()
        await drainMainQueue()
        XCTAssertEqual(launcher.launches.count, 2)
        XCTAssertEqual(launcher.launches.last?.location, profile.location)
        XCTAssertEqual(manager.state(of: profile.id), .running)
        XCTAssertNil(manager.lastError)
    }

    func testRestartKeepsTheInstanceRunningWhenTheAppCannotStartAgain() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        let first = try XCTUnwrap(launcher.launchedHandles.first)
        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("Claude.app"))

        manager.restart(id: profile.id)
        XCTAssertFalse(first.terminationRequested, "a restart that cannot start again must not quit")
        XCTAssertEqual(manager.state(of: profile.id), .running)
        XCTAssertEqual(manager.lastError,
                       ProfileManagerError.bundleMissing(
                           app: .claude, path: tempDir.appendingPathComponent("Claude.app").path
                       ).errorDescription)
    }

    func testRestartOfAStoppedProfileStartsIt() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        manager.restart(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertEqual(manager.state(of: profile.id), .running)
    }

    func testOpeningAStoppingProfileStartsItAfterExitInsteadOfFailing() async throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        manager.stop(id: profile.id)

        manager.open(id: profile.id)
        XCTAssertNil(manager.lastError, "no \"still shutting down\" error for a double-click")
        XCTAssertEqual(manager.state(of: profile.id), .restarting)

        try XCTUnwrap(launcher.launchedHandles.first).simulateExit()
        await drainMainQueue()
        XCTAssertEqual(launcher.launches.count, 2)
        XCTAssertEqual(manager.state(of: profile.id), .running)
    }

    func testStopCancelsAPendingRestart() async throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        manager.restart(id: profile.id)

        manager.stop(id: profile.id)
        XCTAssertEqual(manager.state(of: profile.id), .stopping)

        try XCTUnwrap(launcher.launchedHandles.first).simulateExit()
        await drainMainQueue()
        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertEqual(manager.state(of: profile.id), .stopped)
    }

    func testStopAllCancelsQueuedRestarts() async throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        manager.restart(id: profile.id)
        XCTAssertEqual(manager.state(of: profile.id), .restarting)

        manager.stopAll()
        XCTAssertEqual(manager.state(of: profile.id), .stopping)

        try XCTUnwrap(launcher.launchedHandles.first).simulateExit()
        await drainMainQueue()
        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertEqual(manager.state(of: profile.id), .stopped)
    }

    func testAQueuedStartForAnEntryNoLongerListedIsDropped() async throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        manager.restart(id: profile.id)
        try manager.removeProfile(id: profile.id)

        try XCTUnwrap(launcher.launchedHandles.first).simulateExit()
        await drainMainQueue()
        XCTAssertNil(manager.lastError)
        XCTAssertEqual(launcher.launches.count, 1)
    }

    func testStartAllStartsStoppingProfilesOnceTheyExit() async throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        manager.stop(id: profile.id)

        manager.startAll()
        XCTAssertNil(manager.lastError)
        XCTAssertTrue(manager.isRunning(id: ClaudeProfile.standard.id))
        XCTAssertEqual(manager.state(of: profile.id), .restarting)

        try XCTUnwrap(launcher.launchedHandles.first).simulateExit()
        await drainMainQueue()
        XCTAssertEqual(manager.state(of: profile.id), .running)
    }

    // MARK: First sign-in

    func testOnlyANeverStartedProfileNeedsASignIn() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        XCTAssertTrue(manager.needsSignIn(id: profile.id))
        XCTAssertFalse(manager.needsSignIn(id: ClaudeProfile.standard.id), "the default entry uses the normal login")

        try manager.start(id: profile.id)
        XCTAssertFalse(manager.needsSignIn(id: profile.id))
    }

    func testOtherRunningInstancesAreThoseOfTheSameApp() throws {
        try makeBundle()
        let work = try manager.addProfile(named: "Work")
        let personal = try manager.addProfile(named: "Personal")
        let research = try manager.addProfile(named: "Research", app: .chatGPT)
        try manager.start(id: ClaudeProfile.standard.id)
        try manager.start(id: work.id)

        XCTAssertEqual(manager.otherRunningProfiles(sameAppAs: personal.id).map(\.id),
                       [ClaudeProfile.standard.id, work.id])
        XCTAssertEqual(manager.otherRunningProfiles(sameAppAs: work.id).map(\.id), [ClaudeProfile.standard.id])
        XCTAssertEqual(manager.otherRunningProfiles(sameAppAs: research.id), [])
    }

    // MARK: Stop

    func testStopMarksProfileStoppedAndTerminatesProcess() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "StopMe")
        try manager.start(id: profile.id)

        manager.stop(id: profile.id)
        XCTAssertFalse(manager.isRunning(id: profile.id), "stop must take effect immediately")
        XCTAssertTrue(launcher.launchedHandles.first?.terminationRequested == true)
    }

    func testStopOfStoppedProfileIsNoOp() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Idle")
        manager.stop(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 0)
    }

    // MARK: Relaunch reconciliation

    func testLoadMarksProfileRunningWhenLiveProcessOwnsItsDataDir() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Leftover")
        let leftover = FakeClaudeProcess(dataDirectory: profile.dataDirectory)
        launcher.runningHandlesToReturn = [leftover]

        let reloaded = makeManager()
        reloaded.load()

        XCTAssertTrue(reloaded.isRunning(id: profile.id),
                      "a leftover instance must show as running after relaunch")

        try reloaded.start(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 0,
                       "start must not spawn a duplicate into a data dir a live process owns")
        XCTAssertTrue(reloaded.isRunning(id: profile.id))

        reloaded.stop(id: profile.id)
        XCTAssertTrue(leftover.terminationRequested, "stop must terminate the leftover instance")

        leftover.simulateExit()
        let expectation = expectation(description: "leftover termination observed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2)
        XCTAssertFalse(reloaded.isRunning(id: profile.id), "state must clean up when the leftover exits")

        try reloaded.start(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 1, "the profile must be startable again")
        XCTAssertTrue(reloaded.isRunning(id: profile.id))
    }

    func testLoadIgnoresLiveProcessesWithoutAMatchingProfile() throws {
        let profile = try manager.addProfile(named: "Only")
        let foreign = FakeClaudeProcess(dataDirectory: tempDir.appendingPathComponent("elsewhere"))
        launcher.runningHandlesToReturn = [foreign]

        let reloaded = makeManager()
        reloaded.load()

        XCTAssertFalse(reloaded.isRunning(id: profile.id),
                       "a process owning a different data dir must not mark the profile running")
        XCTAssertEqual(launcher.launches.count, 0)
    }

    func testLoadMatchesEquivalentDataDirectoryPaths() throws {
        let profile = try manager.addProfile(named: "Work")
        let equivalent = profile.dataDirectory.deletingLastPathComponent()
            .appendingPathComponent("unused/../work", isDirectory: true)
        launcher.runningHandlesToReturn = [FakeClaudeProcess(dataDirectory: equivalent)]

        let reloaded = makeManager()
        reloaded.load()

        XCTAssertTrue(reloaded.isRunning(id: profile.id))
        XCTAssertEqual(reloaded.profiles.first?.dataDirectory, profile.dataDirectory,
                       "matching must not rewrite the persisted path")
    }

    // MARK: Persistence across instances

    func testProfilesSurviveManagerRecreation() throws {
        try manager.addProfile(named: "Alpha")
        try manager.addProfile(named: "Beta")

        let reloaded = makeManager()
        reloaded.load()
        XCTAssertEqual(reloaded.profiles.map(\.label), ["Alpha", "Beta"])
        XCTAssertEqual(reloaded.profiles, manager.profiles)
    }

    func testLoadReportsErrorOnCorruptStore() throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: tempDir.appendingPathComponent("profiles.json").path,
                                       contents: Data("garbage".utf8))
        let corrupt = makeManager()
        corrupt.load()
        XCTAssertNotNil(corrupt.lastError)
        XCTAssertEqual(corrupt.profiles, [])
    }

    func testUnreadableProfileListSurvivesTheNextSave() throws {
        let original = Data("garbage".utf8)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try original.write(to: manager.store.fileURL)

        manager.load()
        try manager.addProfile(named: "Work")

        XCTAssertEqual(try unreadableListCopies(), [original],
                       "the only copy of the old list must not be overwritten by the next save")
        XCTAssertEqual(try manager.store.load().map(\.label), ["Work"])
    }

    func testReadableProfilesLoadWhenOtherEntriesAreUnreadable() throws {
        let readable = ClaudeProfile(label: "Work", dataDirectory: tempDir.appendingPathComponent("Profiles/work", isDirectory: true))
        try manager.store.save([readable])
        // An entry from a newer version, e.g. after a downgrade, must not take the rest down with it.
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manager.store.fileURL)) as? [Any])
        entries.append(["id": UUID().uuidString, "label": "Future", "app": "future-app", "dataDirectory": "/tmp/future"])
        let original = try JSONSerialization.data(withJSONObject: entries)
        try original.write(to: manager.store.fileURL)

        manager.load()

        XCTAssertEqual(manager.profiles, [readable])
        XCTAssertNotNil(manager.lastError)
        XCTAssertEqual(try unreadableListCopies(), [original])
        XCTAssertEqual(try manager.store.load(), [readable])
    }

    func testAListThatCannotBeOpenedIsLeftInPlaceAndNeverOverwritten() throws {
        // A read failure (here: a folder where the file should be) is not bad content.
        try FileManager.default.createDirectory(at: manager.store.fileURL, withIntermediateDirectories: true)

        manager.load()
        XCTAssertNotNil(manager.lastError)
        XCTAssertEqual(try unreadableListCopies(), [])

        XCTAssertThrowsError(try manager.addProfile(named: "Work"))
        XCTAssertEqual(manager.profiles, [], "a refused change must not show up either")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: manager.store.fileURL.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue, "the list that could not be opened must stay where it was")
    }

    func testRefusedChangesNeitherQuitInstancesNorReportAsApplied() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")
        try manager.start(id: profile.id)
        let handle = try XCTUnwrap(launcher.launchedHandles.first)
        try FileManager.default.removeItem(at: manager.store.fileURL)
        try FileManager.default.createDirectory(at: manager.store.fileURL, withIntermediateDirectories: true)
        manager.load()

        XCTAssertThrowsError(try manager.removeProfile(id: profile.id))
        XCTAssertFalse(handle.terminationRequested, "a refused delete must not quit the instance")
        XCTAssertTrue(manager.isRunning(id: profile.id))

        // Undo must learn the restore was refused, so it registers no redo.
        XCTAssertFalse(manager.restoreProfiles([profile]))
        XCTAssertEqual(manager.profiles, [])
    }

    func testSavingResumesOnceTheListCanBeOpenedAgain() throws {
        let saved = ClaudeProfile(label: "Saved", dataDirectory: tempDir.appendingPathComponent("Profiles/saved", isDirectory: true))
        try manager.store.save([saved])
        let blocker = manager.store.fileURL.appendingPathExtension("hidden")
        try FileManager.default.moveItem(at: manager.store.fileURL, to: blocker)
        try FileManager.default.createDirectory(at: manager.store.fileURL, withIntermediateDirectories: true)
        manager.load()

        // The obstacle goes away (e.g. a sync tool finished) and the window is reopened.
        try FileManager.default.removeItem(at: manager.store.fileURL)
        try FileManager.default.moveItem(at: blocker, to: manager.store.fileURL)
        XCTAssertThrowsError(try manager.addProfile(named: "Early"), "no reload in the middle of a change")
        manager.load()
        try manager.addProfile(named: "Work")

        XCTAssertEqual(manager.profiles.map(\.label), ["Saved", "Work"])
        XCTAssertEqual(try manager.store.load().map(\.label), ["Saved", "Work"])
    }

    func testAPartlyReadableListIsNotRewrittenWhenItCannotBeSetAside() throws {
        let readable = ClaudeProfile(label: "Work", dataDirectory: tempDir.appendingPathComponent("Profiles/work", isDirectory: true))
        try manager.store.save([readable])
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manager.store.fileURL)) as? [Any])
        entries.append(["id": UUID().uuidString, "label": "Future", "app": "future-app", "dataDirectory": "/tmp/future"])
        let original = try JSONSerialization.data(withJSONObject: entries)
        try original.write(to: manager.store.fileURL)
        let directory = manager.store.fileURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        manager.load()

        XCTAssertEqual(manager.profiles, [readable])
        XCTAssertTrue(manager.lastError?.contains("could not be set aside") == true)
        XCTAssertEqual(try Data(contentsOf: manager.store.fileURL), original)
    }

    /// Contents of the set-aside copies next to profiles.json.
    private func unreadableListCopies() throws -> [Data] {
        let directory = manager.store.fileURL.deletingLastPathComponent()
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("profiles-unreadable-") }
            .sorted()
            .map { try Data(contentsOf: directory.appendingPathComponent($0)) }
    }

    // MARK: Untitled naming / reorder / restore

    func testAddUntitledProfileNumbersPlaceholders() throws {
        let first = try manager.addUntitledProfile(for: .claude)
        let second = try manager.addUntitledProfile(for: .claude)
        try manager.renameProfile(id: first.id, to: "Work")
        // "New Claude Profile" is free again after the rename, so it gets reused.
        let third = try manager.addUntitledProfile(for: .claude)
        let fourth = try manager.addUntitledProfile(for: .claude)

        XCTAssertEqual(manager.profiles.first { $0.id == first.id }?.label, "Work")
        XCTAssertEqual(second.label, "New Claude Profile 2")
        XCTAssertEqual(third.label, "New Claude Profile")
        XCTAssertEqual(fourth.label, "New Claude Profile 3")
        XCTAssertEqual(manager.profiles.count, 4)
    }

    func testMoveProfilesReordersAndPersists() throws {
        let a = try manager.addProfile(named: "A")
        let b = try manager.addProfile(named: "B")
        let c = try manager.addProfile(named: "C")

        try manager.moveProfiles(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(manager.profiles.map(\.label), ["B", "C", "A"])

        let reloaded = ProfileManager(store: manager.store, launcher: launcher, claudeBundleURL: manager.bundleURL(for: .claude))
        reloaded.load()
        XCTAssertEqual(reloaded.profiles.map(\.id), [b.id, c.id, a.id])
    }

    func testRestoreProfilesRestoresSnapshotAndPersists() throws {
        let a = try manager.addProfile(named: "A")
        let b = try manager.addProfile(named: "B")
        let snapshot = manager.profiles

        try manager.removeProfile(id: a.id)
        try manager.renameProfile(id: b.id, to: "Renamed")
        XCTAssertEqual(manager.profiles.map(\.label), ["Renamed"])

        manager.restoreProfiles(snapshot)
        XCTAssertEqual(manager.profiles.map(\.label), ["A", "B"])

        let reloaded = ProfileManager(store: manager.store, launcher: launcher, claudeBundleURL: manager.bundleURL(for: .claude))
        reloaded.load()
        XCTAssertEqual(reloaded.profiles, snapshot, "undo restore must persist")
    }

    func testRestoreProfilesStopsProfilesAbsentFromSnapshot() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Running")
        try manager.start(id: profile.id)
        XCTAssertTrue(manager.isRunning(id: profile.id))

        manager.restoreProfiles([])
        XCTAssertFalse(manager.isRunning(id: profile.id))
        XCTAssertTrue(launcher.launchedHandles.last?.terminationRequested == true,
                      "undoing an add must stop the profile's live instance")
    }

    // MARK: Open / activate

    func testOpenStartsStoppedProfileAndActivatesRunningOne() throws {
        try makeBundle()
        let profile = try manager.addProfile(named: "Work")

        manager.open(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertTrue(manager.isRunning(id: profile.id))
        XCTAssertTrue(launcher.activatedPIDs.isEmpty, "a fresh start needs no activation")

        manager.open(id: profile.id)
        XCTAssertEqual(launcher.launches.count, 1, "open must not duplicate a running instance")
        XCTAssertEqual(launcher.activatedPIDs, [4242], "open must bring the running instance forward")
    }

    // MARK: Start all

    func testStartAllStartsOnlyStoppedProfiles() throws {
        try makeBundle()
        let running = try manager.addProfile(named: "Running")
        let idle = try manager.addProfile(named: "Idle")
        try manager.start(id: running.id)
        XCTAssertEqual(launcher.launches.count, 1)

        manager.startAll()
        // Default Claude + the idle profile start; the already-running one does not.
        XCTAssertEqual(launcher.launches.count, 3)
        XCTAssertTrue(manager.isRunning(id: idle.id))
        XCTAssertTrue(manager.isRunning(id: ClaudeProfile.standard.id))
    }

    func testStartAllReportsFailureWithoutStoppingOthers() throws {
        try makeBundle()
        let one = try manager.addProfile(named: "One")
        let two = try manager.addProfile(named: "Two")
        launcher.errorAfterLaunchCount = (1, ProfileManagerError.profileNotFound)

        manager.startAll()
        // Default Claude (first listed) launched; the rest reported the error.
        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertTrue(manager.isRunning(id: ClaudeProfile.standard.id))
        XCTAssertFalse(manager.isRunning(id: one.id))
        XCTAssertFalse(manager.isRunning(id: two.id))
        XCTAssertNotNil(manager.lastError)
    }

    // MARK: Bundle identity

    private func writeClaudeInfo(identifier: String) throws {
        try TestBundle.make(at: tempDir.appendingPathComponent("Claude.app", isDirectory: true), identifier: identifier)
    }

    func testClaudeIsRecognizedByItsBundleIdentifier() throws {
        try makeBundle()
        XCTAssertEqual(manager.bundleStatus(for: .claude), .available)
    }

    func testAFolderThatIsNotAnAppIsTheWrongApp() throws {
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent("Claude.app/Contents/MacOS"),
                                                withIntermediateDirectories: true)
        XCTAssertEqual(manager.bundleStatus(for: .claude), .otherApp)
    }

    func testInstancesOfTheWrongAppAreNotAdopted() throws {
        try writeClaudeInfo(identifier: "com.apple.Safari")
        launcher.runningHandlesToReturn = [FakeClaudeProcess(app: .claude)]
        manager.load()
        XCTAssertFalse(manager.isRunning(id: ClaudeProfile.standard.id))
    }

    func testInstancesStayAdoptedWhenTheBundleIsDeleted() throws {
        XCTAssertEqual(manager.bundleStatus(for: .claude), .missing)
        launcher.runningHandlesToReturn = [FakeClaudeProcess(app: .claude)]
        manager.load()
        XCTAssertTrue(manager.isRunning(id: ClaudeProfile.standard.id),
                      "an instance whose bundle was removed must stay stoppable")
    }

    func testAnotherAppChosenAsClaudeIsRefusedWithItsOwnError() throws {
        try writeClaudeInfo(identifier: "com.apple.Safari")
        let profile = try manager.addProfile(named: "Work")

        XCTAssertEqual(manager.bundleStatus(for: .claude), .otherApp)
        XCTAssertThrowsError(try manager.start(id: profile.id)) {
            XCTAssertEqual($0 as? ProfileManagerError,
                           .otherApp(app: .claude, path: manager.bundleURL(for: .claude).path))
            XCTAssertTrue($0.localizedDescription.contains("is not Claude Desktop"))
        }
        XCTAssertEqual(launcher.launches.count, 0)
    }

    func testStartAllScansForRunningInstancesOnce() throws {
        try makeBundle()
        try manager.addProfile(named: "One")
        try manager.addProfile(named: "Two")
        let scansBefore = launcher.discoveryCalls

        manager.startAll()

        XCTAssertEqual(launcher.launches.count, 3)
        XCTAssertEqual(launcher.discoveryCalls - scansBefore, manager.listedApps.count,
                       "one scan per listed app, not one per profile")
    }

    func testViewsSeeTheBundleStatusOfTheLastRefresh() throws {
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .claude), .missing)

        try makeBundle()
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .claude), .missing, "rendering must not read the disk")
        XCTAssertEqual(manager.bundleStatus(for: .claude), .available)

        manager.refreshRunningProcesses()
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .claude), .available)

        manager.setBundlePath(tempDir.appendingPathComponent("Elsewhere/Claude.app").path, for: .claude)
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .claude), .missing)
    }

    // MARK: Bundle path persistence

    func testBundlePathPersistsAcrossManagerInstances() throws {
        manager.setBundlePath("/opt/Claude.app", for: .claude)
        XCTAssertEqual(manager.bundleURL(for: .claude).path, "/opt/Claude.app")

        let reloaded = makeManagerWithoutBundleOverride()
        XCTAssertEqual(reloaded.bundleURL(for: .claude).path, "/opt/Claude.app",
                       "a chosen bundle location must survive relaunch")
    }

    func testBundlePathResetClearsPersistence() throws {
        let userBundle = applicationDirectories.user.appendingPathComponent("Claude.app", isDirectory: true)
        try TestBundle.make(at: userBundle)
        manager = makeManagerWithoutBundleOverride()
        manager.setBundlePath("/opt/Claude.app", for: .claude)
        XCTAssertTrue(manager.hasBundleOverride(for: .claude))
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .claude), .missing)
        manager.resetBundlePath(for: .claude)
        XCTAssertFalse(manager.hasBundleOverride(for: .claude))
        XCTAssertEqual(manager.bundleURL(for: .claude), userBundle)

        let reloaded = makeManagerWithoutBundleOverride()
        XCTAssertEqual(reloaded.bundleURL(for: .claude), userBundle)
    }

    func testAutoDiscoveryFollowsInstallsAndMovesWithoutSavingAChoice() throws {
        let system = applicationDirectories.system.appendingPathComponent("Claude.app", isDirectory: true)
        let user = applicationDirectories.user.appendingPathComponent("Claude.app", isDirectory: true)
        manager = makeManagerWithoutBundleOverride()
        XCTAssertEqual(manager.bundleURL(for: .claude), system)
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .claude), .missing)
        XCTAssertThrowsError(try manager.start(id: ClaudeProfile.standard.id)) {
            XCTAssertTrue($0.localizedDescription.contains("/Applications or ~/Applications"))
        }

        try TestBundle.make(at: user)
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .claude), .missing)
        manager.refreshRunningProcesses()
        XCTAssertEqual(manager.bundleURL(for: .claude), user)
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .claude), .available)
        XCTAssertFalse(manager.hasBundleOverride(for: .claude))
        XCTAssertNil(defaults.string(forKey: ManagedApp.claude.bundlePathDefaultsKey))

        try TestBundle.make(at: system)
        manager.refreshRunningProcesses()
        XCTAssertEqual(manager.bundleURL(for: .claude), system)
        try FileManager.default.removeItem(at: system)
        try manager.start(id: ClaudeProfile.standard.id)
        XCTAssertEqual(launcher.launches.first?.executable, user.appendingPathComponent("Contents/MacOS/Claude"))
    }

    func testChoosingTheUserCopyOverridesTheSystemCopyUntilReset() throws {
        let system = applicationDirectories.system.appendingPathComponent("Claude.app", isDirectory: true)
        let user = applicationDirectories.user.appendingPathComponent("Claude.app", isDirectory: true)
        try TestBundle.make(at: system)
        try TestBundle.make(at: user)
        manager.setBundleURL(user, for: .claude)

        let reloaded = makeManagerWithoutBundleOverride()
        reloaded.refreshRunningProcesses()
        XCTAssertEqual(reloaded.bundleURL(for: .claude), user)
        reloaded.resetBundlePath(for: .claude)
        XCTAssertEqual(reloaded.bundleURL(for: .claude), system)
    }

    func testAutomaticLookupSkipsWrongAppAndChatGPTClassic() throws {
        let system = applicationDirectories.system
        let user = applicationDirectories.user
        try TestBundle.make(at: system.appendingPathComponent("Claude.app"), identifier: "com.apple.Safari")
        try TestBundle.make(at: system.appendingPathComponent("ChatGPT.app"), identifier: "com.openai.chat")
        try TestBundle.make(at: user.appendingPathComponent("Claude.app"))
        try TestBundle.make(at: user.appendingPathComponent("ChatGPT.app"), identifier: "com.openai.codex")

        manager = makeManagerWithoutBundleOverride()
        try manager.addProfile(named: "Work", app: .chatGPT)
        manager.startAll()
        XCTAssertEqual(launcher.launches.map(\.executable), [
            user.appendingPathComponent("Claude.app/Contents/MacOS/Claude"),
            user.appendingPathComponent("ChatGPT.app/Contents/MacOS/ChatGPT"),
            user.appendingPathComponent("ChatGPT.app/Contents/MacOS/ChatGPT")
        ])
    }

    func testUnsupportedUserInstallIsReportedWhenSystemCopyIsMissing() throws {
        let user = applicationDirectories.user.appendingPathComponent("ChatGPT.app", isDirectory: true)
        try TestBundle.make(at: user, identifier: "com.openai.chat")
        manager = makeManagerWithoutBundleOverride()
        XCTAssertEqual(manager.bundleURL(for: .chatGPT), user)
        XCTAssertEqual(manager.lastKnownBundleStatus(for: .chatGPT), .unsupported)
        let profile = try manager.addProfile(named: "Work", app: .chatGPT)
        XCTAssertThrowsError(try manager.start(id: profile.id)) {
            XCTAssertEqual($0 as? ProfileManagerError, .unsupportedBundle(app: .chatGPT, path: user.path))
        }
        XCTAssertTrue(launcher.launches.isEmpty)
    }
}
