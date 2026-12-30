import Foundation
import XCTest
@testable import SequoiaBrowser

final class SequoiaBrowserSmokeTests: XCTestCase {
    func testHostedAppIdentityMatchesConfiguration() {
        let actual = AppIdentity.from(bundle: .main)

        XCTAssertEqual(actual, AppIdentity.expected)
        XCTAssertEqual(Bundle.main.bundleIdentifier, "local.sequoia.browser")
        XCTAssertNotNil(
            Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
            "Expected compiled AppIcon.icns inside the app bundle Resources"
        )
        for wallpaper in StartPageWallpaperID.allCases {
            let bundled = Bundle.main.url(
                forResource: wallpaper.resourceName,
                withExtension: "png",
                subdirectory: "StartPageWallpapers"
            ) ?? Bundle.main.url(forResource: wallpaper.resourceName, withExtension: "png")
            XCTAssertNotNil(
                bundled,
                "Expected bundled Start Page wallpaper \(wallpaper.resourceName).png in app Resources"
            )
        }
        XCTAssertNil(
            Bundle.main.url(forResource: "sequoia_startpage_templates", withExtension: "html"),
            "native/Docs reference HTML must never be bundled into SequoiaBrowser.app"
        )
    }

    func testHostedTestEnvironmentIsDetectedAndIsolated() throws {
        let sessionID = UUID()
        let runtime = RuntimeEnvironment.detect(sessionID: sessionID)

        XCTAssertTrue(runtime.isRunningTests)
        XCTAssertEqual(runtime.mode, .hostedTest(sessionID: sessionID))

        let storageURL = runtime.storageDirectoryURL()
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        XCTAssertTrue(
            storageURL.standardizedFileURL.path.hasPrefix(tempRoot),
            "Hosted test storage path must remain inside temporaryDirectory"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: storageURL.path),
            "Detecting test runtime should not create files on disk"
        )

        let suiteName = runtime.userDefaultsSuiteName
        XCTAssertEqual(suiteName, "local.sequoia.browser.tests.\(sessionID.uuidString)")

