import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import SequoiaBrowser

@MainActor
private final class MockWebMediaDispatcher: WebMediaCommandDispatching {
    struct RecordedCommand: Equatable {
        let command: MediaBridgeCommand
        let tabID: UUID
    }

    private(set) var sentCommands: [RecordedCommand] = []
    var asyncResultOverride: MediaBridgeCommandResult?
    var liveOwnerPredicate: ((WebMediaSnapshot) -> Bool)?

    func sendMediaCommand(_ command: MediaBridgeCommand, to tabID: UUID) {
        sentCommands.append(RecordedCommand(command: command, tabID: tabID))
    }

    func sendMediaCommandAsync(_ command: MediaBridgeCommand, to tabID: UUID) async -> MediaBridgeCommandResult {
        sentCommands.append(RecordedCommand(command: command, tabID: tabID))
        return asyncResultOverride ?? MediaBridgeCommandResult(status: .success)
    }

    func isLiveWebMediaOwner(_ snapshot: WebMediaSnapshot) -> Bool {
        liveOwnerPredicate?(snapshot) ?? true
    }
}

@MainActor
final class MusicAndMediaTests: XCTestCase {
    private var temporaryDirectories: [URL] = []
    private var controllersToShutdown: [MusicController] = []

    override func tearDown() async throws {
        let controllers = controllersToShutdown
        controllersToShutdown.removeAll()
        for controller in controllers {
            controller.shutdown()
        }

        let dirs = temporaryDirectories
        temporaryDirectories.removeAll()
        for dir in dirs {
            try? FileManager.default.removeItem(at: dir)
        }

        try await super.tearDown()
    }

    private func makeIsolatedController(
        dispatcher: WebMediaCommandDispatching? = nil,
        enableSystemNowPlaying: Bool = false
    ) -> MusicController {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let controller = MusicController(
            runtime: runtime,
            commandDispatcher: dispatcher,
            enableSystemNowPlaying: enableSystemNowPlaying
        )
        controllersToShutdown.append(controller)
        return controller
    }

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SequoiaMusicTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        temporaryDirectories.append(dir)
        return dir
    }

    /// Generates a genuine 44.1 kHz 16-bit stereo PCM `.wav` file on disk for real `AVURLAsset`/`AVPlayer` tests.
    private func writeSyntheticWavFile(
        to url: URL,
        durationSeconds: Double,
        frequencyHz: Double = 440.0,
        sampleRate: Int = 44_100
    ) throws {
        let channels: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = Int(bitsPerSample / 8)
        let frameCount = max(1, Int(durationSeconds * Double(sampleRate)))
        let dataByteCount = frameCount * Int(channels) * bytesPerSample
        let riffChunkSize = 36 + dataByteCount

        var data = Data(capacity: 44 + dataByteCount)

        func appendASCII(_ string: String) {
            data.append(contentsOf: string.utf8)
        }
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        // RIFF header
        appendASCII("RIFF")
        appendLE(UInt32(riffChunkSize))
        appendASCII("WAVE")

        // fmt chunk
        appendASCII("fmt ")
        appendLE(UInt32(16)) // PCM chunk size
        appendLE(UInt16(1))  // PCM format
        appendLE(channels)
        appendLE(UInt32(sampleRate))
        let byteRate = UInt32(sampleRate * Int(channels) * bytesPerSample)
        appendLE(byteRate)
        let blockAlign = UInt16(Int(channels) * bytesPerSample)
        appendLE(blockAlign)
        appendLE(bitsPerSample)

        // data chunk
        appendASCII("data")
        appendLE(UInt32(dataByteCount))

        let twoPi = 2.0 * Double.pi
        for frame in 0..<frameCount {
            let t = Double(frame) / Double(sampleRate)
            let sample = sin(twoPi * frequencyHz * t) * 0.25
            let int16Sample = Int16(max(-32767.0, min(32767.0, sample * 32767.0)))
            appendLE(int16Sample) // Left
            appendLE(int16Sample) // Right
        }

        try data.write(to: url, options: .atomic)
    }

    // MARK: - 1. Duration Formatting & Queue Math (src/lib/musicPlayer.test.ts + Issue #3)

    func testMusicTimeFormatterPortAndIssue3InvalidIndefiniteTimes() {
        // Exact parity with src/lib/musicPlayer.test.ts
        XCTAssertEqual(MusicTimeFormatter.formatDuration(0), "0:00")
        XCTAssertEqual(MusicTimeFormatter.formatDuration(5), "0:05")
        XCTAssertEqual(MusicTimeFormatter.formatDuration(65), "1:05")
        XCTAssertEqual(MusicTimeFormatter.formatDuration(222), "3:42")
        XCTAssertEqual(MusicTimeFormatter.formatDuration(-10), "0:00")

        // Issue #3: Invalid & indefinite values
        XCTAssertEqual(MusicTimeFormatter.formatDuration(.nan), "0:00")
        XCTAssertEqual(MusicTimeFormatter.formatDuration(.infinity), "0:00")
        XCTAssertEqual(MusicTimeFormatter.formatDuration(-.infinity), "0:00")
        XCTAssertEqual(MusicTimeFormatter.formatDuration(-0.001), "0:00")

        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(nil), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(.nan), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(.infinity), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(-.infinity), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(0), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(-5), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(nil, isLive: true), "LIVE")
        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(222, isLive: true), "LIVE")
        XCTAssertEqual(MusicTimeFormatter.formatOptionalDuration(222, isLive: false), "3:42")

        XCTAssertEqual(MusicTimeFormatter.formatRemaining(current: 46, duration: 222), "-2:56")
        XCTAssertEqual(MusicTimeFormatter.formatRemaining(current: 250, duration: 222), "-0:00")
        XCTAssertEqual(MusicTimeFormatter.formatRemaining(current: .nan, duration: 222), "-3:42")
        XCTAssertEqual(MusicTimeFormatter.formatRemaining(current: 10, duration: nil), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatRemaining(current: 10, duration: .infinity), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatRemaining(current: 10, duration: .nan), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatRemaining(current: 10, duration: -1), "--:--")
        XCTAssertEqual(MusicTimeFormatter.formatRemaining(current: 10, duration: nil, isLive: true), "LIVE")

        // Track wraparound & clamping parity
        XCTAssertEqual(MusicTimeFormatter.nextTrackIndex(currentIndex: 0, total: 4), 1)
        XCTAssertEqual(MusicTimeFormatter.nextTrackIndex(currentIndex: 3, total: 4), 0)
        XCTAssertEqual(MusicTimeFormatter.nextTrackIndex(currentIndex: 0, total: 0), 0)
        XCTAssertEqual(MusicTimeFormatter.previousTrackIndex(currentIndex: 0, total: 4), 3)
        XCTAssertEqual(MusicTimeFormatter.previousTrackIndex(currentIndex: 2, total: 4), 1)
        XCTAssertEqual(MusicTimeFormatter.previousTrackIndex(currentIndex: 0, total: 0), 0)

        XCTAssertEqual(MusicTimeFormatter.clampProgress(500, duration: 222), 222)
        XCTAssertEqual(MusicTimeFormatter.clampProgress(-5, duration: 222), 0)
        XCTAssertEqual(MusicTimeFormatter.clampProgress(.nan, duration: 222), 0)
        XCTAssertEqual(MusicTimeFormatter.clampProgress(.infinity, duration: 222), 0)
        XCTAssertEqual(MusicTimeFormatter.clampProgress(42, duration: nil), 42)
        XCTAssertEqual(MusicTimeFormatter.clampProgress(-4, duration: nil), 0)
    }

    // MARK: - 2. Ambient Presets Parity with src/lib/musicPlayer.ts

    func testAmbientPresetsMatchPrototypeSpecExactly() {
        let presets = AmbientPreset.allPresets
        XCTAssertEqual(presets.count, 4)

        XCTAssertEqual(presets[0].id, "glass-horizon")
        XCTAssertEqual(presets[0].title, "Glass Horizon")
        XCTAssertEqual(presets[0].artist, "Kōji Sato")
        XCTAssertEqual(presets[0].album, "Sequoia Sessions")
        XCTAssertEqual(presets[0].chordHz, [146.83, 220.0, 277.18, 329.63])
        XCTAssertEqual(presets[0].pulseBpm, 68)
        XCTAssertEqual(presets[0].gradientTopHex, "#1B2030")
        XCTAssertEqual(presets[0].gradientBottomHex, "#0D1018")
        XCTAssertEqual(presets[0].referenceDurationSec, 222)

        XCTAssertEqual(presets[1].id, "alabaster-light")
        XCTAssertEqual(presets[1].title, "Alabaster Light")
        XCTAssertEqual(presets[1].artist, "Nori Takahashi")
        XCTAssertEqual(presets[1].album, "Quiet Hours")
        XCTAssertEqual(presets[1].chordHz, [196.0, 246.94, 293.66, 369.99])
        XCTAssertEqual(presets[1].pulseBpm, 62)
        XCTAssertEqual(presets[1].gradientTopHex, "#D9D5CE")
        XCTAssertEqual(presets[1].gradientBottomHex, "#ACA69E")
        XCTAssertEqual(presets[1].referenceDurationSec, 244)

        XCTAssertEqual(presets[2].id, "optical-drift")
        XCTAssertEqual(presets[2].title, "Optical Drift")
        XCTAssertEqual(presets[2].artist, "Studio Aether")
        XCTAssertEqual(presets[2].album, "Tactile Tape")
        XCTAssertEqual(presets[2].chordHz, [130.81, 196.0, 246.94, 293.66])
        XCTAssertEqual(presets[2].pulseBpm, 74)
        XCTAssertEqual(presets[2].gradientTopHex, "#19252B")
        XCTAssertEqual(presets[2].gradientBottomHex, "#0B1014")
        XCTAssertEqual(presets[2].referenceDurationSec, 195)

        XCTAssertEqual(presets[3].id, "midnight-silk")
        XCTAssertEqual(presets[3].title, "Midnight Silk")
        XCTAssertEqual(presets[3].artist, "Astrid Lindqvist")
        XCTAssertEqual(presets[3].album, "Nordic Focus")
        XCTAssertEqual(presets[3].chordHz, [174.61, 207.65, 261.63, 311.13])
        XCTAssertEqual(presets[3].pulseBpm, 64)
        XCTAssertEqual(presets[3].gradientTopHex, "#1D1E2E")
        XCTAssertEqual(presets[3].gradientBottomHex, "#0E0F17")
        XCTAssertEqual(presets[3].referenceDurationSec, 258)
    }

    func testSystemNowPlayingReusesOnlyContinuousPublicPlayback() {
        let tabID = UUID()
        let spaceID = UUID()
        func snapshot(_ time: Double, after elapsed: Double, rate: Double = 2,
                      playing: Bool = true, generation: Int = 1,
                      identity: BrowsingIdentity? = nil) -> WebMediaSnapshot {
            WebMediaSnapshot(
                tabID: tabID, identity: identity ?? .space(spaceID), documentGeneration: generation,
                origin: "https://media.example", title: "Synthetic", isPlaying: playing,
                isMuted: false, volume: 0.8, currentTime: time, duration: 120, playbackRate: rate,
                updatedAt: Date(timeIntervalSinceReferenceDate: elapsed)
            )
        }
        let first = snapshot(10, after: 0)
        XCTAssertTrue(MusicController.canReuseNowPlaying(first, snapshot(14, after: 2)))
        XCTAssertFalse(MusicController.canReuseNowPlaying(first, snapshot(50, after: 2)))
        XCTAssertFalse(MusicController.canReuseNowPlaying(first, snapshot(14, after: 2, rate: 1)))
        XCTAssertFalse(MusicController.canReuseNowPlaying(first, snapshot(14, after: 2, playing: false)))
        XCTAssertFalse(MusicController.canReuseNowPlaying(first, snapshot(14, after: 2, generation: 2)))
        XCTAssertFalse(MusicController.canReuseNowPlaying(first, snapshot(14, after: 2, identity: .space(UUID()))))
        let privateID = BrowsingIdentity.privateSession(UUID())
        XCTAssertFalse(MusicController.canReuseNowPlaying(
            snapshot(10, after: 0, identity: privateID), snapshot(14, after: 2, identity: privateID)
        ))
    }

    // MARK: - 3. Real-Time Lock-Free Ambient Synth DSP Verification

    func testMutedOrZeroVolumeAmbientPlaybackDoesNotRunSynth() {
        let preset = AmbientPreset.allPresets[0]
        let engine = AmbientSynthEngine(initialPreset: preset, enableAudioHardware: false)
        defer { engine.shutdown() }

        engine.sync(preset: preset, isPlaying: true, volume: 0.7, isMuted: true)
        XCTAssertFalse(engine.isEngineRunning)
        engine.sync(preset: preset, isPlaying: true, volume: 0.7, isMuted: false)
        XCTAssertTrue(engine.isEngineRunning)
        engine.sync(preset: preset, isPlaying: true, volume: 0, isMuted: false)
        XCTAssertFalse(engine.isEngineRunning)
        engine.sync(preset: preset, isPlaying: true, volume: 0.3, isMuted: false)
        XCTAssertTrue(engine.isEngineRunning)
        engine.sync(preset: preset, isPlaying: true, volume: 0.3, isMuted: true)
        XCTAssertFalse(engine.isEngineRunning)
    }

    func testAmbientSynthEngineLockFreeDSPRenderSmoothnessAndFade() {
        let engine = AmbientSynthEngine(
            initialPreset: AmbientPreset.allPresets[0],
            enableAudioHardware: false
        )
        defer { engine.shutdown() }

        let blockSize = 512
        let sampleRate = 44_100.0
        var left = [Float](repeating: 0, count: blockSize)
        var right = [Float](repeating: 0, count: blockSize)

        // Start playing Glass Horizon at 0.8 volume
        engine.sync(
            preset: AmbientPreset.allPresets[0],
            isPlaying: true,
            volume: 0.8,
            isMuted: false
        )
        XCTAssertTrue(engine.isEngineRunning)

        // Warm up ~300ms so the 140ms fade-in reaches steady level
        var steadySumSqLeft: Double = 0
        var steadySumSqRight: Double = 0
        var steadySampleCount = 0

        for block in 0..<40 {
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    engine.renderFrames(
                        frameCount: blockSize,
                        sampleRate: sampleRate,
                        left: lBuf.baseAddress!,
                        right: rBuf.baseAddress!
                    )
                }
            }

            for i in 0..<blockSize {
                let l = left[i]
                let r = right[i]
                XCTAssertTrue(l.isFinite && !l.isNaN, "Left sample must be finite")
                XCTAssertTrue(r.isFinite && !r.isNaN, "Right sample must be finite")
                XCTAssertLessThanOrEqual(abs(l), 0.95)
                XCTAssertLessThanOrEqual(abs(r), 0.95)

                if block >= 25 {
                    steadySumSqLeft += Double(l) * Double(l)
                    steadySumSqRight += Double(r) * Double(r)
                    steadySampleCount += 1
                }
            }
        }

        let rmsLeft = sqrt(steadySumSqLeft / Double(steadySampleCount))
        let rmsRight = sqrt(steadySumSqRight / Double(steadySampleCount))
        XCTAssertGreaterThan(rmsLeft, 0.002, "Playing ambient synth should generate audible left signal")
        XCTAssertGreaterThan(rmsRight, 0.002, "Playing ambient synth should generate audible right signal")

        // Switch presets smoothly mid-stream and assert zero NaN/Inf/clipping
        for preset in AmbientPreset.allPresets.dropFirst() {
            engine.sync(preset: preset, isPlaying: true, volume: 0.75, isMuted: false)
            for _ in 0..<10 {
                left.withUnsafeMutableBufferPointer { lBuf in
                    right.withUnsafeMutableBufferPointer { rBuf in
                        engine.renderFrames(
                            frameCount: blockSize,
                            sampleRate: sampleRate,
                            left: lBuf.baseAddress!,
                            right: rBuf.baseAddress!
                        )
                    }
                }
                for i in 0..<blockSize {
                    XCTAssertTrue(left[i].isFinite && right[i].isFinite)
                    XCTAssertLessThanOrEqual(abs(left[i]), 0.95)
                    XCTAssertLessThanOrEqual(abs(right[i]), 0.95)
                }
            }
        }

        // Pause and render ~1.4 seconds to verify smooth exponential fade-out to silence
        engine.sync(preset: AmbientPreset.allPresets[3], isPlaying: false, volume: 0.75, isMuted: false)
        XCTAssertFalse(engine.isEngineRunning)

        var tailPeak: Float = 0
        for block in 0..<120 {
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    engine.renderFrames(
                        frameCount: blockSize,
                        sampleRate: sampleRate,
                        left: lBuf.baseAddress!,
                        right: rBuf.baseAddress!
                    )
                }
            }
            if block >= 115 {
                for i in 0..<blockSize {
                    tailPeak = max(tailPeak, max(abs(left[i]), abs(right[i])))
                }
            }
        }
        XCTAssertLessThan(tailPeak, 0.002, "Paused ambient synth must fade smoothly to near-silence")
    }

    // MARK: - 4. Real Temporary PCM .wav LocalAudioPlayer & MusicController Verification

    func testLocalAudioPlayerAndControllerWithRealTempWavFilesAndErrorHandling() async throws {
        let tempDir = try makeTemporaryDirectory()
        let wavA = tempDir.appendingPathComponent("SequoiaToneA.wav")
        let wavB = tempDir.appendingPathComponent("SequoiaToneB.wav")
        let corruptWav = tempDir.appendingPathComponent("CorruptAudio.wav")
        let missingWav = tempDir.appendingPathComponent("DoesNotExist.wav")

        try writeSyntheticWavFile(to: wavA, durationSeconds: 1.5, frequencyHz: 261.63)
        try writeSyntheticWavFile(to: wavB, durationSeconds: 1.2, frequencyHz: 329.63)
        try Data("not-a-valid-wav-payload-0123456789".utf8).write(to: corruptWav)

        let controller = makeIsolatedController()
        controller.toggleMute() // Keep hosted test runs completely silent on the Mac speaker

        // Load first valid WAV file
        await controller.addLocalAudioFiles(urls: [wavA])

        XCTAssertNil(controller.lastPlaybackError)
        XCTAssertEqual(controller.localTracks.count, 1)
        XCTAssertEqual(controller.activeSource, .localFile)

        let trackA = try XCTUnwrap(controller.activeLocalTrack)
        XCTAssertEqual(trackA.title, "SequoiaToneA")
        XCTAssertEqual(trackA.formatLabel, "WAV")
        let decodedDurationA = try XCTUnwrap(trackA.durationSeconds)
        XCTAssertGreaterThan(decodedDurationA, 1.35)
        XCTAssertLessThan(decodedDurationA, 1.65)
        XCTAssertFalse(controller.isIndefiniteStream)
        XCTAssertTrue(controller.canSeekActiveSource)

        // Play, seek, pause
        controller.togglePlayPause()
        XCTAssertTrue(controller.isPlaying)
        XCTAssertFalse(controller.ambientEngine.isEngineRunning)

        controller.seek(to: 0.75)
        XCTAssertEqual(controller.currentTimeSeconds, 0.75, accuracy: 0.01)

        controller.togglePlayPause()
        XCTAssertFalse(controller.isPlaying)

        // Add second WAV file and verify queue navigation
        await controller.addLocalAudioFiles(urls: [wavB])
        XCTAssertEqual(controller.localTracks.count, 2)

        controller.nextTrack()
        XCTAssertEqual(controller.activeLocalTrack?.title, "SequoiaToneB")

        controller.previousTrack()
        XCTAssertEqual(controller.activeLocalTrack?.title, "SequoiaToneA")

        // Missing file reports honest user-facing error without adding corrupt entries
        await controller.addLocalAudioFiles(urls: [missingWav])
        XCTAssertNotNil(controller.lastPlaybackError)
        XCTAssertEqual(controller.localTracks.count, 2)

        // Corrupt file reports honest user-facing error without crashing
        await controller.addLocalAudioFiles(urls: [corruptWav])
        XCTAssertNotNil(controller.lastPlaybackError)
        XCTAssertEqual(controller.localTracks.count, 2)

        // Removing all local tracks cleanly falls back to Ambient
        let idsToRemove = controller.localTracks.map(\.id)
        for id in idsToRemove {
            controller.removeLocalTrack(id: id)
        }
        XCTAssertTrue(controller.localTracks.isEmpty)
        XCTAssertEqual(controller.activeSource, .ambient)
        XCTAssertFalse(controller.isPlaying)
    }

    // MARK: - 5. Source Arbitration & Web Media Command Dispatch

    func testMusicControllerSourceArbitrationAndWebMediaCommands() {
        let dispatcher = MockWebMediaDispatcher()
        let controller = makeIsolatedController(dispatcher: dispatcher)

        // Start ambient playback
        controller.togglePlayPause()
        XCTAssertEqual(controller.activeSource, .ambient)
        XCTAssertTrue(controller.isPlaying)
        XCTAssertTrue(controller.isIndefiniteStream)
        XCTAssertFalse(controller.canSeekActiveSource)
        XCTAssertTrue(controller.isNowPlayingPublished)
        XCTAssertEqual(controller.lastPublishedNowPlayingTitle, "Glass Horizon")

        let normalTabID = UUID()
        let normalSpaceID = UUID()
        controller.setAuthorizedBrowsingIdentity(.space(normalSpaceID))
        let playingWeb = WebMediaSnapshot(
            tabID: normalTabID,
            identity: .space(normalSpaceID),
            documentGeneration: 1,
            origin: "https://media.example.org",
            title: "Sequoia Live Demo",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 12.0,
            duration: 180.0,
            isLive: false,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            canControl: true
        )

        // Playing web media must NOT steal ownership while Ambient is actively playing
        controller.handleWebMediaSnapshot(playingWeb)
        XCTAssertEqual(controller.activeSource, .ambient)
        XCTAssertEqual(controller.webMediaByTab[normalTabID]?.title, "Sequoia Live Demo")

        // Pause Ambient, then receive playing web media -> surfaces automatically
        controller.togglePlayPause()
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.isNowPlayingPublished)

        controller.handleWebMediaSnapshot(playingWeb)
        XCTAssertEqual(controller.activeSource, .webMedia)
        XCTAssertEqual(controller.activeWebMedia?.tabID, normalTabID)
        XCTAssertTrue(controller.isPlaying)
        XCTAssertFalse(controller.isIndefiniteStream)
        XCTAssertTrue(controller.canSeekActiveSource)
        XCTAssertTrue(controller.isNowPlayingPublished)
        XCTAssertEqual(controller.lastPublishedNowPlayingTitle, "Sequoia Live Demo")

        // Verify typed command dispatch
        controller.togglePlayPause()
        controller.toggleMute()
        controller.setVolume(0.4)
        controller.seek(to: 42.0)

        XCTAssertEqual(
            dispatcher.sentCommands,
            [
                .init(command: .togglePlayPause, tabID: normalTabID),
                .init(command: .setMuted(true), tabID: normalTabID),
                .init(command: .setVolume(0.4), tabID: normalTabID),
                .init(command: .seekTo(42.0), tabID: normalTabID),
            ]
        )

        // Honest unavailable controls when canControl == false
        let restrictedTabID = UUID()
        let restrictedWeb = WebMediaSnapshot(
            tabID: restrictedTabID,
            identity: .space(normalSpaceID),
            documentGeneration: 1,
            origin: "https://restricted.example.org",
            title: "Embedded Cross-Origin Audio",
            isPlaying: true,
            isMuted: false,
            volume: 1.0,
            currentTime: 0,
            duration: nil,
            isLive: false,
            hasVideo: false,
            canControl: false,
            unavailableReason: "Cross-origin iframe controls are unavailable."
        )
        controller.handleWebMediaSnapshot(restrictedWeb)
        controller.selectWebMediaTab(tabID: restrictedTabID)
        let countBefore = dispatcher.sentCommands.count
        controller.togglePlayPause()
        XCTAssertEqual(dispatcher.sentCommands.count, countBefore)
        XCTAssertEqual(controller.lastPlaybackError, "Cross-origin iframe controls are unavailable.")

        // Clearing tabs falls back cleanly to Ambient
        controller.clearWebMedia(for: restrictedTabID)
        XCTAssertEqual(controller.activeSource, .webMedia)
        XCTAssertEqual(controller.activeWebMedia?.tabID, normalTabID)

        controller.clearWebMedia(for: normalTabID)
        XCTAssertEqual(controller.activeSource, .ambient)
        XCTAssertNil(controller.activeWebMedia)
        XCTAssertFalse(controller.isPlaying)
    }

    // MARK: - 6. Private Browsing Media Now Playing Exclusion Canary (PRIVACY.md)

    func testPrivateWebMediaNowPlayingExclusionCanary() {
        let controller = makeIsolatedController(enableSystemNowPlaying: false)
        let privateTabID = UUID()
        let privateSessionID = UUID()
        let normalSpaceID = UUID()
        let canaryTitle = "CANARY_PRIVATE_SONG_991"

        controller.setAuthorizedBrowsingIdentity(.privateSession(privateSessionID))

        let privateSnapshot = WebMediaSnapshot(
            tabID: privateTabID,
            identity: .privateSession(privateSessionID),
            documentGeneration: 1,
            origin: "https://private-audio.example.org",
            title: canaryTitle,
            isPlaying: true,
            isMuted: false,
            volume: 0.9,
            currentTime: 30,
            duration: 240,
            isLive: false,
            hasVideo: true,
            videoWidth: 1920,
            videoHeight: 1080,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            canControl: true
        )

        // Private playing snapshot surfaces inside Private UI ONLY and NEVER publishes to Now Playing
        controller.handleWebMediaSnapshot(privateSnapshot)
        XCTAssertEqual(controller.activeSource, .webMedia)
        XCTAssertTrue(controller.isActiveSourcePrivate)
        XCTAssertEqual(controller.displayTitle, canaryTitle)
        XCTAssertTrue(controller.isPlaying)
        XCTAssertFalse(controller.isNowPlayingPublished, "Private media must NEVER publish to Now Playing")
        XCTAssertNil(controller.lastPublishedNowPlayingTitle, "Private canary title must NEVER reach Now Playing")

        // Switch to normal non-private ambient preset -> publishes cleanly without canary
        controller.selectAmbientPreset(index: 1)
        XCTAssertEqual(controller.activeSource, .ambient)
        XCTAssertFalse(controller.isActiveSourcePrivate)
        XCTAssertTrue(controller.isNowPlayingPublished)
        XCTAssertEqual(controller.lastPublishedNowPlayingTitle, "Alabaster Light")
        XCTAssertFalse(controller.lastPublishedNowPlayingTitle?.contains(canaryTitle) ?? false)

        // Switch to normal Space -> normal non-private web media tab publishes cleanly
        controller.setAuthorizedBrowsingIdentity(.space(normalSpaceID))
        let normalTabID = UUID()
        let normalSnapshot = WebMediaSnapshot(
            tabID: normalTabID,
            identity: .space(normalSpaceID),
            documentGeneration: 1,
            origin: "https://public.example.org",
            title: "Public Focus Stream",
            isPlaying: true,
            isMuted: false,
            volume: 0.75,
            currentTime: 5,
            duration: nil,
            isLive: true,
            hasVideo: false,
            canControl: true
        )
        controller.handleWebMediaSnapshot(normalSnapshot)
        controller.selectWebMediaTab(tabID: normalTabID)
        XCTAssertTrue(controller.isNowPlayingPublished)
        XCTAssertEqual(controller.lastPublishedNowPlayingTitle, "Public Focus Stream")

        // Switch BACK to the private session & tab -> IMMEDIATELY clears Now Playing!
        controller.setAuthorizedBrowsingIdentity(.privateSession(privateSessionID))
        controller.selectWebMediaTab(tabID: privateTabID)
        XCTAssertTrue(controller.isActiveSourcePrivate)
        XCTAssertFalse(controller.isNowPlayingPublished, "Switching back to private media must clear Now Playing immediately")
        XCTAssertNil(controller.lastPublishedNowPlayingTitle)

        // Clearing the private tab drops its metadata from memory cleanly
        controller.clearWebMedia(for: privateTabID)
        XCTAssertNil(controller.webMediaByTab[privateTabID])
    }

    // MARK: - 7. UI Hosting & Contrast Parity Across Themes & All 5 Palettes

    func testMusicViewsHostCleanlyAcrossThemesAndAllPalettesWithHighContrast() {
        XCTAssertEqual(
            MusicPlayerPopoverView.shortcutHintLabel,
            "⇧⌘M",
            "Music Player shortcut hint must be ⇧⌘M (never ⌘M which is Minimize)"
        )

        let controller = makeIsolatedController()
        controller.togglePlayPause()

        for isDark in [false, true] {
            for paletteID in PaletteID.allCases {
                let palette = paletteID.tokens
                let contrast = SequoiaContrast.contrastRatio(
                    hexA: palette.accentHex(isDark: isDark),
                    hexB: palette.accentForegroundHex(isDark: isDark)
                )
                XCTAssertGreaterThanOrEqual(
                    contrast,
                    3.5,
                    "Play/Pause foreground must maintain high contrast for \(paletteID.rawValue) (isDark=\(isDark)), got \(contrast)"
                )

                var settings = BrowserSettings.default
                settings.theme = isDark ? .dark : .light
                settings.paletteID = paletteID

                // Host SidebarMiniPlayerView
                let miniView = SidebarMiniPlayerView(
                    controller: controller,
                    settings: settings,
                    isDark: isDark,
                    onOpenPlayer: {}
                )
                let miniHost = NSHostingView(rootView: miniView)
                miniHost.frame = NSRect(x: 0, y: 0, width: 200, height: 48)
                miniHost.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(miniHost.fittingSize.width, 0)
                XCTAssertGreaterThan(miniHost.fittingSize.height, 0)

                // Host MusicPlayerPopoverView
                let popoverView = MusicPlayerPopoverView(
                    controller: controller,
                    settings: settings,
                    isDark: isDark,
                    onClose: {},
                    onAddLocalMusic: {}
                )
                let popoverHost = NSHostingView(rootView: popoverView)
                popoverHost.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
                popoverHost.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(popoverHost.fittingSize.width, 0)
                XCTAssertGreaterThan(popoverHost.fittingSize.height, 0)
            }
        }
    }

    // MARK: - 8. Isolated Media Bridge Script Bundle & Security/Perf Invariants

    func testMediaBridgeScriptResourceAndSecurityInvariants() throws {
        let bundles = [Bundle.main, Bundle(for: BrowserEngine.self)]
        var scriptURL: URL?
        for bundle in bundles {
            if let url = bundle.url(forResource: "media-bridge", withExtension: "js", subdirectory: "Scripts") {
                scriptURL = url
                break
            }
            if let url = bundle.url(forResource: "media-bridge", withExtension: "js") {
                scriptURL = url
                break
            }
        }

        let resolvedURL = try XCTUnwrap(
            scriptURL,
            "media-bridge.js must be bundled into SequoiaBrowser.app resources"
        )
        let script = try String(contentsOf: resolvedURL, encoding: .utf8)

        XCTAssertFalse(script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(script.contains("'use strict'"))
        XCTAssertTrue(script.contains("sequoiaMedia"), "Must post to sequoiaMedia WKScriptMessageHandler")
        XCTAssertTrue(script.contains("__sequoiaMediaBridgeControl"), "Must expose isolated content-world command receiver")
        XCTAssertTrue(script.contains("PROGRESS_THROTTLE_MS = 1000"), "Must enforce <= 1 Hz progress rate limit")
        XCTAssertTrue(script.contains("passive: true"), "Must attach passive capture listeners")
        XCTAssertTrue(script.contains("webkitSetPresentationMode"), "Must support WebKit system PiP")
        XCTAssertTrue(script.contains("enterFloatingPresentation"), "Must support reversible floating presentation")
        XCTAssertTrue(script.contains("exitFloatingPresentation"), "Must support clean floating exit")

        // Performance & Security Invariants (A90 Speedometer 3.1 + SECURITY.md)
        XCTAssertFalse(script.contains("MutationObserver"), "Must NOT attach MutationObserver on non-media pages")
        XCTAssertFalse(script.contains("window.__"), "Must NOT pollute page window globals")
        XCTAssertFalse(script.contains("innerHTML"), "Must NOT use unsafe innerHTML DOM sinks")

        // Phase 5.1 & 6.1 Floating Video Reversible Cinema CSS, A95 Intent, A96 Async Results, A112 Frames & A93 Dirty-Form Invariants
        XCTAssertTrue(script.contains("sequoia-floating-video-style"), "Must inject idempotent floating video style sheet")
        XCTAssertTrue(script.contains("data-sequoia-floating-target"), "Must tag floating target cleanly for reversible exit")
        XCTAssertTrue(script.contains("sequoia-floating-active"), "Must toggle reversible floating active class")
        XCTAssertTrue(script.contains("scrollTo"), "Must restore saved scroll position on floating exit")
        XCTAssertTrue(script.contains("#movie_player"), "Must prioritize YouTube primary player container")
        XCTAssertTrue(script.contains("ytd-moving-thumbnail-renderer"), "Must exclude YouTube hover preview videos")
        XCTAssertTrue(script.contains("#inline-preview-player"), "Must exclude YouTube inline preview player")
        XCTAssertTrue(script.contains("readyState >= 2"), "Must require readyState >= 2 for primary video eligibility")

        // A111/A117: Zero inline-style clobbering, loopback YouTube fixture parity, missing media/fullscreen events, and inner video normalization
        XCTAssertTrue(script.contains("isLoopbackYouTubeFixture"), "Must scope YouTube fixture detection narrowly to loopback /phase51/youtube- and /phase61/youtube-")
        XCTAssertTrue(script.contains("/phase61/youtube-"), "Must exercise #movie_player path on /phase61/youtube- loopback fixtures")
        XCTAssertFalse(script.contains("floatingTargetPreviousInlineStyle"), "Must NOT save/clobber inline style attributes")
        XCTAssertFalse(script.contains("setAttribute('style'"), "Must NOT mutate target inline style attribute")
        XCTAssertFalse(script.contains("removeAttribute('style'"), "Must NOT remove target inline style attribute")
        XCTAssertFalse(script.contains("z-index: 2147483639"), "Must NOT shotgun z-index onto every ancestor")
        XCTAssertTrue(script.contains("left: 0 !important"), "Must normalize YouTube inner video left offset")
        XCTAssertTrue(script.contains("top: 0 !important"), "Must normalize YouTube inner video top offset")
        XCTAssertTrue(script.contains(".html5-video-container"), "Must normalize YouTube .html5-video-container inside floating target")
        XCTAssertTrue(script.contains(":not(:fullscreen)"), "Must never override native fullscreen styles")
        XCTAssertTrue(script.contains("'playing'"), "Must listen for playing media event")
        XCTAssertTrue(script.contains("'loadeddata'"), "Must listen for loadeddata media event")
        XCTAssertTrue(script.contains("'canplay'"), "Must listen for canplay media event")
        XCTAssertTrue(script.contains("'resize'"), "Must listen for resize media event")
        XCTAssertTrue(script.contains("fullscreenchange"), "Must listen for fullscreenchange")
        XCTAssertTrue(script.contains("webkitfullscreenchange"), "Must listen for webkitfullscreenchange")

        // A95: Strict trusted intent (never permissive !isMuted && isPlaying)
        XCTAssertTrue(script.contains("hasTrustedMediaIntent"), "Must emit hasTrustedMediaIntent")
        XCTAssertTrue(
            script.contains("event.isTrusted !== true") || script.contains("event.isTrusted === true"),
            "Must verify trusted DOM interaction events"
        )
        XCTAssertTrue(script.contains("userActivation"), "Must check navigator.userActivation.isActive")
        XCTAssertFalse(script.contains("(!isMuted && isPlaying)"), "Must NOT classify arbitrary unmuted autoplay as user-initiated")

        // A112: Real video frame & presentation telemetry
        XCTAssertTrue(script.contains("totalVideoFrames"), "Must emit totalVideoFrames")
        XCTAssertTrue(script.contains("droppedVideoFrames"), "Must emit droppedVideoFrames")
        XCTAssertTrue(script.contains("requestVideoFrameCallback"), "Must track active requestVideoFrameCallback frames")
        XCTAssertTrue(script.contains("videoRectValid"), "Must emit videoRectValid")
        XCTAssertTrue(script.contains("isElementFullscreen"), "Must emit isElementFullscreen")
        XCTAssertTrue(script.contains("hasActiveCaptionTrack"), "Must emit hasActiveCaptionTrack")

        // A96: Typed async command statuses & new Phase 6.1 commands
        XCTAssertTrue(script.contains("userActivationRequired"), "Must map NotAllowedError to userActivationRequired")
        XCTAssertTrue(script.contains("rejectedPromise"), "Must report rejectedPromise honestly")
        XCTAssertTrue(script.contains("exitFullscreen"), "Must support exitFullscreen")
        XCTAssertTrue(script.contains("exitSystemPiP"), "Must support exitSystemPiP")
        XCTAssertTrue(script.contains("reconcilePresentation"), "Must support reconcilePresentation")
        XCTAssertTrue(script.contains("probeVideoFrames"), "Must support probeVideoFrames")
        XCTAssertTrue(script.contains("probeDirtyFormState"), "Must support probeDirtyFormState")

        // A93: Privacy-safe dirty-form boolean hook
        XCTAssertTrue(script.contains("type: 'dirtyForm'"), "Must emit dirtyForm boolean events")
        XCTAssertTrue(script.contains("hasUnsavedChanges"), "Must emit hasUnsavedChanges boolean")
        XCTAssertTrue(script.contains("hasBeforeUnloadHandler"), "Must emit hasBeforeUnloadHandler boolean")

        // Phase 6.2 (A130, A131, A127 Hotspot #7, A120, A121, A122)
        XCTAssertTrue(script.contains("cancelVideoFrameCallback"), "A130: Must cancel pending rVFC handles on pause/ended/emptied/route change")
        XCTAssertTrue(script.contains("rvfcPendingHandles"), "A130: Must track pending rVFC handles with source & documentGeneration guard")
        XCTAssertTrue(script.contains("__sequoiaAllowFixtureHooks"), "A131: Must gate fixture hooks behind explicit __sequoiaAllowFixtureHooks")
        XCTAssertTrue(script.contains("ALLOW_FIXTURE_HOOKS"), "A131: Must read and delete fixture hook flag once at startup")
        XCTAssertTrue(script.contains("hasActiveUploadOrFileSelection"), "A121: Must emit privacy-safe upload/file-selection boolean")
        XCTAssertTrue(script.contains("hasActiveRealtimeCaptureOrRTC"), "A121: Must emit privacy-safe live capture/RTC boolean")
        XCTAssertTrue(script.contains("isPaused:"), "A120: Must return isPaused in buildCommandResult")
        XCTAssertTrue(script.contains("isSeeking:"), "A120: Must return isSeeking in buildCommandResult")
        XCTAssertTrue(script.contains("isEnded:"), "A120: Must return isEnded in buildCommandResult")
        XCTAssertTrue(script.contains("FULL_SCAN_INTERVAL_MS"), "Hotspot #7: Must fast-path steady-state timeupdate without 1 Hz full DOM scan")
        XCTAssertTrue(script.contains("STRUCTURAL_DEBOUNCE_MS"), "Hotspot #7: Must coalesce bursty structural media events")
        XCTAssertTrue(script.contains("document.hidden === true"), "Hotspot #7: Must suppress hidden muted background timeupdate IPC")

        // Phase 6.2 Audited Continuation (A142, A143)
        XCTAssertTrue(script.contains("dirtyControlsByForm"), "A142: Must track dirty controls per form instead of a single global boolean")
        XCTAssertTrue(script.contains("dirtyStandaloneEditors"), "A142: Must track standalone editors separately from forms")
        XCTAssertTrue(script.contains("event.defaultPrevented === true"), "A142: Must honor defaultPrevented on submit/reset")
        XCTAssertTrue(script.contains("PASSIVE_BUBBLE"), "A142: Must observe submit/reset in bubble phase")
        XCTAssertTrue(script.contains("isActivityProbeComplete"), "A143: Must emit positive completeness flag on probeDirtyFormState")
        XCTAssertTrue(script.contains("hasUncertainActivity"), "A143: Must emit conservative uncertainty flag on probeDirtyFormState")
        XCTAssertTrue(script.contains("RECENT_UPLOAD_WINDOW_MS"), "A143: Must bound recent upload/drop/cleared-file protection window")
        XCTAssertTrue(script.contains("handleFileDropEvent"), "A143: Must track boolean-only file drops without reading filenames")
    }

    // MARK: - 9. Phase 5.1 Multi-Tab Arbitration: Muted Background Autoplay Must Never Steal Ownership

    func testMutedBackgroundAutoplayDoesNotStealOwnershipFromActiveUserVideo() {
        let controller = makeIsolatedController(enableSystemNowPlaying: false)
        let spaceID = UUID()
        let privateSessionID = UUID()
        let userVideoTabID = UUID()
        let backgroundPreviewTabID = UUID()
        let privateTabID = UUID()

        controller.setAuthorizedBrowsingIdentity(.space(spaceID))

        let userVideo = WebMediaSnapshot(
            tabID: userVideoTabID,
            identity: .space(spaceID),
            documentGeneration: 1,
            origin: "https://www.youtube.com",
            title: "Sequoia Architecture Keynote",
            isPlaying: true,
            isMuted: false,
            volume: 0.85,
            currentTime: 24,
            duration: 600,
            isLive: false,
            hasVideo: true,
            videoWidth: 1920,
            videoHeight: 1080,
            isPrimaryCandidate: true,
            isSystemPiP: false,
            isUserInitiated: true,
            canControl: true
        )

        let mutedAutoplayPreview = WebMediaSnapshot(
            tabID: backgroundPreviewTabID,
            identity: .space(spaceID),
            documentGeneration: 1,
            origin: "https://news.example.org",
            title: "Silent Background Banner Loop",
            isPlaying: true,
            isMuted: true,
            volume: 0.0,
            currentTime: 2,
            duration: 12,
            isLive: false,
            hasVideo: true,
            videoWidth: 480,
            videoHeight: 270,
            isPrimaryCandidate: false,
            isSystemPiP: false,
            isUserInitiated: false,
            canControl: true
        )

        // User-initiated playing video becomes active web media
        controller.handleWebMediaSnapshot(userVideo)
        XCTAssertEqual(controller.activeSource, .webMedia)
        XCTAssertEqual(controller.activeWebMediaTabID, userVideoTabID)
        XCTAssertEqual(controller.displayTitle, "Sequoia Architecture Keynote")
        XCTAssertTrue(controller.isNowPlayingPublished)
        XCTAssertEqual(controller.lastPublishedNowPlayingTitle, "Sequoia Architecture Keynote")

        // Muted non-user-initiated background autoplay preview MUST NOT steal ownership
        controller.handleWebMediaSnapshot(mutedAutoplayPreview)
        XCTAssertEqual(controller.activeSource, .webMedia)
        XCTAssertEqual(controller.activeWebMediaTabID, userVideoTabID)
        XCTAssertEqual(controller.displayTitle, "Sequoia Architecture Keynote")
        XCTAssertEqual(controller.webMediaByTab.count, 2)
        XCTAssertEqual(controller.orderedWebMediaTabs.first?.tabID, userVideoTabID)

        // Explicitly user-selected tab also resists stealing from muted background autoplay
        controller.selectWebMediaTab(tabID: userVideoTabID)
        controller.handleWebMediaSnapshot(mutedAutoplayPreview)
        XCTAssertEqual(controller.activeWebMediaTabID, userVideoTabID)

        // Switch into Private Browsing session -> private video plays without publishing to Now Playing
        controller.setAuthorizedBrowsingIdentity(.privateSession(privateSessionID))
        let privateVideo = WebMediaSnapshot(
            tabID: privateTabID,
            identity: .privateSession(privateSessionID),
            documentGeneration: 1,
            origin: "https://private-video.example.org",
            title: "PRIVATE_FLOATING_CANARY_51",
            isPlaying: true,
            isMuted: false,
            volume: 0.9,
            currentTime: 5,
            duration: 120,
            isLive: false,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isSystemPiP: false,
            isUserInitiated: true,
            canControl: true
        )
        controller.handleWebMediaSnapshot(privateVideo)
        controller.selectWebMediaTab(tabID: privateTabID)
        XCTAssertTrue(controller.isActiveSourcePrivate)
        XCTAssertFalse(controller.isNowPlayingPublished)
        XCTAssertNil(controller.lastPublishedNowPlayingTitle)

        // Muted background autoplay from a different Space must NEVER hijack active private user-selected video
        controller.handleWebMediaSnapshot(mutedAutoplayPreview)
        XCTAssertEqual(controller.activeWebMediaTabID, privateTabID)
        XCTAssertFalse(controller.isNowPlayingPublished)
        XCTAssertNil(controller.lastPublishedNowPlayingTitle)
    }

    // MARK: - 10. Phase 6.1 (A92) Private Media Metadata Isolation Across Open Sessions & Spaces

    func testPrivateMediaMetadataStrictlyIsolatedAcrossSpaceAndPrivateSwitchesA92() {
        let controller = makeIsolatedController(enableSystemNowPlaying: false)
        let spaceA = UUID()
        let spaceB = UUID()
        let privateSessionID = UUID()
        let privateTabID = UUID()
        let spaceBTabID = UUID()

        let canaryTitle = "CANARY_PRIVATE_MEDIA_A92"
        let canaryOrigin = "https://private-canary.example"

        // 1. Activate Private session and play private media
        controller.setAuthorizedBrowsingIdentity(.privateSession(privateSessionID))
        let privateSnapshot = WebMediaSnapshot(
            tabID: privateTabID,
            identity: .privateSession(privateSessionID),
            documentGeneration: 1,
            origin: canaryOrigin,
            title: canaryTitle,
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 18,
            duration: 180,
            isLive: false,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            canControl: true,
            hasTrustedMediaIntent: true
        )
        controller.handleWebMediaSnapshot(privateSnapshot)

        XCTAssertEqual(controller.activeSource, .webMedia)
        XCTAssertEqual(controller.activeWebMedia?.tabID, privateTabID)
        XCTAssertEqual(controller.orderedWebMediaTabs.map(\.tabID), [privateTabID])
        XCTAssertEqual(controller.displayTitle, canaryTitle)
        XCTAssertFalse(controller.isNowPlayingPublished)
        XCTAssertNil(controller.lastPublishedNowPlayingTitle)

        // 2. Switch to Normal Space A while Private session stays open -> ZERO trace of private canary!
        controller.setAuthorizedBrowsingIdentity(.space(spaceA))

        XCTAssertTrue(controller.orderedWebMediaTabs.isEmpty, "Normal Space A must not list private web media")
        XCTAssertNil(controller.activeWebMedia, "Normal Space A must not expose private activeWebMedia")
        XCTAssertEqual(controller.activeSource, .ambient)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.displayTitle.contains(canaryTitle))
        XCTAssertFalse(controller.displayArtist.contains(canaryOrigin))
        XCTAssertFalse(controller.displayAlbum.contains("Private"))
        XCTAssertFalse(controller.isNowPlayingPublished)
        XCTAssertNil(controller.lastPublishedNowPlayingTitle)

        // Attempt to select private tab from Normal Space A must be rejected
        controller.selectWebMediaTab(tabID: privateTabID)
        XCTAssertNil(controller.activeWebMedia)
        XCTAssertFalse(controller.displayTitle.contains(canaryTitle))

        // Host SidebarMiniPlayerView & MusicPlayerPopoverView in Normal Space A to verify clean layout & zero canary leak
        let settings = BrowserSettings.default
        let miniHost = NSHostingView(
            rootView: SidebarMiniPlayerView(
                controller: controller,
                settings: settings,
                isDark: true,
                onOpenPlayer: {}
            )
        )
        miniHost.frame = NSRect(x: 0, y: 0, width: 200, height: 48)
        miniHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(miniHost.fittingSize.height, 0)

        let popoverHost = NSHostingView(
            rootView: MusicPlayerPopoverView(
                controller: controller,
                settings: settings,
                isDark: true,
                onClose: {}
            )
        )
        popoverHost.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        popoverHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(popoverHost.fittingSize.height, 0)

        // 3. Cross-Space isolation: Space B media does not appear in Space A, appears only in Space B
        let spaceBSnapshot = WebMediaSnapshot(
            tabID: spaceBTabID,
            identity: .space(spaceB),
            documentGeneration: 1,
            origin: "https://space-b.example.org",
            title: "Space B Documentary",
            isPlaying: true,
            isMuted: false,
            volume: 0.75,
            currentTime: 10,
            duration: 300,
            isLive: false,
            hasVideo: true,
            videoWidth: 1920,
            videoHeight: 1080,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            canControl: true,
            hasTrustedMediaIntent: true
        )
        controller.handleWebMediaSnapshot(spaceBSnapshot)
        XCTAssertTrue(controller.orderedWebMediaTabs.isEmpty, "Space B media must not appear in Space A")
        XCTAssertNil(controller.activeWebMedia)

        controller.setAuthorizedBrowsingIdentity(.space(spaceB))
        XCTAssertEqual(controller.orderedWebMediaTabs.map(\.tabID), [spaceBTabID])
        XCTAssertEqual(controller.activeWebMedia?.title, "Space B Documentary")
        XCTAssertTrue(controller.isNowPlayingPublished)
        XCTAssertEqual(controller.lastPublishedNowPlayingTitle, "Space B Documentary")

        // 4. Switch back to still-open Private session -> private media visible again, Now Playing cleared!
        controller.setAuthorizedBrowsingIdentity(.privateSession(privateSessionID))
        XCTAssertEqual(controller.activeSource, .webMedia)
        XCTAssertEqual(controller.activeWebMedia?.tabID, privateTabID)
        XCTAssertEqual(controller.displayTitle, canaryTitle)
        XCTAssertFalse(controller.isNowPlayingPublished)
        XCTAssertNil(controller.lastPublishedNowPlayingTitle)

        // 5. Close Private session -> permanently purged even if a stale late callback arrives!
        controller.clearPrivateWebMedia(forSession: privateSessionID)
        XCTAssertTrue(controller.orderedWebMediaTabs.isEmpty)
        XCTAssertNil(controller.activeWebMedia)
        XCTAssertNil(controller.webMediaByTab[privateTabID])
        XCTAssertFalse(controller.displayTitle.contains(canaryTitle))

        // Late/stale callback for closed private session MUST be dropped permanently
        controller.handleWebMediaSnapshot(privateSnapshot)
        XCTAssertNil(controller.webMediaByTab[privateTabID])
        XCTAssertNil(controller.activeWebMedia)
        XCTAssertFalse(controller.displayTitle.contains(canaryTitle))
    }

    // MARK: - 11. Phase 6.1 (A96) Typed Async Command Result Rollback on Rejected Playback

    func testWebMediaAsyncCommandFailureRollsBackStateAndReportsErrorA96() async {
        let dispatcher = MockWebMediaDispatcher()
        let controller = makeIsolatedController(dispatcher: dispatcher, enableSystemNowPlaying: false)
        let spaceID = UUID()
        let tabID = UUID()

        controller.setAuthorizedBrowsingIdentity(.space(spaceID))
        let pausedVideo = WebMediaSnapshot(
            tabID: tabID,
            identity: .space(spaceID),
            documentGeneration: 1,
            origin: "https://video.example.org",
            title: "Strict Autoplay Video",
            isPlaying: false,
            isMuted: false,
            volume: 0.8,
            currentTime: 15,
            duration: 120,
            isLive: false,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: false,
            isUserInitiated: false,
            canControl: true,
            hasTrustedMediaIntent: false
        )
        controller.handleWebMediaSnapshot(pausedVideo)
        controller.selectWebMediaTab(tabID: tabID)
        XCTAssertFalse(controller.isPlaying)

        // Simulate NotAllowedError / userActivationRequired from isolated media bridge
        dispatcher.asyncResultOverride = MediaBridgeCommandResult(
            status: .userActivationRequired,
            detail: nil,
            isPlaying: false
        )
        let playResult = await controller.togglePlayPauseAsync()
        XCTAssertEqual(playResult.status, .userActivationRequired)
        XCTAssertFalse(controller.isPlaying, "Failed play must roll back optimistic isPlaying")
        XCTAssertNotNil(controller.lastPlaybackError)

        // Simulate rejected seek rollback
        dispatcher.asyncResultOverride = MediaBridgeCommandResult(
            status: .invalidState,
            detail: "Video source changed during seek.",
            currentTime: 15
        )
        let seekResult = await controller.seekAsync(to: 60)
        XCTAssertEqual(seekResult.status, .invalidState)
        XCTAssertEqual(controller.currentTimeSeconds, 15, accuracy: 0.01)
        XCTAssertEqual(controller.lastPlaybackError, "Video source changed during seek.")
    }

    // MARK: - 12. Phase 6.2 (A132) Explicit Seek Invalidates Now Playing Reuse & Resyncs

    func testExplicitSeekInvalidatesNowPlayingDedupAndRepublishesA132() async {
        let dispatcher = MockWebMediaDispatcher()
        let controller = makeIsolatedController(dispatcher: dispatcher, enableSystemNowPlaying: false)
        let spaceID = UUID()
        let tabID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        controller.setAuthorizedBrowsingIdentity(.space(spaceID))

        let snap1 = WebMediaSnapshot(
            tabID: tabID,
            identity: .space(spaceID),
            documentGeneration: 1,
            origin: "https://video.example.org",
            title: "Phase 6.2 Energy Video",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 10.0,
            duration: 300.0,
            isLive: false,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            canControl: true,
            hasTrustedMediaIntent: true,
            updatedAt: baseDate
        )
        controller.handleWebMediaSnapshot(snap1)
        XCTAssertTrue(controller.isNowPlayingPublished)
        let afterFirstPublish = controller.nowPlayingPublishCount
        XCTAssertGreaterThan(afterFirstPublish, 0)

        // Steady 1 Hz progress tick within < 0.75s drift MUST reuse Now Playing (no extra publish)
        let snap2 = WebMediaSnapshot(
            tabID: tabID,
            identity: .space(spaceID),
            documentGeneration: 1,
            origin: "https://video.example.org",
            title: "Phase 6.2 Energy Video",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 11.0,
            duration: 300.0,
            isLive: false,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            canControl: true,
            hasTrustedMediaIntent: true,
            updatedAt: baseDate.addingTimeInterval(1.0)
        )
        controller.handleWebMediaSnapshot(snap2)
        XCTAssertEqual(controller.nowPlayingPublishCount, afterFirstPublish, "Steady progress tick must reuse Now Playing")

        // Explicit synchronous seek(to:) MUST clear publishedWebSnapshot and republish immediately
        controller.seek(to: 95.0)
        let afterSyncSeek = controller.nowPlayingPublishCount
        XCTAssertEqual(afterSyncSeek, afterFirstPublish + 1, "Explicit seek(to:) must resync Now Playing")
        XCTAssertEqual(controller.currentTimeSeconds, 95.0, accuracy: 0.01)

        // Explicit async seekAsync(to:) MUST also invalidate publishedWebSnapshot and republish
        dispatcher.asyncResultOverride = MediaBridgeCommandResult(
            status: .success,
            isPlaying: true,
            currentTime: 150.0
        )
        let seekResult = await controller.seekAsync(to: 150.0)
        XCTAssertTrue(seekResult.isSuccess)
        XCTAssertGreaterThan(controller.nowPlayingPublishCount, afterSyncSeek, "Explicit seekAsync(to:) must resync Now Playing")
        XCTAssertEqual(controller.currentTimeSeconds, 150.0, accuracy: 0.01)
    }

    // MARK: - 13. Phase 6.2 (Hotspot #5) Monotonic Ambient Elapsed Time Without Background Timer

    func testAmbientMonotonicElapsedTimeAdvancesWithoutBackgroundTaskHotspot5() {
        let controller = makeIsolatedController(enableSystemNowPlaying: false)
        XCTAssertEqual(controller.activeSource, .ambient)
        XCTAssertEqual(controller.liveAmbientElapsedSeconds(), 0, accuracy: 0.01)

        controller.togglePlayPause()
        XCTAssertTrue(controller.isPlaying)

        let now = ContinuousClock.now
        let plusFive = now.advanced(by: .seconds(5))
        let plusThirty = now.advanced(by: .seconds(30))

        let elapsed5 = controller.liveAmbientElapsedSeconds(at: plusFive)
        let elapsed30 = controller.liveAmbientElapsedSeconds(at: plusThirty)
        XCTAssertGreaterThanOrEqual(elapsed5, 4.5)
        XCTAssertLessThanOrEqual(elapsed5, 5.5)
        XCTAssertGreaterThanOrEqual(elapsed30, 29.5)
        XCTAssertLessThanOrEqual(elapsed30, 30.5)

        // Switching presets resets elapsed clock cleanly
        controller.selectAmbientPreset(index: 1)
        XCTAssertLessThan(controller.liveAmbientElapsedSeconds(), 1.0)

        // Pausing stops elapsed progression cleanly
        controller.togglePlayPause()
        XCTAssertFalse(controller.isPlaying)
        let pausedElapsed = controller.liveAmbientElapsedSeconds()
        XCTAssertEqual(
            controller.liveAmbientElapsedSeconds(at: ContinuousClock.now.advanced(by: .seconds(20))),
            pausedElapsed,
            accuracy: 0.001,
            "Paused ambient elapsed time must stay frozen"
        )
    }

    // MARK: - 14. Phase 6.2 (Hotspot #2) LocalAudioPlayer 1 Hz Observer Pause/Resume & Artwork NSCache

    func testLocalAudioPlayerOneHzObserverPauseResumeAndArtworkNSCacheHotspot2() async throws {
        XCTAssertEqual(LocalAudioPlayer.periodicTimeObserverIntervalSeconds, 1.0)
        XCTAssertEqual(SequoiaLocalArtworkCache.shared.countLimit, 32)

        let tempDir = try makeTemporaryDirectory()
        let wavURL = tempDir.appendingPathComponent("Hotspot2Observer.wav")
        try writeSyntheticWavFile(to: wavURL, durationSeconds: 2.0, frequencyHz: 330.0)

        let controller = makeIsolatedController()
        controller.toggleMute()
        await controller.addLocalAudioFiles(urls: [wavURL])

        // Initially no progress UI is visible -> periodic time observer must NOT be installed
        XCTAssertFalse(controller.shouldObserveLocalProgress)
        XCTAssertFalse(controller.localPlayer.isTimeObserverInstalled)

        // Making progress UI visible installs the 1 Hz observer
        controller.setProgressUIVisible(true)
        XCTAssertTrue(controller.shouldObserveLocalProgress)
        XCTAssertTrue(controller.localPlayer.isTimeObserverInstalled)

        // Occluding the window immediately suspends/removes the observer
        controller.setPowerState(isLowPowerMode: false, isOccluded: true)
        XCTAssertFalse(controller.shouldObserveLocalProgress)
        XCTAssertFalse(controller.localPlayer.isTimeObserverInstalled)

        // Unoccluding restores the observer cleanly
        controller.setPowerState(isLowPowerMode: false, isOccluded: false)
        XCTAssertTrue(controller.shouldObserveLocalProgress)
        XCTAssertTrue(controller.localPlayer.isTimeObserverInstalled)

        // Hiding progress UI removes the observer again
        controller.setProgressUIVisible(false)
        XCTAssertFalse(controller.localPlayer.isTimeObserverInstalled)

        // Verify SequoiaLocalArtworkCache caches decoded NSImage by track.id without re-decoding
        let cache = SequoiaLocalArtworkCache(countLimit: 32)
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 8,
                pixelsHigh: 8,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        let jpegData = try XCTUnwrap(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]))
        let trackID = UUID()

        XCTAssertNil(cache.cachedImage(for: trackID))
        let firstDecoded = try XCTUnwrap(cache.image(for: trackID, jpegData: jpegData))
        let secondHit = try XCTUnwrap(cache.image(for: trackID, jpegData: jpegData))
        XCTAssertTrue(firstDecoded === secondHit, "Second artwork lookup must return cached NSImage instance")

        cache.removeImage(for: trackID)
        XCTAssertNil(cache.cachedImage(for: trackID))
    }

    // MARK: - 15. Phase 6.2 (Hotspot #6) Equalizer Respects Low Power Mode, Occlusion & Reduce Motion

    func testMusicEqualizerBarsRespectLowPowerModeOcclusionAndReduceMotionHotspot6() {
        let powerState = AppPowerState(isLowPowerModeEnabled: false, thermalState: .nominal)

        XCTAssertTrue(
            MusicEqualizerBarsView.shouldAnimate(isAnimating: true, reduceMotion: false, powerState: powerState),
            "Should animate normally when playing with nominal power & visible window"
        )
        XCTAssertFalse(
            MusicEqualizerBarsView.shouldAnimate(isAnimating: false, reduceMotion: false, powerState: powerState)
        )
        XCTAssertFalse(
            MusicEqualizerBarsView.shouldAnimate(isAnimating: true, reduceMotion: true, powerState: powerState),
            "Must respect Reduce Motion"
        )

        powerState.updateLowPowerMode(true)
        XCTAssertFalse(
            MusicEqualizerBarsView.shouldAnimate(isAnimating: true, reduceMotion: false, powerState: powerState),
            "Must stop repeating animation in Low Power Mode"
        )

        powerState.updateLowPowerMode(false)
        powerState.updateWindowOccluded(true)
        XCTAssertFalse(
            MusicEqualizerBarsView.shouldAnimate(isAnimating: true, reduceMotion: false, powerState: powerState),
            "Must stop repeating animation when window is occluded"
        )

        powerState.updateWindowOccluded(false)
        powerState.updateWindowMiniaturized(true)
        XCTAssertFalse(
            MusicEqualizerBarsView.shouldAnimate(isAnimating: true, reduceMotion: false, powerState: powerState),
            "Must stop repeating animation when window is miniaturized"
        )

        powerState.updateWindowMiniaturized(false)
        powerState.updateThermalState(.serious)
        XCTAssertFalse(
            MusicEqualizerBarsView.shouldAnimate(isAnimating: true, reduceMotion: false, powerState: powerState),
            "Must stop repeating animation under serious thermal pressure"
        )

        // Verify MusicEqualizerBarsView & MusicPlayerPopoverView host cleanly both with and without AppPowerState
        let controller = makeIsolatedController()
        controller.togglePlayPause()

        let eqHost = NSHostingView(
            rootView: MusicEqualizerBarsView(accentColor: .white, isAnimating: true)
                .environment(powerState)
        )
        eqHost.frame = NSRect(x: 0, y: 0, width: 20, height: 14)
        eqHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(eqHost.fittingSize.width, 0)

        let popoverHost = NSHostingView(
            rootView: MusicPlayerPopoverView(
                controller: controller,
                settings: .default,
                isDark: true,
                onClose: {}
            )
            .environment(powerState)
        )
        popoverHost.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        popoverHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(popoverHost.fittingSize.width, 0)
    }

    // MARK: - 16. Phase 6.2 (A144) Closed Private-Session Overflow (> 64 Cap) & Live Owner Validation

    func testClosedPrivateSessionOverflowAndLiveOwnerValidationRejectsLateSnapshotsA144() {
        let dispatcher = MockWebMediaDispatcher()
        let controller = makeIsolatedController(dispatcher: dispatcher, enableSystemNowPlaying: false)
        let spaceA = UUID()
        let spaceB = UUID()

        controller.setAuthorizedBrowsingIdentity(.space(spaceA))

        // Simulate 70 closed private sessions (exceeding the 64-entry closedPrivateSessionIDs FIFO cap).
        let firstPrivateSessionID = UUID()
        let firstPrivateTabID = UUID()
        let firstPrivateCanary = "CANARY_LATE_PRIVATE_SESSION_1"

        for index in 0..<70 {
            let sid = (index == 0) ? firstPrivateSessionID : UUID()
            let tid = (index == 0) ? firstPrivateTabID : UUID()
            let title = (index == 0) ? firstPrivateCanary : "Private Track \(index)"

            controller.setAuthorizedBrowsingIdentity(.privateSession(sid))
            let snap = WebMediaSnapshot(
                tabID: tid,
                identity: .privateSession(sid),
                documentGeneration: 1,
                origin: "https://private-\(index).example",
                title: title,
                isPlaying: true,
                isMuted: false,
                volume: 0.8,
                currentTime: 5,
                duration: 120,
                isLive: false,
                hasVideo: true,
                videoWidth: 1280,
                videoHeight: 720,
                isPrimaryCandidate: true,
                isUserInitiated: true,
                canControl: true,
                hasTrustedMediaIntent: true
            )
            controller.handleWebMediaSnapshot(snap)
            XCTAssertEqual(controller.webMediaByTab[tid]?.title, title)
            XCTAssertFalse(controller.isNowPlayingPublished)

            controller.clearPrivateWebMedia(forSession: sid)
            XCTAssertNil(controller.webMediaByTab[tid])
        }

        // Return to Normal Space A, then deliver a late callback for Private Session #1
        // (which has already been evicted from the 64-entry FIFO closedPrivateSessionIDs set).
        controller.setAuthorizedBrowsingIdentity(.space(spaceA))
        let lateSession1Snapshot = WebMediaSnapshot(
            tabID: firstPrivateTabID,
            identity: .privateSession(firstPrivateSessionID),
            documentGeneration: 1,
            origin: "https://private-0.example",
            title: firstPrivateCanary,
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 12,
            duration: 120,
            isLive: false,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            canControl: true,
            hasTrustedMediaIntent: true
        )
        controller.handleWebMediaSnapshot(lateSession1Snapshot)

        // MUST achieve ZERO caching, ZERO chrome exposure, and ZERO Now Playing publication.
        XCTAssertNil(
            controller.webMediaByTab[firstPrivateTabID],
            "Late snapshot for closed private session #1 must NEVER be cached even after 70 closed sessions"
        )
        XCTAssertNil(controller.activeWebMedia)
        XCTAssertFalse(controller.displayTitle.contains(firstPrivateCanary))
        XCTAssertFalse(controller.isNowPlayingPublished)
        XCTAssertNil(controller.lastPublishedNowPlayingTitle)

        // Verify commandDispatcher.isLiveWebMediaOwner == false also rejects and purges stale entries.
        let closedNormalTabID = UUID()
        let liveSpaceBTabID = UUID()
        dispatcher.liveOwnerPredicate = { snap in
            snap.tabID == liveSpaceBTabID
        }

        let staleNormalSnapshot = WebMediaSnapshot(
            tabID: closedNormalTabID,
            identity: .space(spaceA),
            documentGeneration: 1,
            origin: "https://closed-tab.example.org",
            title: "Closed Tab Audio",
            isPlaying: true,
            isMuted: false,
            volume: 0.7,
            currentTime: 3,
            duration: 60,
            isLive: false,
            hasVideo: false,
            isPrimaryCandidate: false,
            isUserInitiated: true,
            canControl: true,
            hasTrustedMediaIntent: true
        )
        controller.handleWebMediaSnapshot(staleNormalSnapshot)
        XCTAssertNil(
            controller.webMediaByTab[closedNormalTabID],
            "Snapshot rejected by isLiveWebMediaOwner must never be cached"
        )

        // Confirm legitimate background web media for an open Normal Space B still caches cleanly
        // while viewing Space A and surfaces when switching to Space B.
        let openSpaceBSnapshot = WebMediaSnapshot(
            tabID: liveSpaceBTabID,
            identity: .space(spaceB),
            documentGeneration: 1,
            origin: "https://space-b.example.org",
            title: "Open Space B Live Stream",
            isPlaying: true,
            isMuted: false,
            volume: 0.85,
            currentTime: 22,
            duration: 400,
            isLive: false,
            hasVideo: true,
            videoWidth: 1920,
            videoHeight: 1080,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            canControl: true,
            hasTrustedMediaIntent: true
        )
        controller.handleWebMediaSnapshot(openSpaceBSnapshot)
        XCTAssertEqual(controller.webMediaByTab[liveSpaceBTabID]?.title, "Open Space B Live Stream")
        XCTAssertNil(controller.activeWebMedia, "Space B media must stay hidden while viewing Space A")

        controller.setAuthorizedBrowsingIdentity(.space(spaceB))
        XCTAssertEqual(controller.activeWebMedia?.tabID, liveSpaceBTabID)
        XCTAssertEqual(controller.displayTitle, "Open Space B Live Stream")
        XCTAssertTrue(controller.isNowPlayingPublished)
        XCTAssertEqual(controller.lastPublishedNowPlayingTitle, "Open Space B Live Stream")
    }
}