        let prefsFileURL = try XCTUnwrap(runtime.preferencesFileURL())
        XCTAssertTrue(
            prefsFileURL.standardizedFileURL.path.hasPrefix(tempRoot),
            "Hosted test preferences file must remain strictly inside temporaryDirectory"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: prefsFileURL.path),
            "Detecting test runtime should not create preferences file on disk"
        )

        XCTAssertEqual(BrowserSpace.defaultSeeds.count, 1)
        XCTAssertEqual(BrowserSpace.defaultSeeds.first?.id, BrowserSpace.engineeringID)

        let disposableSeeds = BrowserSpace.makeDisposableTestSeeds()
        XCTAssertEqual(disposableSeeds.count, 1)
        for seed in disposableSeeds {
            XCTAssertFalse(
                BrowserSpace.productionSeedIDs.contains(seed.id),
                "Disposable test Space seeds must never reuse production Space UUIDs"
            )
        }

        let multiSpaceSeeds = BrowserSpace.makeMultiSpaceDisposableTestSeeds()
        XCTAssertEqual(multiSpaceSeeds.count, 3)
        for seed in multiSpaceSeeds {
            XCTAssertFalse(
                BrowserSpace.productionSeedIDs.contains(seed.id),
                "Multi-Space disposable seeds must never reuse production Space UUIDs"
            )
        }
    }

    func testStandardModeResolvesSandboxedApplicationSupportPath() {
        let fakeAppSupport = URL(fileURLWithPath: "/tmp/sequoia-app-support-check", isDirectory: true)
        let runtime = RuntimeEnvironment.detect(
            environment: [:],
            hasXCTestClass: false
        )

        XCTAssertFalse(runtime.isRunningTests)
        XCTAssertEqual(runtime.mode, .standard)
        XCTAssertNil(runtime.userDefaultsSuiteName)
        XCTAssertNil(runtime.preferencesFileURL())

        let resolved = runtime.storageDirectoryURL(applicationSupportDirectory: fakeAppSupport)
        XCTAssertEqual(
            resolved,
            fakeAppSupport.appendingPathComponent("local.sequoia.browser", isDirectory: true)
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: resolved.path),
            "Resolving standard storage path must not create directories as a side effect"
        )
    }

    func testInitialShellWindowStateReflectsRuntimeMode() {
        let testRuntime = RuntimeEnvironment.detect()
        let testState = ShellWindowState.initial(for: testRuntime)
        XCTAssertEqual(testState.title, "Sequoia Browser")
        XCTAssertTrue(testState.isIsolatedTestHost)

        let standardRuntime = RuntimeEnvironment(mode: .standard, identity: .expected)
        let standardState = ShellWindowState.initial(for: standardRuntime)
        XCTAssertEqual(standardState.title, "Sequoia Browser")
        XCTAssertFalse(standardState.isIsolatedTestHost)

        // A85: Verify opt-in --disposable-profile isolation never touches personal container paths.
        let disposableID = UUID()
        let disposableRuntime = RuntimeEnvironment.detect(
            environment: [:],
            arguments: ["SequoiaBrowser", "--disposable-profile"],
            hasXCTestClass: false,
            sessionID: disposableID
        )
        XCTAssertEqual(disposableRuntime.mode, .isolatedProfile(sessionID: disposableID))
        XCTAssertFalse(disposableRuntime.isRunningTests)
        XCTAssertTrue(disposableRuntime.isDisposableProfile)
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        XCTAssertTrue(disposableRuntime.storageDirectoryURL().standardizedFileURL.path.hasPrefix(tempRoot))
        XCTAssertNotNil(disposableRuntime.preferencesFileURL())
    }

    // MARK: - A73 & A84 Bounded Application Termination Coordinator Tests

    @MainActor
    func testTerminationCoordinatorNormalQuitSucceedsFastAndClosesStorage() async {
        var flushCount = 0
        var closeCount = 0
        var promptCount = 0

        let coordinator = AppTerminationCoordinator(
            timeoutSeconds: 2.0,
            closeTimeoutSeconds: 1.0,
            flushOperation: { _ in
                flushCount += 1
                return TerminationFlushReport(outcome: .succeeded)
            },
            closeOperation: { _ in
                closeCount += 1
                return TerminationFlushReport(outcome: .succeeded)
            },
            promptOperation: { _, _ in
                promptCount += 1
                return .cancelQuit
            }
        )

        let shouldTerminate = await coordinator.runTerminationSequence()
        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(flushCount, 1)
        XCTAssertEqual(closeCount, 1)
        XCTAssertEqual(promptCount, 0)
        XCTAssertEqual(coordinator.lastReport?.outcome, .succeeded)
        XCTAssertEqual(coordinator.lastCloseReport?.outcome, .succeeded)
    }

    @MainActor
    func testTerminationCoordinatorCoalescesRepeatedQuitRequestsWithoutDuplicatePrompts() async {
        var flushCount = 0
        var closeCount = 0
        var replyResults: [Bool] = []

        let coordinator = AppTerminationCoordinator(
            timeoutSeconds: 2.0,
            closeTimeoutSeconds: 1.0,
            flushOperation: { _ in
                flushCount += 1
                try? await Task.sleep(for: .milliseconds(80))
                return TerminationFlushReport(outcome: .succeeded)
            },
            closeOperation: { _ in
                closeCount += 1
                return TerminationFlushReport(outcome: .succeeded)
            },
            promptOperation: { _, _ in .cancelQuit }
        )

        let r1 = coordinator.handleApplicationShouldTerminate { replyResults.append($0) }
        let r2 = coordinator.handleApplicationShouldTerminate { replyResults.append($0) }
        let r3 = coordinator.handleApplicationShouldTerminate { replyResults.append($0) }

        XCTAssertEqual(r1, .terminateLater)
        XCTAssertEqual(r2, .terminateLater)
        XCTAssertEqual(r3, .terminateLater)
        XCTAssertTrue(coordinator.isTerminationInProgress)

        let deadline = Date().addingTimeInterval(3.0)
        while coordinator.isTerminationInProgress && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertFalse(coordinator.isTerminationInProgress)
        XCTAssertEqual(flushCount, 1, "Repeated quit presses must coalesce into a single flush")
        XCTAssertEqual(closeCount, 1)
        XCTAssertEqual(replyResults, [true])
    }

    @MainActor
    func testTerminationCoordinatorRetriesFailedWriteAndHonorsCancelOrQuitWithoutSaving() async {
        // 1. Busy/disk error recovers on Retry Save & Quit.
        do {
            var attempts = 0
            var closeCount = 0
            var promptedAttempts: [Int] = []
            let coordinator = AppTerminationCoordinator(
                timeoutSeconds: 2.0,
                closeTimeoutSeconds: 1.0,
                flushOperation: { _ in
                    attempts += 1
                    if attempts == 1 {
                        return TerminationFlushReport(
                            outcome: .failed(reasons: ["SQLITE_BUSY: database is locked"]),
                            pendingOperationsRemaining: 1
                        )
                    }
                    return TerminationFlushReport(outcome: .succeeded)
                },
                closeOperation: { _ in
                    closeCount += 1
                    return TerminationFlushReport(outcome: .succeeded)
                },
                promptOperation: { report, retryAttempt in
                    promptedAttempts.append(retryAttempt)
                    XCTAssertTrue(report.userFacingMessage.contains("SQLITE_BUSY"))
                    return .retrySaveAndQuit
                }
            )
            let result = await coordinator.runTerminationSequence()
            XCTAssertTrue(result)
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(promptedAttempts, [0])
            XCTAssertEqual(closeCount, 1)
        }

        // 2. Cancel keeps app open without closing storage.
        do {
            var closeCount = 0
            let coordinator = AppTerminationCoordinator(
                timeoutSeconds: 2.0,
                closeTimeoutSeconds: 1.0,
                flushOperation: { _ in
                    TerminationFlushReport(outcome: .timedOut(pendingCount: 2), pendingOperationsRemaining: 2)
                },
                closeOperation: { _ in
                    closeCount += 1
                    return TerminationFlushReport(outcome: .succeeded)
                },
                promptOperation: { report, _ in
                    XCTAssertTrue(report.userFacingMessage.contains("timed out"))
                    return .cancelQuit
                }
            )
            let result = await coordinator.runTerminationSequence()
            XCTAssertFalse(result)
            XCTAssertEqual(closeCount, 0, "Cancelling quit must keep storage open")
        }

        // 3. Degraded storage with Quit Without Saving discards pending failures, closes cleanly, and exits.
        do {
            var closeCount = 0
            var discardCount = 0
            let coordinator = AppTerminationCoordinator(
                timeoutSeconds: 2.0,
                closeTimeoutSeconds: 1.0,
                flushOperation: { _ in
                    TerminationFlushReport(
                        outcome: .degradedStorage(reason: "Read-only filesystem"),
                        pendingOperationsRemaining: 1
                    )
                },
                closeOperation: { _ in
                    closeCount += 1
                    return TerminationFlushReport(outcome: .succeeded)
                },
                discardOperation: { discardCount += 1 },
                promptOperation: { report, _ in
                    XCTAssertTrue(report.userFacingMessage.contains("Read-only filesystem"))
                    return .quitWithoutSaving
                }
            )
            let result = await coordinator.runTerminationSequence()
            XCTAssertTrue(result)
            XCTAssertEqual(discardCount, 1)
            XCTAssertEqual(closeCount, 1)
        }

        // 4. A84: Explicit close failure surfaces prompt and recovers on Retry Save & Quit.
        do {
            var closeAttempts = 0
            var promptedReasons: [String] = []
            let coordinator = AppTerminationCoordinator(
                timeoutSeconds: 2.0,
                closeTimeoutSeconds: 1.0,
                flushOperation: { _ in TerminationFlushReport(outcome: .succeeded) },
                closeOperation: { _ in
                    closeAttempts += 1
                    if closeAttempts == 1 {
                        return TerminationFlushReport(
                            outcome: .failed(reasons: ["SQLITE_BUSY during close"]),
                            pendingOperationsRemaining: 1
                        )
                    }
                    return TerminationFlushReport(outcome: .succeeded)
                },
                promptOperation: { report, _ in
                    promptedReasons.append(report.userFacingMessage)
                    return .retrySaveAndQuit
                }
            )
            let result = await coordinator.runTerminationSequence()
            XCTAssertTrue(result)
            XCTAssertEqual(closeAttempts, 2)
            XCTAssertEqual(promptedReasons.count, 1)
            XCTAssertTrue(promptedReasons[0].contains("SQLITE_BUSY during close"))
        }

        // 5. Permanent failures cannot spin into an infinite retry loop.
        do {
            var flushAttempts = 0
            var promptCalls = 0
            let coordinator = AppTerminationCoordinator(
                timeoutSeconds: 2.0,
                closeTimeoutSeconds: 1.0,
                flushOperation: { _ in
                    flushAttempts += 1
                    return TerminationFlushReport(
                        outcome: .failed(reasons: ["Simulated permanent I/O error"]),
                        pendingOperationsRemaining: 1
                    )
                },
                closeOperation: { _ in TerminationFlushReport(outcome: .succeeded) },
                promptOperation: { _, retryAttempt in
                    promptCalls += 1
                    return retryAttempt <= AppTerminationCoordinator.maxRetryAttempts ? .retrySaveAndQuit : .cancelQuit
                }
            )
            let result = await coordinator.runTerminationSequence()
            XCTAssertFalse(result)
            XCTAssertEqual(flushAttempts, AppTerminationCoordinator.maxRetryAttempts + 1)
            XCTAssertEqual(promptCalls, AppTerminationCoordinator.maxRetryAttempts + 2)
        }
    }

    // MARK: - A141 Fail-Closed Runtime Isolation Parsing Tests (Pure Harness — Zero Personal Side Effects)

    func testA141RuntimeDetectFailsClosedOnMalformedMissingDuplicateOrConflictingIsolationOptions() throws {
        let fakeAppSupport = URL(fileURLWithPath: "/tmp/sequoia-personal-guard", isDirectory: true)
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path

        func assertFailsClosed(
            environment: [String: String] = [:],
            arguments: [String] = ["SequoiaBrowser"],
            label: String
        ) {
            let sid = UUID()
            let runtime = RuntimeEnvironment.detect(
                environment: environment,
                arguments: arguments,
                hasXCTestClass: false,
                sessionID: sid
            )
            XCTAssertEqual(
                runtime.mode,
                .isolatedProfile(sessionID: sid),
                "A141 [\(label)]: malformed/conflicting isolation request MUST fail closed to ephemeral .isolatedProfile, NEVER .standard"
            )
            XCTAssertNotEqual(runtime.mode, .standard, "A141 [\(label)]: must never fall through to .standard")
            XCTAssertTrue(runtime.isDisposableProfile, "A141 [\(label)]: must remain disposable")
            XCTAssertNotNil(runtime.isolationValidationError, "A141 [\(label)]: must populate isolationValidationError")
            let resolvedPath = runtime.storageDirectoryURL(applicationSupportDirectory: fakeAppSupport).standardizedFileURL.path
            XCTAssertTrue(
                resolvedPath.hasPrefix(tempRoot),
                "A141 [\(label)]: resolved storage directory must remain strictly inside temporaryDirectory"
            )
            XCTAssertFalse(
                resolvedPath.hasPrefix(fakeAppSupport.standardizedFileURL.path),
                "A141 [\(label)]: must never resolve inside Application Support"
            )
            XCTAssertNotNil(runtime.preferencesFileURL())
        }

        // 1. Missing value at end of arguments.
        assertFailsClosed(arguments: ["SequoiaBrowser", "--isolated-profile-key"], label: "missing-value")

        // 2. Rejected path-traversal, hidden, leading-hyphen, empty, whitespace, slash keys.
        for badKey in ["..", ".", ".hidden", "trailing.", "a..b", "a/b", "", "   ", "-flag", "--disposable-profile", String(repeating: "a", count: 65)] {
            assertFailsClosed(arguments: ["SequoiaBrowser", "--isolated-profile-key", badKey], label: "cli-space-\(badKey)")
            assertFailsClosed(arguments: ["SequoiaBrowser", "--isolated-profile-key=\(badKey)"], label: "cli-eq-\(badKey)")
            assertFailsClosed(environment: ["SEQUOIA_ISOLATED_PROFILE_KEY": badKey], label: "env-key-\(badKey)")
        }

        // 3. Next flag treated as value.
        assertFailsClosed(
            arguments: ["SequoiaBrowser", "--isolated-profile-key", "-NSDocumentRevisionsDebugMode", "YES"],
            label: "next-flag-as-value"
        )

        // 4. Duplicated --isolated-profile-key options (different and identical).
        assertFailsClosed(
            arguments: ["SequoiaBrowser", "--isolated-profile-key", "alpha", "--isolated-profile-key", "beta"],
            label: "duplicate-cli-different"
        )
        assertFailsClosed(
            arguments: ["SequoiaBrowser", "--isolated-profile-key=alpha", "--isolated-profile-key=alpha"],
            label: "duplicate-cli-same"
        )

        // 5. Conflicting isolation modes (persistent vs disposable, CLI vs env).
        assertFailsClosed(
            arguments: ["SequoiaBrowser", "--isolated-profile-key", "alpha", "--disposable-profile"],
            label: "conflict-cli-persistent-and-disposable"
        )
        assertFailsClosed(
            environment: ["SEQUOIA_DISPOSABLE_PROFILE": "1"],
            arguments: ["SequoiaBrowser", "--isolated-profile-key", "alpha"],
            label: "conflict-cli-persistent-and-env-disposable"
        )
        assertFailsClosed(
            environment: ["SEQUOIA_ISOLATED_PROFILE_KEY": "beta"],
            arguments: ["SequoiaBrowser", "--isolated-profile-key", "alpha"],
            label: "conflict-cli-and-env-different-keys"
        )
        assertFailsClosed(
            environment: ["SEQUOIA_ISOLATED_PROFILE_KEY": ".."],
            arguments: ["SequoiaBrowser", "--isolated-profile-key", "alpha"],
            label: "conflict-valid-cli-and-invalid-env"
        )

        // 6. Malformed disposable option syntax / invalid env boolean.
        assertFailsClosed(arguments: ["SequoiaBrowser", "--disposable-profile=yes"], label: "malformed-disposable-eq")
        assertFailsClosed(environment: ["SEQUOIA_DISPOSABLE_PROFILE": "maybe"], label: "invalid-disposable-env")
        assertFailsClosed(environment: ["SEQUOIA_DISPOSABLE_PROFILE": ""], label: "empty-disposable-env")

        // 7. Valid isolation options & normal launch preserved cleanly.
        let standardRuntime = RuntimeEnvironment.detect(
            environment: ["SEQUOIA_DISPOSABLE_PROFILE": "0"],
            arguments: ["SequoiaBrowser"],
            hasXCTestClass: false
        )
        XCTAssertEqual(standardRuntime.mode, .standard)
        XCTAssertNil(standardRuntime.isolationValidationError)

        let validSpace = RuntimeEnvironment.detect(
            environment: [:],
            arguments: ["SequoiaBrowser", "--isolated-profile-key", "phase62_a124.run-1"],
            hasXCTestClass: false
        )
        XCTAssertEqual(validSpace.mode, .isolatedPersistentProfile(profileKey: "phase62_a124.run-1"))
        XCTAssertNil(validSpace.isolationValidationError)

        let validEq = RuntimeEnvironment.detect(
            environment: [:],
            arguments: ["SequoiaBrowser", "--isolated-profile-key=phase62_a124.run-2"],
            hasXCTestClass: false
        )
        XCTAssertEqual(validEq.mode, .isolatedPersistentProfile(profileKey: "phase62_a124.run-2"))
        XCTAssertNil(validEq.isolationValidationError)

        let validEnv = RuntimeEnvironment.detect(
            environment: ["SEQUOIA_ISOLATED_PROFILE_KEY": "phase62_env_key"],
            arguments: ["SequoiaBrowser"],
            hasXCTestClass: false
        )
        XCTAssertEqual(validEnv.mode, .isolatedPersistentProfile(profileKey: "phase62_env_key"))
        XCTAssertNil(validEnv.isolationValidationError)

        let validMatchingBoth = RuntimeEnvironment.detect(
            environment: ["SEQUOIA_ISOLATED_PROFILE_KEY": "same_key"],
            arguments: ["SequoiaBrowser", "--isolated-profile-key", "same_key"],
            hasXCTestClass: false
        )
        XCTAssertEqual(validMatchingBoth.mode, .isolatedPersistentProfile(profileKey: "same_key"))
        XCTAssertNil(validMatchingBoth.isolationValidationError)

        let validDisposable = RuntimeEnvironment.detect(
            environment: [:],
            arguments: ["SequoiaBrowser", "--disposable-profile"],
            hasXCTestClass: false
        )
        if case .isolatedProfile = validDisposable.mode {
            XCTAssertNil(validDisposable.isolationValidationError)
        } else {
            XCTFail("Expected valid .isolatedProfile for --disposable-profile")
        }

        // 8. Positional launch URL extraction strictly accepts explicit http/https URLs and skips flags/keys.
        let extracted = RuntimeEnvironment.extractLaunchURLStrings(from: [
            "SequoiaBrowser",
            "--isolated-profile-key", "http://not-a-url-key",
            "--disposable-profile",
            "-NSDocumentRevisionsDebugMode",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "http://127.0.0.1:8080/page-a",
            "https://example.test/docs",
            "bare-token",
        ])
        XCTAssertEqual(extracted, ["http://127.0.0.1:8080/page-a", "https://example.test/docs"])
    }
}
