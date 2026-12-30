import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Observation
import QuartzCore
import SwiftUI
import WebKit
import XCTest
@testable import SequoiaBrowser

private final class Phase62WeakRef<Object: AnyObject> {
    weak var value: Object?
    init(_ value: Object?) {
        self.value = value
    }
}

@MainActor
private final class Phase62DriverBox {
    var finished: Bool = false
    var error: (any Error)?
}

/// Synthesizes deterministic bright and naturally dark moving-shape H.264 `.mp4` fixtures
/// using native Apple `AVFoundation` (`AVAssetWriter` + `CVPixelBuffer`). Zero external binaries
/// or copyrighted media.
private enum Phase62SyntheticVideoGenerator {
    enum GeneratorError: Error, LocalizedError {
        case cannotAddInput
        case failedToStartWriting(String)
        case pixelBufferAllocationFailed
        case appendFailed(String)
        case finishFailed(String)

        var errorDescription: String? {
            switch self {
            case .cannotAddInput: return "AVAssetWriter could not add video input."
            case .failedToStartWriting(let msg): return "AVAssetWriter failed to start: \(msg)"
            case .pixelBufferAllocationFailed: return "Could not allocate CVPixelBuffer."
            case .appendFailed(let msg): return "Failed to append video frame: \(msg)"
            case .finishFailed(let msg): return "AVAssetWriter finish failed: \(msg)"
            }
        }
    }

    enum Palette: Sendable {
        /// Bright high-luminance background with contrasting bright moving block.
        case brightMoving
        /// Legitimately dark cinema scene (low overall luminance < 0.25) with visible moving mid-tone block (A120).
        case darkMoving
    }

    nonisolated static func generateMovingH264MP4(
        width: Int,
        height: Int,
        palette: Palette,
        durationSeconds: Int = 6,
        fps: Int = 12,
        includeAudioTrack: Bool = false
    ) async throws -> Data {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SequoiaPhase62MP4Synth", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let outputURL = tempDir.appendingPathComponent("p62-\(width)x\(height)-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let outputSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 320_000,
                AVVideoMaxKeyFrameIntervalKey: fps,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
        input.expectsMediaDataInRealTime = false

        let pixelBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelBufferAttrs
        )

        guard writer.canAdd(input) else {
            throw GeneratorError.cannotAddInput
        }
        writer.add(input)

        let audioSampleRate: Double = 44_100
        let audioInput: AVAssetWriterInput?
        if includeAudioTrack {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audioSampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(aInput) else {
                throw GeneratorError.cannotAddInput
            }
            writer.add(aInput)
            audioInput = aInput
        } else {
            audioInput = nil
        }

        guard writer.startWriting() else {
            throw GeneratorError.failedToStartWriting(writer.error?.localizedDescription ?? "unknown")
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = durationSeconds * fps
        let samplesPerFrame = Int((audioSampleRate / Double(fps)).rounded())
        let blockWidth = max(44, width / 3)
        let blockHeight = max(44, height / 2)

        var videoIndex = 0
        var audioIndex = audioInput == nil ? totalFrames : 0

        // Non-deadlocking dual-track feed: service whichever input is ready for more data.
        while (videoIndex < totalFrames || audioIndex < totalFrames) && writer.status == .writing {
            var didAppend = false

            if videoIndex < totalFrames && input.isReadyForMoreMediaData {
                var maybeBuffer: CVPixelBuffer?
                let status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_32BGRA,
                    pixelBufferAttrs as CFDictionary,
                    &maybeBuffer
                )
                guard status == kCVReturnSuccess, let pixelBuffer = maybeBuffer else {
                    throw GeneratorError.pixelBufferAllocationFailed
                }

                let phase = Double(videoIndex % (fps * 2)) / Double(fps * 2)
                let sweep = phase < 0.5 ? (phase * 2.0) : ((1.0 - phase) * 2.0)
                let maxX = max(1, width - blockWidth)
                let blockLeft = Int(Double(maxX) * sweep)
                let blockRight = blockLeft + blockWidth
                let blockTop = (height - blockHeight) / 2
                let blockBottom = blockTop + blockHeight

                let bgB: UInt8
                let bgG: UInt8
                let bgR: UInt8
                let fgB: UInt8
                let fgG: UInt8
                let fgR: UInt8

                switch palette {
                case .brightMoving:
                    bgB = 215
                    bgG = 148
                    bgR = 54
                    fgB = 40
                    fgG = 220
                    fgR = 250
                case .darkMoving:
                    // Naturally dark night scene background with moving mid-tone slate block (luminance ~0.12 overall).
                    bgB = 18
                    bgG = 12
                    bgR = 10
                    fgB = 118
                    fgG = 90
                    fgR = 72
                }

                CVPixelBufferLockBaseAddress(pixelBuffer, [])
                if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
                    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                    let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)

                    for y in 0..<height {
                        let row = ptr.advanced(by: y * bytesPerRow)
                        let inBlockY = y >= blockTop && y < blockBottom
                        for x in 0..<width {
                            let offset = x * 4
                            if inBlockY && x >= blockLeft && x < blockRight {
                                row[offset] = fgB
                                row[offset + 1] = fgG
                                row[offset + 2] = fgR
                            } else {
                                row[offset] = bgB
                                row[offset + 1] = bgG
                                row[offset + 2] = bgR
                            }
                            row[offset + 3] = 255
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

                let pts = CMTime(value: CMTimeValue(videoIndex), timescale: CMTimeScale(fps))
                guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                    throw GeneratorError.appendFailed(writer.error?.localizedDescription ?? "append returned false")
                }
                videoIndex += 1
                if videoIndex == totalFrames {
                    input.markAsFinished()
                }
                didAppend = true
            }

            if let audioInput, audioIndex < totalFrames && audioInput.isReadyForMoreMediaData {
                let sampleOffset = audioIndex * samplesPerFrame
                let audioPTS = CMTime(value: CMTimeValue(sampleOffset), timescale: CMTimeScale(audioSampleRate))
                guard let audioSample = makeLowAmplitudeAudioSampleBuffer(
                    sampleRate: audioSampleRate,
                    sampleCount: samplesPerFrame,
                    presentationTime: audioPTS,
                    phaseOffset: sampleOffset
                ) else {
                    throw GeneratorError.appendFailed("Failed to allocate PCM audio CMSampleBuffer")
                }
                guard audioInput.append(audioSample) else {
                    throw GeneratorError.appendFailed(writer.error?.localizedDescription ?? "audio append returned false")
                }
                audioIndex += 1
                if audioIndex == totalFrames {
                    audioInput.markAsFinished()
                }
                didAppend = true
            }

            if !didAppend {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        if videoIndex < totalFrames {
            input.markAsFinished()
        }
        if let audioInput, audioIndex < totalFrames {
            audioInput.markAsFinished()
        }
        await writer.finishWriting()

        guard writer.status == .completed else {
            throw GeneratorError.finishFailed(writer.error?.localizedDescription ?? "status=\(writer.status.rawValue)")
        }

        return try Data(contentsOf: outputURL)
    }

    private nonisolated static func makeLowAmplitudeAudioSampleBuffer(
        sampleRate: Double,
        sampleCount: Int,
        presentationTime: CMTime,
        phaseOffset: Int
    ) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else {
            return nil
        }

        let byteCount = sampleCount * 2
        var pcm = [Int16](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let t = Double(phaseOffset + i) / sampleRate
            pcm[i] = Int16((sin(2.0 * Double.pi * 440.0 * t) * 32.0).rounded())
        }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else {
            return nil
        }

        let copyStatus = pcm.withUnsafeBytes { rawBuf in
            CMBlockBufferReplaceDataBytes(
                with: rawBuf.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: sampleCount,
            presentationTimeStamp: presentationTime,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else { return nil }
        return sampleBuffer
    }
}

private struct Phase62PixelMetrics: Sendable {
    let meanLuminance: Double
    let nonBlackFraction: Double
    let frameDelta: Double
}

private struct Phase62VideoDiagnostics: Sendable {
    let paused: Bool
    let muted: Bool
    let currentTime: Double
    let duration: Double
    let rect: CGRect
    let hasFloatingStyle: Bool
    let floatingAttr: Bool
    let hasActiveClass: Bool
}

private struct Phase62AuthCheckResult: Sendable, Equatable {
    let cookieToken: String
    let localStorageToken: String
    let indexedDBToken: String
}

private struct Phase62ControlValues: Sendable, Equatable {
    let text: String
    let textarea: String
    let select: String
    let contenteditable: String
    let fileCount: Int
}

@MainActor
@Observable
private final class Phase62ShellHostState {
    var isCommandPalettePresented: Bool = false
    var commandPaletteOpensInNewTab: Bool = false
    var isSettingsPresented: Bool = false
    var isDownloadsPresented: Bool = false
    var isBookmarksPresented: Bool = false
    var isMusicPresented: Bool = false
    var addressFocusRequestID: UUID = UUID()
}

@MainActor
private struct Phase62ShellTestHostView: View {
    let engine: BrowserEngine
    let musicController: MusicController
    @Bindable var hostState: Phase62ShellHostState

    var body: some View {
        BrowserShellView(
            engine: engine,
            isCommandPalettePresented: $hostState.isCommandPalettePresented,
            commandPaletteOpensInNewTab: $hostState.commandPaletteOpensInNewTab,
            isSettingsPresented: $hostState.isSettingsPresented,
            isDownloadsPresented: $hostState.isDownloadsPresented,
            isBookmarksPresented: $hostState.isBookmarksPresented,
            musicController: musicController,
            isMusicPresented: $hostState.isMusicPresented,
            addressFocusRequestID: hostState.addressFocusRequestID
        ) {
            EmptyView()
        }
    }
}

@MainActor
final class Phase62HardeningAndSoakIntegrationTests: XCTestCase {
    private static let sharedDisposableSpaces: [BrowserSpace] = BrowserSpace.makeMultiSpaceDisposableTestSeeds()
    private static let sharedDisposableSpaceIDs: Set<UUID> = Set(sharedDisposableSpaces.map(\.id))
    private static var cachedVideoOnlyMP4: Data?
    private static var cachedBrightAVMP4: Data?
    private static var cachedDarkMovingMP4: Data?

    private var fixtures: FixtureEnvironment!
    private var testWindow: NSWindow?
    private var shellHostingView: NSHostingView<Phase62ShellTestHostView>?
    private var shellHostState: Phase62ShellHostState?
    private var activeEngines: [BrowserEngine] = []
    private var trackedMusicControllers: [MusicController] = []
    private var trackedDatabases: [BrowserDatabase] = []
    private var disposableSpaceIDs: [UUID] = []
    private var trackedNonSharedStoreIDs: Set<UUID> = []
    private var temporaryDirectories: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        fixtures = try await FixtureEnvironment.resolve()
        try await fixtures.resetAll()

        if Self.cachedVideoOnlyMP4 == nil {
            Self.cachedVideoOnlyMP4 = try await Phase62SyntheticVideoGenerator.generateMovingH264MP4(
                width: 320,
                height: 180,
                palette: .brightMoving,
                durationSeconds: 6,
                fps: 12,
                includeAudioTrack: false
            )
        }
        if Self.cachedBrightAVMP4 == nil {
            Self.cachedBrightAVMP4 = try await Phase62SyntheticVideoGenerator.generateMovingH264MP4(
                width: 320,
                height: 180,
                palette: .brightMoving,
                durationSeconds: 6,
                fps: 12,
                includeAudioTrack: true
            )
        }
        if Self.cachedDarkMovingMP4 == nil {
            Self.cachedDarkMovingMP4 = try await Phase62SyntheticVideoGenerator.generateMovingH264MP4(
                width: 320,
                height: 180,
                palette: .darkMoving,
                durationSeconds: 6,
                fps: 12,
                includeAudioTrack: false
            )
        }

        let videoOnlyData = try XCTUnwrap(Self.cachedVideoOnlyMP4)
        let brightAVData = try XCTUnwrap(Self.cachedBrightAVMP4)
        let darkData = try XCTUnwrap(Self.cachedDarkMovingMP4)
        // Standard moving-16x9.mp4 uses realistic H.264+AAC matching real YouTube A/V media (A139),
        // while video-only-16x9.mp4 stays strictly video-only (no AAC track) for A147 complement coverage.
        try await registerSyntheticMedia(named: "moving-16x9.mp4", data: brightAVData, on: fixtures.originA)
        try await registerSyntheticMedia(named: "video-only-16x9.mp4", data: videoOnlyData, on: fixtures.originA)
        try await registerSyntheticMedia(named: "av-moving-16x9.mp4", data: brightAVData, on: fixtures.originA)
        try await registerSyntheticMedia(named: "av-moving-16x9.mp4", data: brightAVData, on: fixtures.originB)
        try await registerSyntheticMedia(named: "dark-moving-16x9.mp4", data: darkData, on: fixtures.originA)

        activeEngines = []
        trackedMusicControllers = []
        trackedDatabases = []
        disposableSpaceIDs = []
        trackedNonSharedStoreIDs = []
        temporaryDirectories = []
    }

    override func tearDown() async throws {
        // Strict A67 7-step teardown discipline (0 SQLite vnode warnings, 0 leaked WebViews).
        if let window = testWindow {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .cancel)
            }
            window.makeFirstResponder(nil)
            window.contentView = nil
            window.close()
        }
        shellHostingView = nil
        shellHostState = nil
        testWindow = nil

        for music in trackedMusicControllers {
            music.shutdown()
        }
        trackedMusicControllers.removeAll()

        // Clear website data ONLY for tracked persistent stores actually instantiated;
        // remove ONLY non-shared tracked store IDs so shared class-level UUIDs are reused cleanly.
        var nonSharedTrackedStoreIDs = trackedNonSharedStoreIDs
        trackedNonSharedStoreIDs.removeAll()
        for engine in activeEngines {
            engine.onActiveBrowsingIdentityChanged = nil
            engine.onWebMediaSnapshot = nil
            engine.onWebMediaCleared = nil
            let trackedIDs = engine.registry.trackedPersistentStoreIdentifiers
            for spaceID in trackedIDs {
                await engine.clearWebsiteData(for: .space(spaceID))
                if !Self.sharedDisposableSpaceIDs.contains(spaceID) {
                    nonSharedTrackedStoreIDs.insert(spaceID)
                }
            }
            _ = await engine.prepareForTermination(timeoutSeconds: 5.0)
            _ = await engine.closeStorageForTermination(timeoutSeconds: 5.0)
        }
        activeEngines.removeAll()

        for db in trackedDatabases {
            try? await db.closeStorage()
        }
        trackedDatabases.removeAll()

        for storeID in nonSharedTrackedStoreIDs where !BrowserSpace.productionSeedIDs.contains(storeID) {
            try? await WKWebsiteDataStore.remove(forIdentifier: storeID)
        }
        disposableSpaceIDs.removeAll()

        await drainMainRunLoop(milliseconds: 120)

        for dir in temporaryDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        temporaryDirectories.removeAll()

        try await super.tearDown()
    }

    // MARK: - Test 1: A119 Controlled Presentation Matrix (100 Float/Return, 50 Switches, 25 FS, 25 PiP)

    private struct A119MatrixRunResult {
        let videoTabID: UUID
        let ordinaryTabIDs: [UUID]
        let weakVideoRef: Phase62WeakRef<WKWebView>
        let ordinaryWeakRefs: [Phase62WeakRef<WKWebView>]
        let fsEntered: Int
        let pipEntered: Int
    }

    func testA119ControlledPresentationMatrixHundredFloatFiftySwitchesTwentyFiveFullscreenAndPiP() throws {
        try runWithPooledMainRunLoop {
            try await self.runA119ControlledPresentationMatrixBody()
        }
    }

    private func runA119ControlledPresentationMatrixBody() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)
        engine.videoDiagnosticsEnabled = true

        // Execute setup and matrix inside a child async helper so ZERO strong WKWebView locals exist
        // on this outer async Task stack during the cooldown deallocation check (Debug -Onone hygiene).
        let result = try await runA119PresentationMatrixBody(
            engine: engine,
            host: host,
            window: window,
            spaceID: spaceID
        )

        // Clean teardown & zero-leak check while host window remains mounted.
        autoreleasepool {
            for tabID in result.ordinaryTabIDs {
                engine.closeTab(id: tabID)
            }
            engine.closeTab(id: result.videoTabID)
        }
        await pumpAndDrainRelease(in: host, window: window)
        XCTAssertEqual(engine.registry.liveWebViewCount, 0)
        let deallocDeadline = Date().addingTimeInterval(6.0)
        while Date() < deallocDeadline {
            await self.pumpAndDrainRelease(in: host, window: window)
            if result.weakVideoRef.value == nil && result.ordinaryWeakRefs.allSatisfy({ $0.value == nil }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let retainedOrdinaryIndices = result.ordinaryWeakRefs.enumerated().compactMap { idx, ref in
            ref.value != nil ? idx : nil
        }
        if result.weakVideoRef.value != nil || !retainedOrdinaryIndices.isEmpty {
            let videoRetainCount: Int = autoreleasepool {
                result.weakVideoRef.value.map { Int(CFGetRetainCount($0)) } ?? 0
            }
            let diagSummary: String = autoreleasepool {
                let v = result.weakVideoRef.value
                return "[A119DeallocDiag] weakVideoRetained=\(v != nil) videoRetainCount=\(videoRetainCount) retainedOrdinaryIndices=\(retainedOrdinaryIndices) videoSuperview=\(String(describing: v?.superview)) videoWindow=\(String(describing: v?.window)) videoFSState=\(v?.fullscreenState.rawValue ?? -1) activeWV=\(engine.activeWebView != nil) floatingWV=\(engine.floatingVideoWebView != nil) bgPiPWV=\(engine.backgroundSystemPiPWebView != nil) liveCount=\(engine.registry.liveWebViewCount)"
            }
            print(diagSummary)
            fflush(stdout)
        } else {
            print("[A119DeallocDiag] allDeallocated=true fsEntered=\(result.fsEntered) pipEntered=\(result.pipEntered)")
            fflush(stdout)
        }
        XCTAssertNil(
            result.weakVideoRef.value,
            "A119 video WKWebView leaked after closing all tabs (fsEntered=\(result.fsEntered))"
        )
        XCTAssertTrue(
            retainedOrdinaryIndices.isEmpty,
            "A119 ordinary WKWebViews leaked at indices \(retainedOrdinaryIndices)"
        )
    }

    private func runA119PresentationMatrixBody(
        engine: BrowserEngine,
        host: NSHostingView<Phase62ShellTestHostView>,
        window: NSWindow,
        spaceID: UUID
    ) async throws -> A119MatrixRunResult {
        let videoTabID = engine.activeTabID
        _ = autoreleasepool {
            engine.navigate(input: fixtures.originA.url(for: "/phase61/youtube-realistic").absoluteString)
        }
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let weakVideoRef = try captureWeakActiveWebView(from: engine)
        let stage = try XCTUnwrap(findWebViewStage(in: host), "Expected persistent WebViewStageNSView")
        autoreleasepool {
            XCTAssertTrue(weakVideoRef.value?.superview === stage)
        }

        if let wv = weakVideoRef.value {
            try await startPrimaryVideoAndWaitForCandidate(tabID: videoTabID, webView: wv, engine: engine)
        }

        // Open 3 ordinary resident loopback tabs.
        var ordinaryTabIDs: [UUID] = []
        var ordinaryWeakRefs: [Phase62WeakRef<WKWebView>] = []
        let paths = ["/page-a?m=1", "/page-b?m=2", "/find-page?m=3"]
        let expected = ["/page-a", "/page-b", "/find-page"]
        for i in 0..<paths.count {
            let tab = autoreleasepool {
                engine.openNewTab(in: .space(spaceID), url: fixtures.originA.url(for: paths[i]), activate: true)
            }
            await pumpShellLayout(in: host, window: window)
            try await waitForNavigation(on: engine, expectedPercentEncodedPath: expected[i])
            let weakWV = try captureWeakActiveWebView(from: engine)
            ordinaryTabIDs.append(tab.id)
            ordinaryWeakRefs.append(weakWV)
        }

        autoreleasepool {
            engine.selectTab(id: videoTabID)
        }
        await pumpShellLayout(in: host, window: window)

        var blackFrames = 0
        var frozenFrames = 0
        print("[A119Env] lowPowerMode=\(ProcessInfo.processInfo.isLowPowerModeEnabled) thermalState=\(ProcessInfo.processInfo.thermalState.rawValue)")

        func sampleAndLogMotion(
            phase: String,
            cycle: Int,
            webView: WKWebView,
            rect: CGRect?,
            intervalMs: Int
        ) async throws {
            let s1 = try await fetchExtendedMediaSample(in: webView)
            let metrics = try await captureMovingVideoMetrics(in: webView, rect: rect, intervalMs: intervalMs)
            let s2 = try await fetchExtendedMediaSample(in: webView)
            let isBlack = metrics.nonBlackFraction <= 0.5
            let isFrozen = metrics.frameDelta <= 0.015
            if isBlack { blackFrames += 1 }
            if isFrozen { frozenFrames += 1 }
            if isBlack || isFrozen {
                let followUp = try await captureMovingVideoMetrics(in: webView, rect: rect, intervalMs: 400)
                let s3 = try await fetchExtendedMediaSample(in: webView)
                print(
                    String(
                        format: "[A119MotionDiag] phase=%@ cycle=%d intervalMs=%d t1=%.3f t2=%.3f t3=%.3f paused=%@/%@ readyState=%d/%d frames=%d->%d->%d frameDelta=%.4f nonBlack=%.4f meanLum=%.4f followUp400msDelta=%.4f followUp400msNonBlack=%.4f rect=%@",
                        phase,
                        cycle,
                        intervalMs,
                        s1.currentTime,
                        s2.currentTime,
                        s3.currentTime,
                        s1.paused ? "1" : "0",
                        s2.paused ? "1" : "0",
                        s1.readyState,
                        s2.readyState,
                        s1.totalVideoFrames,
                        s2.totalVideoFrames,
                        s3.totalVideoFrames,
                        metrics.frameDelta,
                        metrics.nonBlackFraction,
                        metrics.meanLuminance,
                        followUp.frameDelta,
                        followUp.nonBlackFraction,
                        String(describing: rect)
                    )
                )
            }
        }

        // 1. 100 complete float/return cycles with sampled moving-pixel checkpoints every 25 cycles.
        for cycle in 1...100 {
            let activeVideo = try XCTUnwrap(weakVideoRef.value)
            let targetTab = ordinaryTabIDs[cycle % ordinaryTabIDs.count]

            autoreleasepool {
                engine.selectTab(id: targetTab)
            }
            await pumpShellLayout(in: host, window: window, settleMs: 10)
            autoreleasepool {
                XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, videoTabID, "Cycle \(cycle): expected floating video")
                XCTAssertTrue(engine.floatingVideoWebView === activeVideo)
                XCTAssertTrue(activeVideo.superview === stage)
            }

            if cycle % 25 == 0 {
                try await sampleAndLogMotion(phase: "float", cycle: cycle, webView: activeVideo, rect: nil, intervalMs: 300)
            }

            autoreleasepool {
                engine.returnToFloatingVideoSourceTab()
            }
            await pumpShellLayout(in: host, window: window, settleMs: 10)
            autoreleasepool {
                XCTAssertNil(engine.floatingVideoSession, "Cycle \(cycle): expected floating dismissed on return")
                XCTAssertEqual(engine.activeTabID, videoTabID)
                XCTAssertTrue(engine.activeWebView === activeVideo)
                XCTAssertTrue(activeVideo.superview === stage)
                XCTAssertEqual(engine.registry.loadCount(for: videoTabID), 1)
            }

            if cycle % 25 == 0 {
                let diag = try await fetchVideoDiagnostics(in: activeVideo)
                let rect = clampedSnapshotRect(diag.rect, inside: activeVideo.bounds)
                try await sampleAndLogMotion(phase: "return", cycle: cycle, webView: activeVideo, rect: rect, intervalMs: 300)
            }
        }

        // 2. 50 rapid resident tab switches across all 4 tabs.
        if let activeVideo = weakVideoRef.value {
            let preSwitchDiag = try await fetchVideoDiagnostics(in: activeVideo)
            XCTAssertFalse(preSwitchDiag.paused, "A119: Video must still be actively playing entering 50-rapid-switch loop")
        }
        let allResidentIDs = [videoTabID] + ordinaryTabIDs
        for step in 0..<50 {
            autoreleasepool {
                let activeVideo = weakVideoRef.value
                engine.selectTab(id: allResidentIDs[step % allResidentIDs.count])
                host.needsLayout = true
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(activeVideo?.superview === stage, "Rapid switch \(step): video WKWebView detached from stage")
                XCTAssertEqual(engine.registry.loadCount(for: videoTabID), 1)
            }
        }
        autoreleasepool {
            engine.selectTab(id: videoTabID)
        }
        await pumpShellLayout(in: host, window: window)

        // 3. 25 real element fullscreen enter/exit attempts from floating mode (A147: zero false-pass masking).
        // Attempt genuine foreground activation; poll up to 0.5s so macOS finishes activating before attempt #1.
        autoreleasepool {
            NSApp.activate(ignoringOtherApps: true)
            window.setFrameOrigin(NSPoint(x: 40, y: 40))
            window.makeKeyAndOrderFront(nil)
        }
        let activateDeadline = Date().addingTimeInterval(0.5)
        while Date() < activateDeadline {
            await pumpShellLayout(in: host, window: window, settleMs: 25)
            if NSApp.isActive {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        if NSApp.isActive {
            await pumpShellLayout(in: host, window: window, settleMs: 40)
        }
        defer {
            autoreleasepool {
                window.setFrameOrigin(NSPoint(x: -2400, y: -2400))
                window.orderBack(nil)
            }
        }

        let hostIsInteractiveForeground = NSApp.isActive
        let fsHostMode = hostIsInteractiveForeground ? "interactive_foreground" : "backgrounded_fullscreen_blocked"
        var fsAttempted = 0
        var fsEntered = 0
        var fsVisiblyVerified = 0
        var fsExited = 0
        var fsRestored = 0
        var fsBlockedBackground = 0

        for attempt in 1...25 {
            fsAttempted += 1
            let activeVideo = try XCTUnwrap(weakVideoRef.value)
            let preDiag = try await fetchVideoDiagnostics(in: activeVideo)
            if preDiag.paused {
                try await startPrimaryVideoAndWaitForCandidate(tabID: videoTabID, webView: activeVideo, engine: engine)
            }

            autoreleasepool {
                engine.selectTab(id: ordinaryTabIDs[0])
            }
            await pumpShellLayout(in: host, window: window, settleMs: 15)
            XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, videoTabID, "FS attempt \(attempt): expected floating")

            autoreleasepool {
                engine.requestFloatingVideoFullscreen()
            }
            // Bounded poll (up to 1.8s) for async exitFloating -> enterFullscreen transition (60 Hz LPM safe).
            let fsDeadline = Date().addingTimeInterval(1.8)
            while Date() < fsDeadline {
                await pumpShellLayout(in: host, window: window, settleMs: 20)
                if activeVideo.fullscreenState != .notInFullscreen {
                    break
                }
                if !engine.videoPresentationMode.isTransitioning && engine.floatingVideoStatusNotice != nil {
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }

            if activeVideo.fullscreenState != .notInFullscreen {
                fsEntered += 1
                let fsDiag = try await fetchVideoDiagnostics(in: activeVideo)
                if !fsDiag.paused && fsDiag.rect.width >= 100 && fsDiag.rect.height >= 100 {
                    fsVisiblyVerified += 1
                }
                if attempt <= 2 {
                    print("[A119FullscreenDiag] attempt=\(attempt) entered state=\(activeVideo.fullscreenState.rawValue) mode=\(engine.videoPresentationMode)")
                }
                _ = await engine.sendMediaCommandAsync(.exitFullscreen, to: videoTabID)
                await activeVideo.closeAllMediaPresentations()
                try await waitUntilAsync(timeout: 5.0, description: "FS attempt \(attempt) exits cleanly") {
                    await self.pumpShellLayout(in: host, window: window, settleMs: 15)
                    return activeVideo.fullscreenState == .notInFullscreen && activeVideo.window === window
                }
                fsExited += 1
                autoreleasepool {
                    if engine.floatingVideoSession != nil {
                        engine.returnToFloatingVideoSourceTab()
                    } else {
                        engine.selectTab(id: videoTabID)
                    }
                }
                await pumpShellLayout(in: host, window: window, settleMs: 15)
                if activeVideo.superview === stage && engine.activeTabID == videoTabID && engine.floatingVideoSession == nil {
                    fsRestored += 1
                }
            } else {
                let visState = (try? await evaluateOptionalString("document.visibilityState", in: activeVideo)) ?? "unknown"
                if !NSApp.isActive || visState == "hidden" {
                    fsBlockedBackground += 1
                }
                if attempt == 1 {
                    let tailEvents = engine.videoDiagnosticEvents.suffix(3).map { "\($0.kind):\($0.detail)" }.joined(separator: ",")
                    print(
                        "[A119FullscreenDiag] attempt=\(attempt) fsHostMode=\(fsHostMode) blocked state=\(activeVideo.fullscreenState.rawValue) visibility=\(visState) hasScreen=\(window.screen != nil) appActive=\(NSApp.isActive) keyWin=\(window.isKeyWindow) mode=\(engine.videoPresentationMode) notice=\(engine.floatingVideoStatusNotice ?? "nil") events=[\(tailEvents)]"
                    )
                }
                XCTAssertTrue(activeVideo.window === window, "FS attempt \(attempt): must stay attached to host window")
                XCTAssertNotNil(activeVideo.superview)
                autoreleasepool {
                    if engine.floatingVideoSession != nil {
                        engine.returnToFloatingVideoSourceTab()
                    } else {
                        engine.selectTab(id: videoTabID)
                    }
                }
                await pumpShellLayout(in: host, window: window, settleMs: 10)
            }
            XCTAssertEqual(engine.registry.loadCount(for: videoTabID), 1)
        }

        // Restore host window off-screen immediately after Section 3 finishes.
        autoreleasepool {
            window.setFrameOrigin(NSPoint(x: -2400, y: -2400))
            window.orderBack(nil)
        }
        await pumpShellLayout(in: host, window: window, settleMs: 30)

        // 4. 25 System PiP transition attempts from floating mode (A147: strictly require 25/25 enter & restore).
        var pipAttempted = 0
        var pipEntered = 0
        var pipExited = 0
        var pipRestored = 0
        var pipUnsupportedOrGated = 0
        for attempt in 1...25 {
            pipAttempted += 1
            let activeVideo = try XCTUnwrap(weakVideoRef.value)
            let preDiag = try await fetchVideoDiagnostics(in: activeVideo)
            if preDiag.paused {
                try await startPrimaryVideoAndWaitForCandidate(tabID: videoTabID, webView: activeVideo, engine: engine)
            }

            autoreleasepool {
                engine.selectTab(id: ordinaryTabIDs[0])
            }
            await pumpShellLayout(in: host, window: window, settleMs: 15)
            XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, videoTabID, "PiP attempt \(attempt): expected floating")

            autoreleasepool {
                engine.requestFloatingVideoSystemPiP()
            }
            await pumpShellLayout(in: host, window: window, settleMs: 35)

            if engine.videoPresentationMode.isSystemPiPActiveOrTransitioning || engine.backgroundSystemPiPWebView === activeVideo {
                pipEntered += 1
                _ = await engine.sendMediaCommandAsync(.exitSystemPiP, to: videoTabID)
                await activeVideo.closeAllMediaPresentations()
                pipExited += 1
                autoreleasepool {
                    engine.selectTab(id: videoTabID)
                }
                await pumpShellLayout(in: host, window: window, settleMs: 20)
                if activeVideo.superview === stage && engine.activeTabID == videoTabID && engine.backgroundSystemPiPWebView == nil {
                    pipRestored += 1
                }
            } else {
                pipUnsupportedOrGated += 1
                XCTAssertTrue(activeVideo.window === window)
                XCTAssertTrue(activeVideo.superview === stage)
                autoreleasepool {
                    engine.returnToFloatingVideoSourceTab()
                }
                await pumpShellLayout(in: host, window: window, settleMs: 10)
            }
            XCTAssertEqual(engine.registry.loadCount(for: videoTabID), 1)
        }

        // Final live moving-pixel check after entire matrix (both floating AND returned regions).
        if let activeVideo = weakVideoRef.value {
            let finalDiag = try await fetchVideoDiagnostics(in: activeVideo)
            if finalDiag.paused {
                try await startPrimaryVideoAndWaitForCandidate(tabID: videoTabID, webView: activeVideo, engine: engine)
            }
            autoreleasepool {
                engine.selectTab(id: ordinaryTabIDs[0])
            }
            await pumpShellLayout(in: host, window: window, settleMs: 15)
            XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, videoTabID)
            try await sampleAndLogMotion(phase: "final-float", cycle: 0, webView: activeVideo, rect: nil, intervalMs: 300)

            autoreleasepool {
                engine.returnToFloatingVideoSourceTab()
            }
            await pumpShellLayout(in: host, window: window, settleMs: 15)
            let updatedDiag = try await fetchVideoDiagnostics(in: activeVideo)
            let finalRect = clampedSnapshotRect(updatedDiag.rect, inside: activeVideo.bounds)
            try await sampleAndLogMotion(phase: "final-return", cycle: 0, webView: activeVideo, rect: finalRect, intervalMs: 300)
        }

        let reloads = max(0, engine.registry.loadCount(for: videoTabID) - 1)
        print(
            "[Phase62PresentationMatrix] floatReturn=100 rapidSwitches=50 fsHostMode=\(fsHostMode) fsAttempted=\(fsAttempted) fsEntered=\(fsEntered) fsVisiblyVerified=\(fsVisiblyVerified) fsExited=\(fsExited) fsRestored=\(fsRestored) fsBlockedBackground=\(fsBlockedBackground) pipAttempted=\(pipAttempted) pipEntered=\(pipEntered) pipExited=\(pipExited) pipRestored=\(pipRestored) pipUnsupportedOrGated=\(pipUnsupportedOrGated) reloads=\(reloads) blackFrames=\(blackFrames) frozenFrames=\(frozenFrames)"
        )
        fflush(stdout)

        XCTAssertEqual(reloads, 0)
        XCTAssertEqual(blackFrames, 0)
        XCTAssertEqual(frozenFrames, 0)
        XCTAssertEqual(fsAttempted, 25)
        if hostIsInteractiveForeground {
            XCTAssertEqual(fsEntered, 25, "A147: Interactive foreground host must enter fullscreen on all 25 attempts")
            XCTAssertEqual(fsExited, 25, "A147: Interactive foreground host must exit fullscreen on all 25 attempts")
            XCTAssertEqual(fsRestored, 25, "A147: Interactive foreground host must restore tab after all 25 fullscreen cycles")
            XCTAssertEqual(fsBlockedBackground, 0)
        } else {
            // Transparent non-interactive host reporting: NEVER conflate background-blocked attempts with entered fullscreen.
            print(
                "[Phase62PresentationMatrixHost] fsHostMode=backgrounded_fullscreen_blocked fsAttempted=\(fsAttempted) fsEntered=\(fsEntered) fsExited=\(fsExited) fsRestored=\(fsRestored) fsBlockedBackground=\(fsBlockedBackground)"
            )
            fflush(stdout)
            XCTAssertEqual(fsExited, fsEntered, "Every fullscreen entry must cleanly exit")
            XCTAssertEqual(fsRestored, fsEntered, "Every fullscreen exit must cleanly restore source tab")
            if fsEntered < fsAttempted {
                XCTAssertGreaterThan(fsBlockedBackground, 0, "Expected backgrounded runner fullscreen block to be explicitly counted")
            }
        }
        XCTAssertEqual(pipAttempted, 25)
        XCTAssertEqual(pipEntered, 25, "A147: System PiP must enter on all 25 attempts without silent unsupported/gated masking")
        XCTAssertEqual(pipExited, 25)
        XCTAssertEqual(pipRestored, 25)
        XCTAssertEqual(pipUnsupportedOrGated, 0, "A147: pipUnsupportedOrGated must be 0")

        return A119MatrixRunResult(
            videoTabID: videoTabID,
            ordinaryTabIDs: ordinaryTabIDs,
            weakVideoRef: weakVideoRef,
            ordinaryWeakRefs: ordinaryWeakRefs,
            fsEntered: fsEntered,
            pipEntered: pipEntered
        )
    }

    private func captureWeakActiveWebView(from engine: BrowserEngine) throws -> Phase62WeakRef<WKWebView> {
        try autoreleasepool {
            let webView = try XCTUnwrap(engine.activeWebView, "Expected live active WKWebView")
            return Phase62WeakRef(webView)
        }
    }

    // MARK: - Test 2: A120 Truthful Recovery & Dark-Moving vs Black/Frozen Negative Controls

    func testA120TruthfulRecoveryAndDarkMovingSceneVsBlackAndFrozenNegativeControls() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        var settings = BrowserSettings.default
        settings.floatingVideo.websiteScope = .allSupported
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID, settings: settings)

        // 1. Legitimately naturally dark-but-moving H.264 scene: low brightness YET real inter-frame motion!
        let darkTabID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase62/dark-moving-video").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/dark-moving-video")

        let darkWebView = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: darkTabID, webView: darkWebView, engine: engine)

        let darkDiag = try await fetchVideoDiagnostics(in: darkWebView)
        let darkRect = clampedSnapshotRect(darkDiag.rect, inside: darkWebView.bounds)
        let darkMovingMetrics = try await captureMovingVideoMetrics(in: darkWebView, rect: darkRect, intervalMs: 350)
        XCTAssertLessThan(
            darkMovingMetrics.meanLuminance,
            0.30,
            "Dark-moving fixture should genuinely be a low-luminance dark scene (observed \(darkMovingMetrics.meanLuminance))"
        )
        XCTAssertGreaterThan(
            darkMovingMetrics.frameDelta,
            0.01,
            "A120: Motion verifier must ACCEPT legitimately dark-but-moving scenes (frameDelta=\(darkMovingMetrics.frameDelta))"
        )

        // Black occluder over dark scene while time advances -> BOTH luminance & motion collapse to ~0!
        _ = try await darkWebView.evaluateJavaScript("window.setBlackOccluder(true)")
        await pumpShellLayout(in: host, window: window)
        let tBeforeBlack = (try await fetchVideoDiagnostics(in: darkWebView)).currentTime
        let occludedMetrics = try await captureMovingVideoMetrics(in: darkWebView, rect: darkRect, intervalMs: 350)
        let tAfterBlack = (try await fetchVideoDiagnostics(in: darkWebView)).currentTime
        XCTAssertGreaterThan(tAfterBlack, tBeforeBlack, "Playback time keeps advancing behind black occluder")
        XCTAssertLessThan(occludedMetrics.meanLuminance, 0.05)
        XCTAssertLessThan(occludedMetrics.frameDelta, 0.003, "A120: Black output must be rejected by motion verifier")
        _ = try await darkWebView.evaluateJavaScript("window.setBlackOccluder(false)")

        // 2. Bright-chrome frozen frame negative control vs bright moving video + truthful recovery.
        let brightTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase61/youtube-realistic"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let brightWebView = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: brightTab.id, webView: brightWebView, engine: engine)

        let brightDiag = try await fetchVideoDiagnostics(in: brightWebView)
        let brightRect = clampedSnapshotRect(brightDiag.rect, inside: brightWebView.bounds)
        let brightMoving = try await captureMovingVideoMetrics(in: brightWebView, rect: brightRect, intervalMs: 500)
        XCTAssertGreaterThan(brightMoving.nonBlackFraction, 0.5)
        XCTAssertGreaterThan(brightMoving.frameDelta, 0.015)

        // Pause -> frozen bright frame still has high luminance yet ZERO motion!
        _ = try await brightWebView.evaluateJavaScript("window.pausePrimaryVideo()")
        await drainMainRunLoop(milliseconds: 120)
        let frozenMetrics = try await captureMovingVideoMetrics(in: brightWebView, rect: brightRect, intervalMs: 300)
        XCTAssertGreaterThan(frozenMetrics.nonBlackFraction, 0.5, "Paused bright video still looks bright")
        XCTAssertLessThan(frozenMetrics.frameDelta, 0.005, "A120: Frozen bright frame must be caught by zero frameDelta")

        // Resume & float onto Tab 3 -> strip floating CSS in DOM -> verify recoverVideoPresentationDetailed(for:) restores truthfully!
        try await startPrimaryVideoAndWaitForCandidate(tabID: brightTab.id, webView: brightWebView, engine: engine)
        let tab3 = engine.openNewTab(in: .space(spaceID), url: fixtures.originA.url(for: "/page-a"), activate: true)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")
        XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, brightTab.id)

        // Simulate site DOM reset stripping Sequoia's floating CSS while Sequoia thinks floating is active.
        _ = try await brightWebView.evaluateJavaScript(
            """
            (() => {
              const s = document.getElementById('sequoia-floating-video-style');
              if (s) s.remove();
              document.querySelectorAll('[data-sequoia-floating-target="1"]').forEach(el => el.removeAttribute('data-sequoia-floating-target'));
              document.documentElement.classList.remove('sequoia-floating-active');
              return true;
            })()
            """
        )
        let strippedDiag = try await fetchVideoDiagnostics(in: brightWebView)
        XCTAssertFalse(strippedDiag.hasFloatingStyle)
        XCTAssertFalse(strippedDiag.floatingAttr)

        let recoveryOutcome = await engine.recoverVideoPresentationDetailed(for: brightTab.id)
        await pumpShellLayout(in: host, window: window)

        XCTAssertTrue(recoveryOutcome.succeeded, "A120: Recovery should succeed on healthy live floating video")
        XCTAssertTrue(recoveryOutcome.presentationRestored, "A120: Presentation must be restored truthfully")

        let restoredDiag = try await fetchVideoDiagnostics(in: brightWebView)
        if case .floating = recoveryOutcome.restoredMode {
            XCTAssertTrue(
                restoredDiag.hasFloatingStyle && restoredDiag.floatingAttr,
                "A120: Engine must NEVER claim .floating restored while JS remains inline!"
            )
            let recoveredMotion = try await captureMovingVideoMetrics(in: brightWebView, rect: nil, intervalMs: 500)
            XCTAssertGreaterThan(recoveredMotion.nonBlackFraction, 0.5)
            XCTAssertGreaterThan(recoveredMotion.frameDelta, 0.015)
        } else {
            // If recovery truthfully fell back to inline, floating session must not falsely claim active floating.
            XCTAssertNil(engine.floatingVideoSession)
        }

        // Honest failure on missing/unknown tab ID (never fabricates success).
        let bogusOutcome = await engine.recoverVideoPresentationDetailed(for: UUID())
        XCTAssertFalse(bogusOutcome.succeeded)
        XCTAssertFalse(bogusOutcome.presentationRestored)
        XCTAssertFalse(bogusOutcome.visibleFramesVerified)

        // Honest failure on terminated tab (no false recovery or reload).
        engine.tabStore.updateTab(id: brightTab.id) { $0.isWebContentTerminated = true }
        let terminatedOutcome = await engine.recoverVideoPresentationDetailed(for: brightTab.id)
        XCTAssertFalse(terminatedOutcome.succeeded)
        XCTAssertEqual(terminatedOutcome.healthState, .processTerminated)
        XCTAssertNotNil(engine.floatingVideoStatusNotice)
        _ = tab3
    }

    // MARK: - Test 3: A121 Upload & Active Work Hibernation Protection and Safe Eviction

    func testA121UploadAndActiveWorkHibernationProtectionAndSafeEviction() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)

        // 1. Tab with real selected file + active slow multipart upload.
        let uploadTabID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase62/upload-and-forms").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/upload-and-forms")
        let uploadWebView = try XCTUnwrap(engine.activeWebView)

        let fileSelected = try await uploadWebView.evaluateJavaScript(
            "window.selectSyntheticFile('architecture-spec.txt', 'Sequoia synthetic upload payload')"
        ) as? Bool
        XCTAssertEqual(fileSelected, true, "Synthetic FileList selection via DataTransfer must succeed")
        _ = try await uploadWebView.evaluateJavaScript("window.startSlowUploadFetch(2500)")

        let uploadProbe = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: uploadTabID)
        XCTAssertEqual(
            uploadProbe.hasActiveUploadOrFileSelection,
            true,
            "A121: Media bridge probe must report hasActiveUploadOrFileSelection == true for selected file / active upload"
        )

        // 2. Tab with unsaved textarea form edits.
        let dirtyFormTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase62/upload-and-forms"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/upload-and-forms")
        let dirtyWebView = try XCTUnwrap(engine.activeWebView)
        _ = try await dirtyWebView.evaluateJavaScript("window.editControl('textarea', 'Unsaved A121 draft notes')")
        try await waitUntil(timeout: 5.0, description: "dirty form state reported for A121") {
            engine.dirtyTabIDs(inSpaceID: spaceID).contains(dirtyFormTab.id)
                || engine.tabStore.tab(withID: dirtyFormTab.id)?.hasUnsavedChanges == true
        }

        // 3. Verified-idle clean background tab.
        let idleTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/page-a"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")

        // 4. Active foreground tab.
        let activeTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/page-b"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-b")

        // Check A114/A121: Default threshold is `.off` -> handleSystemMemoryPressureSafely() MUST NOT evict idleTab!
        XCTAssertEqual(engine.settings.tabHibernationThreshold, .off)
        await engine.handleSystemMemoryPressureSafely()
        XCTAssertEqual(engine.tabStore.tab(withID: idleTab.id)?.isHibernated, false, "Threshold .off must keep idle tab alive")
        XCTAssertNotNil(engine.registry.existingWebView(for: idleTab.id))

        // Check A121 with hibernation explicitly enabled (.fifteenMinutes):
        // uploadTab, dirtyFormTab, and activeTab remain PROTECTED while verified-idle idleTab hibernates cleanly!
        engine.updateTabHibernationThreshold(.fifteenMinutes)
        // Age all background tabs past 15m via future clock sweep + safe memory pressure sweep.
        let futureClock = Date().addingTimeInterval(3600)
        let swept = engine.runSafeTabHibernationSweep(
            now: futureClock,
            autoEvictionEnabled: true,
            verifiedIdleTabs: [idleTab.id]
        )
        await engine.handleSystemMemoryPressureSafely()

        XCTAssertEqual(swept, [idleTab.id], "ONLY verified-idle clean background tab may hibernate")
        XCTAssertEqual(engine.tabStore.tab(withID: idleTab.id)?.isHibernated, true)
        XCTAssertNil(engine.registry.existingWebView(for: idleTab.id))

        XCTAssertEqual(engine.tabStore.tab(withID: uploadTabID)?.isHibernated, false, "A121: File selection / upload tab must NEVER hibernate")
        XCTAssertNotNil(engine.registry.existingWebView(for: uploadTabID))

        XCTAssertEqual(engine.tabStore.tab(withID: dirtyFormTab.id)?.isHibernated, false, "A121: Dirty form tab must NEVER hibernate")
        XCTAssertNotNil(engine.registry.existingWebView(for: dirtyFormTab.id))

        XCTAssertEqual(engine.tabStore.tab(withID: activeTab.id)?.isHibernated, false, "A121: Active tab must NEVER hibernate")
        XCTAssertNotNil(engine.registry.existingWebView(for: activeTab.id))

        // Selecting hibernated idle tab cleanly lazy-restores it.
        engine.selectTab(id: idleTab.id)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")
        XCTAssertFalse(engine.activeTab.isHibernated)
        XCTAssertNotNil(engine.activeWebView)
    }

    // MARK: - Test 4: A122 Unsaved Work Across Controls, Provisional Failure, History vs Site Clear & Space Delete

    func testA122UnsavedWorkAcrossControlsProvisionalFailureHistoryVsSiteClearAndSpaceDelete() async throws {
        let tempRoot = try makeTempDirectory(prefix: "p62-a122-unsaved")
        let dbURL = tempRoot.appendingPathComponent("sequoia.sqlite")
        let db = try makeTrackedDatabase(at: dbURL)

        let spaces = Self.sharedDisposableSpaces
        let spaceAID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceAID, storage: db)
        await engine.persistSessionNow()

        let formTabID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase62/upload-and-forms").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/upload-and-forms")
        let formWebView = try XCTUnwrap(engine.activeWebView)

        let taCanary = "CANARY_A122_TEXTAREA_991"
        let ceCanary = "CANARY_A122_CONTENTEDITABLE_882"
        _ = try await formWebView.evaluateJavaScript("window.editControl('textarea', '\(taCanary)')")
        _ = try await formWebView.evaluateJavaScript("window.editControl('select', 'high')")
        _ = try await formWebView.evaluateJavaScript("window.editControl('contenteditable', '\(ceCanary)')")

        try await waitUntil(timeout: 5.0, description: "A122 rich controls report dirty form state") {
            engine.dirtyTabIDs(inSpaceID: spaceAID).contains(formTabID)
                || engine.tabStore.tab(withID: formTabID)?.hasUnsavedChanges == true
        }

        // 1. Failed provisional navigation (unbound high loopback port -> genuine TCP -1004 refusal)
        //    must NOT wipe dirty state or live DOM!
        let unreachablePort = (fixtures.originA.baseURL.port == 59997) ? 59996 : 59997
        engine.navigate(input: "http://127.0.0.1:\(unreachablePort)/unreachable-provisional-a122")
        try await waitUntil(timeout: 8.0, description: "provisional navigation fails cleanly") {
            !engine.activeTab.isLoading && engine.activeTab.lastError != nil
        }

        XCTAssertTrue(
            engine.dirtyTabIDs(inSpaceID: spaceAID).contains(formTabID)
                || engine.tabStore.tab(withID: formTabID)?.hasUnsavedChanges == true,
            "A122: Failed provisional navigation must NEVER clear unsaved dirty form protection"
        )
        let postFailValues = try await fetchControlValues(in: formWebView)
        XCTAssertEqual(postFailValues.textarea, taCanary)
        XCTAssertEqual(postFailValues.select, "high")
        XCTAssertEqual(postFailValues.contenteditable, ceCanary)

        // 2. History-only clearing must execute immediately WITHOUT prompting and preserve form values.
        let historyClear = await engine.requestClearCurrentSpaceData(
            spaceID: spaceAID,
            scope: DataClearingScope(
                clearHistory: true,
                clearSiteData: false,
                clearDownloads: false,
                clearSavedTabsAndPins: false
            )
        )
        XCTAssertNotNil(historyClear, "A122: History-only clearing should execute without unsaved-work prompt")
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        XCTAssertTrue(
            engine.dirtyTabIDs(inSpaceID: spaceAID).contains(formTabID)
                || engine.tabStore.tab(withID: formTabID)?.hasUnsavedChanges == true
        )

        let postHistoryValues = try await fetchControlValues(in: formWebView)
        XCTAssertEqual(postHistoryValues.textarea, taCanary)
        XCTAssertEqual(postHistoryValues.contenteditable, ceCanary)

        // 3. Site-data clearing MUST prompt (and cancelling preserves form verbatim).
        let siteClearBlocked = await engine.requestClearCurrentSpaceData(
            spaceID: spaceAID,
            scope: DataClearingScope(
                clearHistory: false,
                clearSiteData: true,
                clearDownloads: false,
                clearSavedTabsAndPins: false
            )
        )
        XCTAssertNil(siteClearBlocked, "A122: Site-data clearing must prompt when Space has unsaved form work")
        XCTAssertNotNil(engine.pendingUnsavedWorkPrompt)
        engine.cancelPendingUnsavedWorkAction()
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        let postCancelSiteValues = try await fetchControlValues(in: formWebView)
        XCTAssertEqual(postCancelSiteValues.textarea, taCanary)
        XCTAssertEqual(postCancelSiteValues.contenteditable, ceCanary)

        // 4. Space deletion MUST prompt (and cancelling preserves Space & form verbatim).
        let deleteBlocked = await engine.requestDeleteSpace(id: spaceAID)
        XCTAssertNil(deleteBlocked, "A122: Space deletion must prompt when Space has unsaved form work")
        XCTAssertNotNil(engine.pendingUnsavedWorkPrompt)
        engine.cancelPendingUnsavedWorkAction()
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        XCTAssertTrue(engine.spaces.contains(where: { $0.id == spaceAID }))

        // 5. Privacy invariant: zero form text ever persisted to SQLite!
        await engine.persistSessionNow()
        let sqliteBytes = try Data(contentsOf: dbURL)
        XCTAssertNil(sqliteBytes.range(of: Data(taCanary.utf8)), "A122: Textarea text must NEVER persist to SQLite")
        XCTAssertNil(sqliteBytes.range(of: Data(ceCanary.utf8)), "A122: ContentEditable text must NEVER persist to SQLite")
    }

    // MARK: - Test 5: A124 Persistent Auth Across 3 Restart Cycles, History Clear, Space Isolation & Private Disposal

    func testA124PersistentAuthAcrossThreeRestartCyclesHistoryClearSpaceIsolationAndPrivateDisposal() throws {
        try runWithPooledMainRunLoop {
            try await self.runA124PersistentAuthBody()
        }
    }

    private func runA124PersistentAuthBody() async throws {
        let tempRoot = try makeTempDirectory(prefix: "p62-a124-auth-3-restarts")
        let dbURL = tempRoot.appendingPathComponent("sequoia.sqlite")
        let profileKey = "a124-\(UUID().uuidString.prefix(12))"

        let stableSpaces = BrowserSpace.makeMultiSpaceDisposableTestSeeds()
        let spaceAID = stableSpaces[0].id
        let spaceBID = stableSpaces[1].id
        for sp in stableSpaces where !disposableSpaceIDs.contains(sp.id) {
            disposableSpaceIDs.append(sp.id)
        }

        let persistedToken = "seq_p62_auth_3_restarts_ok"
        var cyclePersistentStoreIDs = Set<UUID>()

        // Helper to launch a fresh Engine + Database + WebViewRegistry cycle against the exact same DB & Space UUIDs.
        func launchCycle() async throws -> (BrowserEngine, BrowserDatabase, NSHostingView<Phase62ShellTestHostView>, NSWindow) {
            let db = try BrowserDatabase(databaseURL: dbURL)
            let runtime = RuntimeEnvironment(mode: .isolatedPersistentProfile(profileKey: profileKey), identity: .expected)
            let tabStore = TabStore(spaces: stableSpaces, activeSpaceID: spaceAID)
            let engine = BrowserEngine(
                runtime: runtime,
                tabStore: tabStore,
                registry: WebViewRegistry(runtime: runtime),
                urlResolver: URLResolver(),
                commandSearch: CommandSearchEngine(),
                storage: db,
                settings: .default
            )
            let music = MusicController(runtime: runtime, commandDispatcher: engine, enableSystemNowPlaying: false)
            music.setAuthorizedBrowsingIdentity(engine.activeTab.identity)
            engine.onActiveBrowsingIdentityChanged = { [weak music] identity in
                music?.setAuthorizedBrowsingIdentity(identity)
            }

            let state = Phase62ShellHostState()
            let host = NSHostingView(rootView: Phase62ShellTestHostView(engine: engine, musicController: music, hostState: state))
            host.frame = NSRect(x: 0, y: 0, width: 1000, height: 680)
            let win = NSWindow(
                contentRect: NSRect(x: -2600, y: -2600, width: 1000, height: 680),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.contentView = host
            win.orderBack(nil)
            win.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()

            trackedMusicControllers.append(music)
            return (engine, db, host, win)
        }

        func shutDownCycle(
            engine: BrowserEngine,
            db: BrowserDatabase,
            host: NSView,
            window: NSWindow
        ) async throws {
            await engine.persistSessionNow()
            let trackedStoreIDs = engine.registry.trackedPersistentStoreIdentifiers
            cyclePersistentStoreIDs.formUnion(trackedStoreIDs)
            trackedNonSharedStoreIDs.formUnion(trackedStoreIDs)
            // Flush persistent WebKit stores (cookies/localStorage/IDB) for Space A before closing WebViews/engine.
            if let concreteRegistry = engine.registry as? WebViewRegistry {
                await concreteRegistry.flushPersistentStoresForTermination()
            }
            _ = await engine.registry.dataStore(for: .space(spaceAID)).httpCookieStore.allCookies()
            try? await Task.sleep(for: .milliseconds(250))
            await pumpAndDrainRelease(in: host, window: window)
            window.makeFirstResponder(nil)
            window.contentView = nil
            window.close()
            engine.onActiveBrowsingIdentityChanged = nil
            engine.onWebMediaSnapshot = nil
            engine.onWebMediaCleared = nil
            _ = await engine.prepareForTermination(timeoutSeconds: 5.0)
            _ = await engine.closeStorageForTermination(timeoutSeconds: 5.0)
            try? await db.closeStorage()
            await drainMainRunLoop(milliseconds: 100)
        }

        // --- Cycle 1: Seed auth in Space A, verify Space B isolation & Private disposal ---
        do {
            let (engine1, db1, host1, win1) = try await launchCycle()
            await engine1.bootstrapStorageAndRestoreSession()

            engine1.navigate(input: fixtures.originA.url(for: "/phase62/auth-session?token=\(persistedToken)").absoluteString)
            await pumpShellLayout(in: host1, window: win1)
            try await waitForNavigation(on: engine1, expectedPercentEncodedPath: "/phase62/auth-session")
            let wvA1 = try XCTUnwrap(engine1.activeWebView)
            try await waitUntilAsync(timeout: 5.0, description: "Cycle 1 auth-session IDB write completes") {
                let ready = try await wvA1.evaluateJavaScript("Boolean(window.__p62AuthReady)") as? Bool
                return ready == true
            }
            // Allow NetworkProcess localStorage/IndexedDB persistence to commit cleanly under full-suite load.
            try? await Task.sleep(for: .milliseconds(150))

            engine1.navigate(input: fixtures.originA.url(for: "/phase62/auth-check").absoluteString)
            await pumpShellLayout(in: host1, window: win1)
            try await waitForNavigation(on: engine1, expectedPercentEncodedPath: "/phase62/auth-check")
            let checkA1 = try await fetchAuthCheck(in: try XCTUnwrap(engine1.activeWebView))
            XCTAssertEqual(checkA1.cookieToken, persistedToken)
            XCTAssertEqual(checkA1.localStorageToken, persistedToken)
            XCTAssertEqual(checkA1.indexedDBToken, persistedToken)

            // Verify Space B sees ZERO auth data from Space A.
            engine1.selectSpace(id: spaceBID)
            engine1.navigate(input: fixtures.originA.url(for: "/phase62/auth-check").absoluteString)
            await pumpShellLayout(in: host1, window: win1)
            try await waitForNavigation(on: engine1, expectedPercentEncodedPath: "/phase62/auth-check")
            let checkB1 = try await fetchAuthCheck(in: try XCTUnwrap(engine1.activeWebView))
            XCTAssertEqual(checkB1, Phase62AuthCheckResult(cookieToken: "", localStorageToken: "", indexedDBToken: ""))

            // Verify Private session sees ZERO Space A auth, can sign in privately, and disposes completely on close.
            _ = engine1.openNewPrivateTab(url: fixtures.originA.url(for: "/phase62/auth-check"))
            await pumpShellLayout(in: host1, window: win1)
            try await waitForNavigation(on: engine1, expectedPercentEncodedPath: "/phase62/auth-check")
            let checkPrivEmpty = try await fetchAuthCheck(in: try XCTUnwrap(engine1.activeWebView))
            XCTAssertEqual(checkPrivEmpty, Phase62AuthCheckResult(cookieToken: "", localStorageToken: "", indexedDBToken: ""))

            engine1.navigate(input: fixtures.originA.url(for: "/phase62/auth-session?token=seq_p62_private_only").absoluteString)
            await pumpShellLayout(in: host1, window: win1)
            try await waitForNavigation(on: engine1, expectedPercentEncodedPath: "/phase62/auth-session")
            let privWV = try XCTUnwrap(engine1.activeWebView)
            try await waitUntilAsync(timeout: 5.0, description: "Private auth write completes") {
                (try await privWV.evaluateJavaScript("Boolean(window.__p62AuthReady)") as? Bool) == true
            }
            engine1.closeActivePrivateSession()

            _ = engine1.openNewPrivateTab(url: fixtures.originA.url(for: "/phase62/auth-check"))
            await pumpShellLayout(in: host1, window: win1)
            try await waitForNavigation(on: engine1, expectedPercentEncodedPath: "/phase62/auth-check")
            let checkPrivFresh = try await fetchAuthCheck(in: try XCTUnwrap(engine1.activeWebView))
            XCTAssertEqual(checkPrivFresh, Phase62AuthCheckResult(cookieToken: "", localStorageToken: "", indexedDBToken: ""))
            engine1.closeActivePrivateSession()

            engine1.selectSpace(id: spaceAID)
            try await shutDownCycle(engine: engine1, db: db1, host: host1, window: win1)
        }

        // --- Cycle 2: Restart #1 + History-Only Clear preserves persistent auth ---
        do {
            let (engine2, db2, host2, win2) = try await launchCycle()
            await engine2.bootstrapStorageAndRestoreSession()
            engine2.selectSpace(id: spaceAID)
            engine2.navigate(input: fixtures.originA.url(for: "/phase62/auth-check").absoluteString)
            await pumpShellLayout(in: host2, window: win2)
            try await waitForNavigation(on: engine2, expectedPercentEncodedPath: "/phase62/auth-check")
            let checkA2 = try await fetchAuthCheck(in: try XCTUnwrap(engine2.activeWebView))
            XCTAssertEqual(checkA2.cookieToken, persistedToken, "A124 Cycle 2: HttpOnly cookie must persist across restart #1")
            XCTAssertEqual(checkA2.localStorageToken, persistedToken, "A124 Cycle 2: localStorage must persist across restart #1")
            XCTAssertEqual(checkA2.indexedDBToken, persistedToken, "A124 Cycle 2: IndexedDB must persist across restart #1")

            _ = await engine2.clearCurrentSpaceData(
                spaceID: spaceAID,
                scope: DataClearingScope(
                    clearHistory: true,
                    clearSiteData: false,
                    clearDownloads: false,
                    clearSavedTabsAndPins: false
                )
            )
            engine2.navigate(input: fixtures.originA.url(for: "/phase62/auth-check?afterHistory=1").absoluteString)
            await pumpShellLayout(in: host2, window: win2)
            try await waitForNavigation(on: engine2, expectedPercentEncodedPath: "/phase62/auth-check")
            let checkAfterHistory = try await fetchAuthCheck(in: try XCTUnwrap(engine2.activeWebView))
            XCTAssertEqual(checkAfterHistory.cookieToken, persistedToken, "History-only clear must preserve cookies")
            XCTAssertEqual(checkAfterHistory.localStorageToken, persistedToken, "History-only clear must preserve localStorage")
            XCTAssertEqual(checkAfterHistory.indexedDBToken, persistedToken, "History-only clear must preserve IndexedDB")

            try await shutDownCycle(engine: engine2, db: db2, host: host2, window: win2)
        }

        // --- Cycle 3: Restart #2 verifies full 3-cycle survival, then Logout & Site-Data Clear wipes cleanly ---
        do {
            let (engine3, db3, host3, win3) = try await launchCycle()
            await engine3.bootstrapStorageAndRestoreSession()
            engine3.selectSpace(id: spaceAID)
            engine3.navigate(input: fixtures.originA.url(for: "/phase62/auth-check?cycle=3").absoluteString)
            await pumpShellLayout(in: host3, window: win3)
            try await waitForNavigation(on: engine3, expectedPercentEncodedPath: "/phase62/auth-check")
            let checkA3 = try await fetchAuthCheck(in: try XCTUnwrap(engine3.activeWebView))
            XCTAssertEqual(checkA3.cookieToken, persistedToken, "A124 Cycle 3: HttpOnly cookie must persist across 3 restart cycles")
            XCTAssertEqual(checkA3.localStorageToken, persistedToken, "A124 Cycle 3: localStorage must persist across 3 restart cycles")
            XCTAssertEqual(checkA3.indexedDBToken, persistedToken, "A124 Cycle 3: IndexedDB must persist across 3 restart cycles")

            // Logout + site-data clear removes cookie, localStorage, and IndexedDB cleanly.
            engine3.navigate(input: fixtures.originA.url(for: "/phase62/auth-logout").absoluteString)
            await pumpShellLayout(in: host3, window: win3)
            try await waitForNavigation(on: engine3, expectedPercentEncodedPath: "/phase62/auth-logout")
            let wvLogout = try XCTUnwrap(engine3.activeWebView)
            try await waitUntilAsync(timeout: 5.0, description: "Logout IDB clear completes") {
                (try await wvLogout.evaluateJavaScript("Boolean(window.__p62LogoutDone)") as? Bool) == true
            }

            _ = await engine3.clearCurrentSpaceData(
                spaceID: spaceAID,
                scope: DataClearingScope(
                    clearHistory: false,
                    clearSiteData: true,
                    clearDownloads: false,
                    clearSavedTabsAndPins: false
                )
            )
            engine3.navigate(input: fixtures.originA.url(for: "/phase62/auth-check?afterLogout=1").absoluteString)
            await pumpShellLayout(in: host3, window: win3)
            try await waitForNavigation(on: engine3, expectedPercentEncodedPath: "/phase62/auth-check")
            let checkCleared = try await fetchAuthCheck(in: try XCTUnwrap(engine3.activeWebView))
            XCTAssertEqual(
                checkCleared,
                Phase62AuthCheckResult(cookieToken: "", localStorageToken: "", indexedDBToken: ""),
                "Logout + site-data removal must clear cookies, localStorage, and IndexedDB"
            )

            try await shutDownCycle(engine: engine3, db: db3, host: host3, window: win3)
        }

        for storeID in cyclePersistentStoreIDs where !BrowserSpace.productionSeedIDs.contains(storeID) {
            try? await WKWebsiteDataStore.remove(forIdentifier: storeID)
            trackedNonSharedStoreIDs.remove(storeID)
        }
    }

    // MARK: - Test 6: A128 Real Two-Origin Loopback JS Alert/Confirm/Prompt Dispatch & Popup Rate Limiting

    func testA128RealTwoOriginLoopbackJavaScriptAlertConfirmAndPromptDispatch() async throws {
        // Use disposable `.isolatedProfile` (`isDisposableProfile == true`, `isRunningTests == false`)
        // so REAL WKUIDelegate -> NSAlert sheet presentation & OnceCompletion lifecycle execute end-to-end!
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(
            spaces: spaces,
            activeSpaceID: spaceID,
            runtime: RuntimeEnvironment(mode: .isolatedProfile(sessionID: UUID()), identity: .expected)
        )

        // 1. Origin A: real window.alert, window.confirm (accept & cancel), window.prompt (input & cancel).
        engine.navigate(input: fixtures.originA.url(for: "/phase62/dialogs").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/dialogs")
        let webViewA = try XCTUnwrap(engine.activeWebView)

        // 1a. alert()
        _ = try await webViewA.evaluateJavaScript("window.scheduleDialog('alert', 'Hello Origin A')")
        let alertSheet = try await waitForAttachedSheet(on: window, description: "Origin A alert sheet")
        window.endSheet(alertSheet, returnCode: .alertFirstButtonReturn)
        try await waitUntilAsync(timeout: 5.0, description: "Origin A alert result written") {
            let res = try await self.evaluateString("window.__dialogResult", in: webViewA)
            return res == "alert:Hello Origin A"
        }

        // 1b. confirm() accept
        _ = try await webViewA.evaluateJavaScript("window.scheduleDialog('confirm', 'Proceed A?')")
        let confirmOkSheet = try await waitForAttachedSheet(on: window, description: "Origin A confirm-ok sheet")
        window.endSheet(confirmOkSheet, returnCode: .alertFirstButtonReturn)
        try await waitUntilAsync(timeout: 5.0, description: "Origin A confirm ok result") {
            let res = try await self.evaluateString("window.__dialogResult", in: webViewA)
            return res == "confirm:ok"
        }

        // 1c. confirm() cancel
        _ = try await webViewA.evaluateJavaScript("window.scheduleDialog('confirm', 'Cancel A?')")
        let confirmCancelSheet = try await waitForAttachedSheet(on: window, description: "Origin A confirm-cancel sheet")
        window.endSheet(confirmCancelSheet, returnCode: .alertSecondButtonReturn)
        try await waitUntilAsync(timeout: 5.0, description: "Origin A confirm cancel result") {
            let res = try await self.evaluateString("window.__dialogResult", in: webViewA)
            return res == "confirm:cancel"
        }

        // 1d. prompt() with default value check + custom input accept
        _ = try await webViewA.evaluateJavaScript("window.scheduleDialog('prompt', 'Enter token A', 'defaultA')")
        let promptOkSheet = try await waitForAttachedSheet(on: window, description: "Origin A prompt-ok sheet")
        let promptFieldA = try XCTUnwrap(findEditableTextField(in: promptOkSheet.contentView), "Prompt sheet must expose editable NSTextField")
        XCTAssertEqual(promptFieldA.stringValue, "defaultA")
        promptFieldA.stringValue = "SequoiaValueA"
        window.endSheet(promptOkSheet, returnCode: .alertFirstButtonReturn)
        try await waitUntilAsync(timeout: 5.0, description: "Origin A prompt input result") {
            let res = try await self.evaluateString("window.__dialogResult", in: webViewA)
            return res == "prompt:SequoiaValueA"
        }

        // 1e. prompt() cancel -> null
        _ = try await webViewA.evaluateJavaScript("window.scheduleDialog('prompt', 'Cancel prompt A', 'defaultA')")
        let promptCancelSheet = try await waitForAttachedSheet(on: window, description: "Origin A prompt-cancel sheet")
        window.endSheet(promptCancelSheet, returnCode: .alertSecondButtonReturn)
        try await waitUntilAsync(timeout: 5.0, description: "Origin A prompt cancel result") {
            let res = try await self.evaluateString("window.__dialogResult", in: webViewA)
            return res == "prompt:cancel"
        }

        // 2. Origin B: real cross-origin confirm & prompt dispatch.
        engine.navigate(input: fixtures.originB.url(for: "/phase62/dialogs").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/dialogs")
        let webViewB = try XCTUnwrap(engine.activeWebView)

        _ = try await webViewB.evaluateJavaScript("window.scheduleDialog('prompt', 'Enter token B', 'defaultB')")
        let promptBSheet = try await waitForAttachedSheet(on: window, description: "Origin B prompt sheet")
        let promptFieldB = try XCTUnwrap(findEditableTextField(in: promptBSheet.contentView))
        XCTAssertEqual(promptFieldB.stringValue, "defaultB")
        promptFieldB.stringValue = "SequoiaValueB"
        window.endSheet(promptBSheet, returnCode: .alertFirstButtonReturn)
        try await waitUntilAsync(timeout: 5.0, description: "Origin B prompt input result") {
            let res = try await self.evaluateString("window.__dialogResult", in: webViewB)
            return res == "prompt:SequoiaValueB"
        }

        // 3. Pending dialog safe once-only cancellation on navigation.
        _ = try await webViewB.evaluateJavaScript("window.scheduleDialog('confirm', 'Pending nav cancel')")
        _ = try await waitForAttachedSheet(on: window, description: "Pending dialog before navigation")
        engine.navigate(input: fixtures.originA.url(for: "/page-a").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitUntil(timeout: 5.0, description: "Sheet dismissed cleanly on navigation") {
            window.attachedSheet == nil
        }
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")

        // 4. Pending dialog safe once-only cancellation on tab close.
        let tab2 = engine.openNewTab(in: .space(spaceID), url: fixtures.originA.url(for: "/phase62/dialogs"), activate: true)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/dialogs")
        let tab2WV = try XCTUnwrap(engine.activeWebView)
        _ = try await tab2WV.evaluateJavaScript("window.scheduleDialog('prompt', 'Pending close cancel', 'x')")
        _ = try await waitForAttachedSheet(on: window, description: "Pending dialog before tab close")
        engine.closeTab(id: tab2.id)
        await pumpShellLayout(in: host, window: window)
        try await waitUntil(timeout: 5.0, description: "Sheet dismissed cleanly on tab close") {
            window.attachedSheet == nil && !engine.tabs.contains(where: { $0.id == tab2.id })
        }

        // 5. Popup burst rate limiting (max 2 popups per 1.5s window -> blocks 3rd & 4th, surfaces notice).
        let popupOpenerTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase62/dialogs"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/dialogs")
        let openerWV = try XCTUnwrap(engine.activeWebView)
        let openedCountRaw = try await openerWV.evaluateJavaScript("window.triggerPopupStorm(4)")
        let openedCount = (openedCountRaw as? NSNumber)?.intValue ?? -1
        XCTAssertLessThanOrEqual(openedCount, 2, "A128: Popup rate limiter must cap rapid burst at <= 2 popups")
        XCTAssertNotNil(engine.lastPopupBlockedNotice, "A128: Blocked popup storm must populate lastPopupBlockedNotice")
        _ = popupOpenerTab
    }

    // MARK: - Test 7: A147 Video-Only, Muted & Unmuted H.264+AAC Complement Tests

    func testA147VideoOnlyMutedAndUnmutedFixturesComplementH264AAC() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)
        let stage = try XCTUnwrap(findWebViewStage(in: host), "Expected persistent WebViewStageNSView")

        // Place host window on-screen so macOS WebKit under Low Power Mode treats the video-only
        // (zero-audio-track) fixture as a genuine visible viewport rather than an occluded offscreen window.
        autoreleasepool {
            window.setFrameOrigin(NSPoint(x: 60, y: 60))
            window.orderFrontRegardless()
        }
        await pumpShellLayout(in: host, window: window, settleMs: 40)
        defer {
            autoreleasepool {
                window.setFrameOrigin(NSPoint(x: -2400, y: -2400))
                window.orderBack(nil)
            }
        }

        let companionTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/page-a?a147=companion"),
            activate: false
        )

        // 1. Video-only H.264 MP4 (no AAC audio track — former fixture) playing inline with bright moving frames.
        let videoOnlyTabID = engine.activeTabID
        engine.navigate(
            input: fixtures.originA.url(for: "/phase61/youtube-realistic?video=/media/video-only-16x9.mp4").absoluteString
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let videoOnlyWV = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: videoOnlyTabID, webView: videoOnlyWV, engine: engine)
        try await waitUntilAsync(timeout: 5.0, description: "video-only H.264 playback clock advances") {
            let d = try await self.fetchVideoDiagnostics(in: videoOnlyWV)
            return !d.paused && d.currentTime > 0.15
        }
        let videoOnlyDiag = try await fetchVideoDiagnostics(in: videoOnlyWV)
        let videoOnlyRect = clampedSnapshotRect(videoOnlyDiag.rect, inside: videoOnlyWV.bounds)
        let videoOnlyMetrics = try await captureMovingVideoMetrics(in: videoOnlyWV, rect: videoOnlyRect, intervalMs: 500)
        XCTAssertGreaterThan(videoOnlyMetrics.nonBlackFraction, 0.5, "A147: Video-only H.264 fixture must render bright pixels")
        XCTAssertGreaterThan(videoOnlyMetrics.frameDelta, 0.015, "A147: Video-only H.264 fixture must render moving frames")
        engine.closeTab(id: videoOnlyTabID)
        await pumpShellLayout(in: host, window: window)

        // 2a. Untrusted muted autoplay (NO data-sequoia-test-play, NO user gesture): must NEVER auto-float or hijack audio.
        let untrustedMutedTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase61/youtube-realistic?video=/media/av-moving-16x9.mp4&autoplayUnmuted=1&title=UntrustedMutedAutoplay"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")
        let untrustedMutedWV = try XCTUnwrap(engine.activeWebView)

        let untrustedMutedStarted = try await untrustedMutedWV.callAsyncJavaScript(
            """
            const v = document.getElementById('primary-video');
            if (!v) return false;
            v.removeAttribute('data-sequoia-test-play');
            v.muted = true;
            try { await v.play(); return !v.paused && v.muted; } catch { return false; }
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool
        XCTAssertEqual(untrustedMutedStarted, true, "A147: Untrusted muted autoplay should play inline for negative-control check")
        try await waitUntilAsync(timeout: 5.0, description: "untrusted muted autoplay advances inline") {
            let d = try await self.fetchVideoDiagnostics(in: untrustedMutedWV)
            return !d.paused && d.muted && d.currentTime > 0.15
        }

        engine.selectTab(id: companionTab.id)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")
        XCTAssertNil(
            engine.floatingVideoSession,
            "A147: Untrusted muted autoplay MUST NEVER auto-float or hijack audio"
        )
        engine.closeTab(id: untrustedMutedTab.id)
        await pumpShellLayout(in: host, window: window)

        // 2b. Genuine muted user-initiated playback: stays muted, renders moving frames inline, and never unmutes if floated.
        let mutedTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase61/youtube-realistic?video=/media/av-moving-16x9.mp4&title=UserMutedVideo"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")
        let mutedWV = try XCTUnwrap(engine.activeWebView)

        let mutedStarted = try await mutedWV.callAsyncJavaScript(
            "return await window.startPrimaryVideo({ muted: true });",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool
        XCTAssertEqual(mutedStarted, true, "A147: Muted user-initiated video playback must start cleanly")
        try await waitUntilAsync(timeout: 5.0, description: "muted user-initiated video advances while staying muted") {
            let d = try await self.fetchVideoDiagnostics(in: mutedWV)
            return !d.paused && d.muted && d.currentTime > 0.15
        }
        let mutedDiag = try await fetchVideoDiagnostics(in: mutedWV)
        XCTAssertTrue(mutedDiag.muted, "A147: User-initiated muted playback must stay muted")
        let mutedRect = clampedSnapshotRect(mutedDiag.rect, inside: mutedWV.bounds)
        let mutedMetrics = try await captureMovingVideoMetrics(in: mutedWV, rect: mutedRect, intervalMs: 500)
        XCTAssertGreaterThan(mutedMetrics.nonBlackFraction, 0.5, "A147: Muted video must display bright frames")
        XCTAssertGreaterThan(mutedMetrics.frameDelta, 0.015, "A147: Muted video must display moving frames")

        // Switching to companion tab: Sequoia may float user-initiated muted video, but MUST keep it muted (never unmute!).
        engine.selectTab(id: companionTab.id)
        await pumpShellLayout(in: host, window: window, settleMs: 25)
        if let mutedSnap = engine.webMediaSnapshots[mutedTab.id] {
            XCTAssertTrue(mutedSnap.isMuted, "A147: Muted tab snapshot must report isMuted == true")
        }
        if let floatedMuted = engine.floatingVideoSession {
            XCTAssertEqual(floatedMuted.sourceTabID, mutedTab.id)
            XCTAssertTrue(floatedMuted.isMuted, "A147: Floating user-initiated muted video must keep isMuted == true")
            let floatingMutedDiag = try await fetchVideoDiagnostics(in: mutedWV)
            XCTAssertTrue(floatingMutedDiag.muted, "A147: Floating user-initiated muted video must NEVER unmute in DOM")
            engine.returnToFloatingVideoSourceTab()
            await pumpShellLayout(in: host, window: window, settleMs: 20)
        }
        engine.closeTab(id: mutedTab.id)
        await pumpShellLayout(in: host, window: window)

        // 3. Unmuted H.264+AAC playback floating & returning cleanly with bright moving frames on BOTH Origin A and Origin B.
        for (originLabel, origin) in [("originA", fixtures.originA), ("originB", fixtures.originB)] {
            let avTab = engine.openNewTab(
                in: .space(spaceID),
                url: origin.url(for: "/phase61/youtube-realistic?video=/media/av-moving-16x9.mp4&title=AV-\(originLabel)"),
                activate: true
            )
            await pumpShellLayout(in: host, window: window)
            try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")
            let avWV = try XCTUnwrap(engine.activeWebView)

            try await startPrimaryVideoAndWaitForCandidate(tabID: avTab.id, webView: avWV, engine: engine)
            try await waitUntilAsync(timeout: 5.0, description: "\(originLabel) H.264+AAC playback clock advances") {
                let d = try await self.fetchVideoDiagnostics(in: avWV)
                return !d.paused && !d.muted && d.currentTime > 0.15
            }

            let inlineDiag = try await fetchVideoDiagnostics(in: avWV)
            let inlineRect = clampedSnapshotRect(inlineDiag.rect, inside: avWV.bounds)
            let inlineMetrics = try await captureMovingVideoMetrics(in: avWV, rect: inlineRect, intervalMs: 500)
            XCTAssertGreaterThan(inlineMetrics.nonBlackFraction, 0.5, "A147 \(originLabel): inline video must be bright")
            XCTAssertGreaterThan(inlineMetrics.frameDelta, 0.015, "A147 \(originLabel): inline video must move")

            // Switch to companion tab -> automatic floating on persistent stage with bright moving frames.
            engine.selectTab(id: companionTab.id)
            await pumpShellLayout(in: host, window: window, settleMs: 25)
            XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, avTab.id, "A147 \(originLabel): expected floating")
            XCTAssertTrue(engine.floatingVideoWebView === avWV)
            XCTAssertTrue(avWV.superview === stage)

            let floatingMetrics = try await captureMovingVideoMetrics(in: avWV, rect: nil, intervalMs: 500)
            XCTAssertGreaterThan(floatingMetrics.nonBlackFraction, 0.5, "A147 \(originLabel): floating video must be bright")
            XCTAssertGreaterThan(floatingMetrics.frameDelta, 0.015, "A147 \(originLabel): floating video must move")

            // Return to source tab -> floating dismissed, zero reloads, bright moving frames preserved.
            engine.returnToFloatingVideoSourceTab()
            await pumpShellLayout(in: host, window: window, settleMs: 60)
            XCTAssertNil(engine.floatingVideoSession)
            XCTAssertEqual(engine.activeTabID, avTab.id)
            XCTAssertTrue(avWV.superview === stage)
            XCTAssertEqual(engine.registry.loadCount(for: avTab.id), 1, "A147 \(originLabel): zero reloads on return")

            let returnDiag = try await fetchVideoDiagnostics(in: avWV)
            let returnRect = clampedSnapshotRect(returnDiag.rect, inside: avWV.bounds)
            let returnMetrics = try await captureMovingVideoMetrics(in: avWV, rect: returnRect, intervalMs: 500)
            XCTAssertGreaterThan(returnMetrics.nonBlackFraction, 0.5, "A147 \(originLabel): returned video must be bright")
            XCTAssertGreaterThan(returnMetrics.frameDelta, 0.015, "A147 \(originLabel): returned video must move")

            engine.closeTab(id: avTab.id)
            await pumpShellLayout(in: host, window: window)
        }
    }

    // MARK: - Test 8: A142 Multi-Form Submit/Reset/preventDefault/hashchange/popstate Dirty Isolation

    func testA142MultiFormSubmitResetPreventDefaultHashchangeAndPopstatePreserveFormADirtyState() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)
        engine.updateTabHibernationThreshold(.fifteenMinutes)

        // 1. Load /phase62/multi-form-dirty and edit Form A (<textarea>) + Form B (<input>).
        let multiFormTabID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase62/multi-form-dirty").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/multi-form-dirty")
        let multiWV = try XCTUnwrap(engine.activeWebView)

        let formACanary = "CANARY_A142_FORM_A_DRAFT_519"
        let standaloneCanary = "CANARY_A142_STANDALONE_EDITOR_731"

        _ = try await multiWV.evaluateJavaScript("window.editFormA('\(formACanary)')")
        _ = try await multiWV.evaluateJavaScript("window.editFormB('Form B independent value')")

        try await waitUntil(timeout: 5.0, description: "Form A edit marks tab dirty") {
            engine.dirtyTabIDs(inSpaceID: spaceID).contains(multiFormTabID)
                || engine.tabStore.tab(withID: multiFormTabID)?.hasUnsavedChanges == true
        }

        // 2. Submit Form B WITH preventDefault() -> Form A must remain dirty.
        _ = try await multiWV.evaluateJavaScript("window.submitFormB(true)")
        await drainMainRunLoop(milliseconds: 60)
        let probeAfterPrevented = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: multiFormTabID)
        XCTAssertEqual(probeAfterPrevented.hasUnsavedChanges, true, "A142: preventDefault submit on Form B must preserve Form A dirty state")

        // 3. Submit Form B WITHOUT preventDefault() (targets hidden iframe) -> Form A must STILL remain dirty.
        _ = try await multiWV.evaluateJavaScript("window.submitFormB(false)")
        await drainMainRunLoop(milliseconds: 80)
        let probeAfterFormBSubmit = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: multiFormTabID)
        XCTAssertEqual(probeAfterFormBSubmit.hasUnsavedChanges, true, "A142: Non-prevented submit on Form B must NEVER clear Form A dirty state")

        // 4. Reset Form B -> Form B resets while Form A remains dirty.
        _ = try await multiWV.evaluateJavaScript("window.resetFormB()")
        await drainMainRunLoop(milliseconds: 60)
        let probeAfterFormBReset = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: multiFormTabID)
        XCTAssertEqual(probeAfterFormBReset.hasUnsavedChanges, true, "A142: Resetting Form B must NEVER clear Form A dirty state")

        // 5. Navigate #hash and pushState + popstate -> Form A must STILL remain dirty!
        _ = try await multiWV.evaluateJavaScript("window.triggerHashRoute('#section-a142')")
        await drainMainRunLoop(milliseconds: 60)
        _ = try await multiWV.evaluateJavaScript("window.triggerPushAndPopState()")
        try await waitUntilAsync(timeout: 5.0, description: "popstate fires after pushState+back") {
            let raw = try await multiWV.evaluateJavaScript("window.getMultiFormValues()") as? [String: Any]
            let popCount = (raw?["popstateCount"] as? NSNumber)?.intValue ?? 0
            return popCount >= 1
        }
        await drainMainRunLoop(milliseconds: 160)

        let probeAfterRouteChanges = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: multiFormTabID)
        XCTAssertEqual(
            probeAfterRouteChanges.hasUnsavedChanges,
            true,
            "A142: hashchange & popstate MUST NOT clear Form A dirty state"
        )
        XCTAssertTrue(
            engine.dirtyTabIDs(inSpaceID: spaceID).contains(multiFormTabID)
                || engine.tabStore.tab(withID: multiFormTabID)?.hasUnsavedChanges == true,
            "A142: Engine dirty tab tracking must remain active after Form B submit/reset and hash/popstate"
        )

        // 6. Leave-page confirmation triggers on close request, and Cancel preserves Form A DOM text verbatim.
        engine.requestCloseTab(id: multiFormTabID)
        XCTAssertNotNil(engine.pendingUnsavedWorkPrompt, "A142: Closing tab with dirty Form A must prompt user")
        engine.cancelPendingUnsavedWorkAction()
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        XCTAssertTrue(engine.tabs.contains(where: { $0.id == multiFormTabID }))

        let valuesRaw1 = try await multiWV.evaluateJavaScript("window.getMultiFormValues()") as? [String: Any]
        XCTAssertEqual(valuesRaw1?["formA"] as? String, formACanary, "Form A draft must survive intact")
        XCTAssertEqual(valuesRaw1?["formB"] as? String, "", "Form B should have been cleared by Form B reset")

        // 7. Hibernation sweep protects dirty multiFormTab while clean idle background tab still hibernates!
        let cleanIdleTab = engine.openNewTab(in: .space(spaceID), url: fixtures.originA.url(for: "/page-a"), activate: true)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")

        let foregroundTab = engine.openNewTab(in: .space(spaceID), url: fixtures.originA.url(for: "/page-b"), activate: true)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-b")

        let swept1 = await engine.handleSystemMemoryPressureSafely(now: Date().addingTimeInterval(3600))
        XCTAssertEqual(swept1, [cleanIdleTab.id], "A142: ONLY clean idle background tab should hibernate")
        XCTAssertEqual(engine.tabStore.tab(withID: multiFormTabID)?.isHibernated, false, "A142: Dirty Form A tab must stay protected from hibernation")
        XCTAssertNotNil(engine.registry.existingWebView(for: multiFormTabID))

        // 8. Resetting Form A clears Form A ONLY while standalone dirty contenteditable stays protected!
        engine.selectTab(id: multiFormTabID)
        await pumpShellLayout(in: host, window: window)
        _ = try await multiWV.evaluateJavaScript("window.editStandaloneEditor('\(standaloneCanary)')")
        _ = try await multiWV.evaluateJavaScript("window.resetFormA()")
        await drainMainRunLoop(milliseconds: 80)

        let valuesRaw2 = try await multiWV.evaluateJavaScript("window.getMultiFormValues()") as? [String: Any]
        XCTAssertEqual(valuesRaw2?["formA"] as? String, "", "Form A reset must clear Form A value")
        XCTAssertEqual(valuesRaw2?["standalone"] as? String, standaloneCanary, "Standalone contenteditable must survive Form A reset")

        let probeAfterFormAReset = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: multiFormTabID)
        XCTAssertEqual(
            probeAfterFormAReset.hasUnsavedChanges,
            true,
            "A142: Resetting Form A must leave standalone dirty contenteditable protected!"
        )

        engine.requestCloseTab(id: multiFormTabID)
        XCTAssertNotNil(engine.pendingUnsavedWorkPrompt, "A142: Standalone dirty contenteditable must still trigger close confirmation")
        engine.cancelPendingUnsavedWorkAction()

        engine.selectTab(id: foregroundTab.id)
        await pumpShellLayout(in: host, window: window)
        let swept2 = await engine.handleSystemMemoryPressureSafely(now: Date().addingTimeInterval(7200))
        XCTAssertFalse(swept2.contains(multiFormTabID), "A142: Standalone dirty contenteditable must remain protected from hibernation")
        XCTAssertNotNil(engine.registry.existingWebView(for: multiFormTabID))
    }

    // MARK: - Test 9: A143 Throwing Probe, Cleared File Input & File Drop Conservative Protection

    func testA143ThrowingProbeClearedFileInputAndDropProtectTabConservatively() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)
        engine.updateTabHibernationThreshold(.fifteenMinutes)

        // 1. Tab with throwing document.getElementsByTagName inside isolated bridge world.
        let throwingTabID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase62/uncertain-activity").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/uncertain-activity")
        let throwingWV = try XCTUnwrap(engine.activeWebView)

        _ = try await throwingWV.evaluateJavaScript("window.installThrowingGetElementsByTagName()")
        // Also override in MediaBridgeCoordinator.contentWorld so the isolated bridge probe hits the real exception path!
        _ = try await throwingWV.callAsyncJavaScript(
            "document.getElementsByTagName = function() { throw new Error('synthetic-isolated-probe-failure'); }; return true;",
            arguments: [:],
            in: nil,
            contentWorld: MediaBridgeCoordinator.contentWorld
        )

        let throwingProbe = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: throwingTabID)
        XCTAssertEqual(
            throwingProbe.isActivityProbeComplete,
            false,
            "A143: Throwing getElementsByTagName must report isActivityProbeComplete == false"
        )
        XCTAssertEqual(
            throwingProbe.hasUncertainActivity,
            true,
            "A143: Throwing getElementsByTagName must report hasUncertainActivity == true"
        )

        // 2. Tab whose <input type="file"> had a file selected and was then cleared without form.reset().
        let clearedFileTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase62/uncertain-activity"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/uncertain-activity")
        let clearedWV = try XCTUnwrap(engine.activeWebView)

        let selectedOK = try await clearedWV.evaluateJavaScript(
            "window.selectSyntheticFile('design-deck.pdf', 'Sequoia synthetic upload payload')"
        ) as? Bool
        XCTAssertEqual(selectedOK, true)
        let probeBeforeClear = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: clearedFileTab.id)
        XCTAssertEqual(probeBeforeClear.hasActiveUploadOrFileSelection, true)

        let clearedOK = try await clearedWV.evaluateJavaScript("window.clearSelectedFileInputWithoutReset()") as? Bool
        XCTAssertEqual(clearedOK, true)
        let probeAfterClear = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: clearedFileTab.id)
        XCTAssertTrue(
            probeAfterClear.hasActiveUploadOrFileSelection == true || probeAfterClear.hasUncertainActivity == true,
            "A143: Clearing a selected file input without reset must retain conservative upload/uncertain protection"
        )

        // 3. Tab that received a drag-and-drop file event on #drop-zone.
        let droppedFileTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase62/uncertain-activity"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase62/uncertain-activity")
        let droppedWV = try XCTUnwrap(engine.activeWebView)

        let dropResRaw = try await droppedWV.evaluateJavaScript(
            "window.triggerSyntheticFileDrop('dropped-report.txt', 'Synthetic drop content')"
        ) as? [String: Any]
        XCTAssertEqual((dropResRaw?["dispatched"] as? Bool) ?? (dropResRaw?["dispatched"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((dropResRaw?["fileCount"] as? NSNumber)?.intValue, 1)

        let probeAfterDrop = await engine.sendMediaCommandAsync(.probeDirtyFormState, to: droppedFileTab.id)
        XCTAssertTrue(
            probeAfterDrop.hasActiveUploadOrFileSelection == true || probeAfterDrop.hasUncertainActivity == true,
            "A143: File drop event must activate conservative upload/uncertain protection"
        )

        // 4. Clean idle background tab in the same Space.
        let cleanIdleTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/page-a?a143=clean"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")

        // 5. Active foreground tab.
        let foregroundTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/page-b?a143=fg"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-b")

        // Run real async hibernation sweep past the 15-minute threshold:
        // ONLY cleanIdleTab may hibernate; throwingTab, clearedFileTab, droppedFileTab, and foregroundTab stay protected!
        let swept = await engine.handleSystemMemoryPressureSafely(now: Date().addingTimeInterval(3600))
        XCTAssertEqual(swept, [cleanIdleTab.id], "A143: ONLY the clean idle background tab may be evicted")
        XCTAssertEqual(engine.tabStore.tab(withID: cleanIdleTab.id)?.isHibernated, true)
        XCTAssertNil(engine.registry.existingWebView(for: cleanIdleTab.id))

        XCTAssertEqual(
            engine.tabStore.tab(withID: throwingTabID)?.isHibernated,
            false,
            "A143: Incomplete/throwing activity probe tab must NEVER hibernate"
        )
        XCTAssertNotNil(engine.registry.existingWebView(for: throwingTabID))

        XCTAssertEqual(
            engine.tabStore.tab(withID: clearedFileTab.id)?.isHibernated,
            false,
            "A143: Cleared file input tab must remain conservatively protected from hibernation"
        )
        XCTAssertNotNil(engine.registry.existingWebView(for: clearedFileTab.id))

        XCTAssertEqual(
            engine.tabStore.tab(withID: droppedFileTab.id)?.isHibernated,
            false,
            "A143: File drop tab must remain conservatively protected from hibernation"
        )
        XCTAssertNotNil(engine.registry.existingWebView(for: droppedFileTab.id))

        XCTAssertEqual(engine.tabStore.tab(withID: foregroundTab.id)?.isHibernated, false)
        XCTAssertNotNil(engine.registry.existingWebView(for: foregroundTab.id))
    }

    // MARK: - Pixel Verification Helpers (A120)

    private func captureMovingVideoMetrics(
        in webView: WKWebView,
        rect: CGRect?,
        intervalMs: Int
    ) async throws -> Phase62PixelMetrics {
        // 3-frame sampling across `intervalMs` prevents triangle-wave turnaround mirror aliasing
        // (`sweep(t0) == sweep(t2)`) while remaining 100% strict against frozen/black frames
        // (frozen -> d01=d12=d02~0; black -> min(nonBlack)~0).
        let halfStep = max(80, intervalMs / 2)
        let img0 = try await takeSnapshot(of: webView, rect: rect)
        try await Task.sleep(for: .milliseconds(halfStep))
        let img1 = try await takeSnapshot(of: webView, rect: rect)
        try await Task.sleep(for: .milliseconds(halfStep))
        let img2 = try await takeSnapshot(of: webView, rect: rect)

        return autoreleasepool {
            let lum0 = analyzeLuminance(image: img0)
            let lum1 = analyzeLuminance(image: img1)
            let lum2 = analyzeLuminance(image: img2)
            let d01 = measureFrameDelta(between: img0, and: img1)
            let d12 = measureFrameDelta(between: img1, and: img2)
            let d02 = measureFrameDelta(between: img0, and: img2)

            return Phase62PixelMetrics(
                meanLuminance: (lum0.meanLuminance + lum1.meanLuminance + lum2.meanLuminance) / 3.0,
                nonBlackFraction: min(lum0.nonBlackFraction, min(lum1.nonBlackFraction, lum2.nonBlackFraction)),
                frameDelta: max(d01, max(d12, d02))
            )
        }
    }

    private func takeSnapshot(of webView: WKWebView, rect: CGRect?) async throws -> NSImage {
        try await withCheckedThrowingContinuation { continuation in
            autoreleasepool {
                let config = WKSnapshotConfiguration()
                config.afterScreenUpdates = true
                if let rect, rect.width >= 16, rect.height >= 16 {
                    config.rect = rect
                }
                webView.takeSnapshot(with: config) { image, error in
                    autoreleasepool {
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let image {
                            continuation.resume(returning: image)
                        } else {
                            continuation.resume(
                                throwing: NSError(
                                    domain: "Phase62Snapshot",
                                    code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "takeSnapshot returned nil image"]
                                )
                            )
                        }
                    }
                }
            }
        }
    }

    private func clampedSnapshotRect(_ rect: CGRect, inside bounds: CGRect) -> CGRect? {
        guard rect.width >= 20, rect.height >= 20, bounds.width >= 20, bounds.height >= 20 else {
            return nil
        }
        let clipped = rect.intersection(bounds)
        guard clipped.width >= 20, clipped.height >= 20 else {
            return nil
        }
        return clipped
    }

    private func analyzeLuminance(image: NSImage) -> (meanLuminance: Double, nonBlackFraction: Double) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let rgba = extractRGBAPixels(from: cgImage, maxWidth: 160, maxHeight: 120)
        else {
            return (0, 0)
        }
        let pixelCount = rgba.width * rgba.height
        guard pixelCount > 0 else { return (0, 0) }
        var lumSum = 0.0
        var nonBlack = 0
        for i in 0..<pixelCount {
            let base = i * 4
            let r = Double(rgba.bytes[base]) / 255.0
            let g = Double(rgba.bytes[base + 1]) / 255.0
            let b = Double(rgba.bytes[base + 2]) / 255.0
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            lumSum += lum
            if lum > 0.12 { nonBlack += 1 }
        }
        return (lumSum / Double(pixelCount), Double(nonBlack) / Double(pixelCount))
    }

    private func measureFrameDelta(between img1: NSImage, and img2: NSImage) -> Double {
        guard let cg1 = img1.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let cg2 = img2.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let px1 = extractRGBAPixels(from: cg1, maxWidth: 160, maxHeight: 120),
              let px2 = extractRGBAPixels(from: cg2, maxWidth: px1.width, maxHeight: px1.height),
              px1.width == px2.width,
              px1.height == px2.height
        else {
            return 0
        }
        let pixelCount = px1.width * px1.height
        guard pixelCount > 0 else { return 0 }
        var changed = 0
        for i in 0..<pixelCount {
            let base = i * 4
            let dr = abs(Int(px1.bytes[base]) - Int(px2.bytes[base]))
            let dg = abs(Int(px1.bytes[base + 1]) - Int(px2.bytes[base + 1]))
            let db = abs(Int(px1.bytes[base + 2]) - Int(px2.bytes[base + 2]))
            if (dr + dg + db) >= 24 { changed += 1 }
        }
        return Double(changed) / Double(pixelCount)
    }

    private func extractRGBAPixels(
        from cgImage: CGImage,
        maxWidth: Int,
        maxHeight: Int
    ) -> (bytes: [UInt8], width: Int, height: Int)? {
        let width = max(1, min(maxWidth, cgImage.width))
        let height = max(1, min(maxHeight, cgImage.height))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (bytes, width, height)
    }

    // MARK: - Infrastructure Helpers

    private func registerSyntheticMedia(named name: String, data: Data, on origin: FixtureEndpointClient) async throws {
        let registerURL = origin.url(for: "/__register-media/\(name)")
        var request = URLRequest(url: registerURL)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (_, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        XCTAssertEqual(status, 200, "Failed to register synthetic MP4 '\(name)'")
    }

    private func startPrimaryVideoAndWaitForCandidate(
        tabID: UUID,
        webView: WKWebView,
        engine: BrowserEngine
    ) async throws {
        let startedRaw = try await webView.callAsyncJavaScript(
            "return await window.startPrimaryVideo();",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        XCTAssertEqual(startedRaw as? Bool, true)

        try await waitUntil(timeout: 10.0, description: "video reported as playing primary candidate") {
            guard let snap = engine.webMediaSnapshots[tabID] else { return false }
            return snap.hasVideo && snap.isPlaying && snap.isPrimaryCandidate && !snap.isMuted && (snap.duration ?? 0) > 1.0
        }
    }

    private func fetchVideoDiagnostics(in webView: WKWebView) async throws -> Phase62VideoDiagnostics {
        try await withCheckedThrowingContinuation { continuation in
            autoreleasepool {
                webView.evaluateJavaScript("window.getVideoDiagnostics()") { raw, error in
                    autoreleasepool {
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let dict = raw as? [String: Any] else {
                            continuation.resume(
                                throwing: NSError(
                                    domain: "Phase62VideoDiag",
                                    code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "Expected dictionary from window.getVideoDiagnostics()"]
                                )
                            )
                            return
                        }
                        let rectDict = dict["rect"] as? [String: Any] ?? [:]
                        let rect = CGRect(
                            x: (rectDict["x"] as? NSNumber)?.doubleValue ?? 0,
                            y: (rectDict["y"] as? NSNumber)?.doubleValue ?? 0,
                            width: (rectDict["width"] as? NSNumber)?.doubleValue ?? 0,
                            height: (rectDict["height"] as? NSNumber)?.doubleValue ?? 0
                        )
                        continuation.resume(
                            returning: Phase62VideoDiagnostics(
                                paused: (dict["paused"] as? Bool) ?? (dict["paused"] as? NSNumber)?.boolValue ?? true,
                                muted: (dict["muted"] as? Bool) ?? (dict["muted"] as? NSNumber)?.boolValue ?? true,
                                currentTime: (dict["currentTime"] as? NSNumber)?.doubleValue ?? 0,
                                duration: (dict["duration"] as? NSNumber)?.doubleValue ?? 0,
                                rect: rect,
                                hasFloatingStyle: (dict["hasFloatingStyle"] as? Bool) ?? (dict["hasFloatingStyle"] as? NSNumber)?.boolValue ?? false,
                                floatingAttr: (dict["floatingAttr"] as? Bool) ?? (dict["floatingAttr"] as? NSNumber)?.boolValue ?? false,
                                hasActiveClass: (dict["hasActiveClass"] as? Bool) ?? (dict["hasActiveClass"] as? NSNumber)?.boolValue ?? false
                            )
                        )
                    }
                }
            }
        }
    }

    private func fetchExtendedMediaSample(
        in webView: WKWebView
    ) async throws -> (currentTime: Double, paused: Bool, readyState: Int, totalVideoFrames: Int) {
        let script = """
            (() => {
              const v = document.getElementById('primary-video');
              let frames = 0;
              if (v && typeof v.getVideoPlaybackQuality === 'function') {
                const q = v.getVideoPlaybackQuality();
                if (q && typeof q.totalVideoFrames === 'number') frames = q.totalVideoFrames;
              }
              return {
                currentTime: v ? v.currentTime : -1,
                paused: v ? v.paused : true,
                readyState: v ? v.readyState : -1,
                totalVideoFrames: frames
              };
            })()
            """
        return try await withCheckedThrowingContinuation { continuation in
            autoreleasepool {
                webView.evaluateJavaScript(script) { raw, error in
                    autoreleasepool {
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let dict = raw as? [String: Any] else {
                            continuation.resume(
                                throwing: NSError(
                                    domain: "Phase62VideoSample",
                                    code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "Expected dictionary from extended media sample"]
                                )
                            )
                            return
                        }
                        continuation.resume(
                            returning: (
                                currentTime: (dict["currentTime"] as? NSNumber)?.doubleValue ?? -1,
                                paused: (dict["paused"] as? Bool) ?? (dict["paused"] as? NSNumber)?.boolValue ?? true,
                                readyState: (dict["readyState"] as? NSNumber)?.intValue ?? -1,
                                totalVideoFrames: (dict["totalVideoFrames"] as? NSNumber)?.intValue ?? 0
                            )
                        )
                    }
                }
            }
        }
    }

    private func evaluateOptionalString(_ expression: String, in webView: WKWebView) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            autoreleasepool {
                webView.evaluateJavaScript(expression) { raw, error in
                    autoreleasepool {
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(returning: raw as? String)
                        }
                    }
                }
            }
        }
    }

    private func fetchAuthCheck(in webView: WKWebView) async throws -> Phase62AuthCheckResult {
        let raw = try await webView.callAsyncJavaScript(
            "return await window.readAuthCheck();",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let dict = try XCTUnwrap(raw as? [String: Any])
        return Phase62AuthCheckResult(
            cookieToken: (dict["cookieToken"] as? String) ?? "",
            localStorageToken: (dict["localStorageToken"] as? String) ?? "",
            indexedDBToken: (dict["indexedDBToken"] as? String) ?? ""
        )
    }

    private func fetchControlValues(in webView: WKWebView) async throws -> Phase62ControlValues {
        let raw = try await webView.evaluateJavaScript("window.getControlValues()")
        let dict = try XCTUnwrap(raw as? [String: Any])
        return Phase62ControlValues(
            text: (dict["text"] as? String) ?? "",
            textarea: (dict["textarea"] as? String) ?? "",
            select: (dict["select"] as? String) ?? "",
            contenteditable: (dict["contenteditable"] as? String) ?? "",
            fileCount: (dict["fileCount"] as? NSNumber)?.intValue ?? 0
        )
    }

    private func waitForAttachedSheet(on window: NSWindow, description: String) async throws -> NSWindow {
        try await waitUntil(timeout: 5.0, description: description) {
            window.attachedSheet != nil
        }
        return try XCTUnwrap(window.attachedSheet, "Expected attached sheet: \(description)")
    }

    private func findEditableTextField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let tf = view as? NSTextField, tf.isEditable {
            return tf
        }
        for subview in view.subviews {
            if let found = findEditableTextField(in: subview) {
                return found
            }
        }
        return nil
    }

    private func findWebViewStage(in view: NSView?) -> WebViewStageNSView? {
        guard let view else { return nil }
        if let stage = view as? WebViewStageNSView {
            return stage
        }
        for subview in view.subviews {
            if let found = findWebViewStage(in: subview) {
                return found
            }
        }
        return nil
    }

    private func makeTrackedDatabase(at url: URL) throws -> BrowserDatabase {
        let db = try BrowserDatabase(databaseURL: url)
        trackedDatabases.append(db)
        return db
    }

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SequoiaPhase62Tests", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        temporaryDirectories.append(dir)
        return dir
    }

    private func makeHostedShell(
        spaces: [BrowserSpace],
        activeSpaceID: UUID,
        storage: BrowserStorageManaging = NoOpBrowserStorage(),
        settings: BrowserSettings = .default,
        runtime: RuntimeEnvironment? = nil,
        windowSize: NSSize = NSSize(width: 1180, height: 760)
    ) -> (BrowserEngine, MusicController, NSHostingView<Phase62ShellTestHostView>, NSWindow) {
        XCTAssertTrue(
            BrowserSpace.productionSeedIDs.isDisjoint(with: Set(spaces.map(\.id))),
            "Phase 6.2 tests must exclusively use disposable Space UUIDs"
        )
        for space in spaces where !disposableSpaceIDs.contains(space.id) {
            disposableSpaceIDs.append(space.id)
        }

        if let prior = testWindow {
            if let sheet = prior.attachedSheet {
                prior.endSheet(sheet, returnCode: .cancel)
            }
            prior.contentView = nil
            prior.close()
        }

        let resolvedRuntime = runtime ?? RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let tabStore = TabStore(spaces: spaces, activeSpaceID: activeSpaceID)
        let engine = BrowserEngine(
            runtime: resolvedRuntime,
            tabStore: tabStore,
            registry: WebViewRegistry(runtime: resolvedRuntime),
            urlResolver: URLResolver(),
            commandSearch: CommandSearchEngine(),
            storage: storage,
            settings: settings
        )
        let music = MusicController(
            runtime: resolvedRuntime,
            commandDispatcher: engine,
            enableSystemNowPlaying: false
        )
        music.setAuthorizedBrowsingIdentity(engine.activeTab.identity)
        engine.onActiveBrowsingIdentityChanged = { [weak music] identity in
            music?.setAuthorizedBrowsingIdentity(identity)
        }
        engine.onWebMediaSnapshot = { [weak music] snapshot in
            music?.handleWebMediaSnapshot(snapshot)
        }
        engine.onWebMediaCleared = { [weak music] tabID in
            music?.clearWebMedia(for: tabID)
        }
        activeEngines.append(engine)
        trackedMusicControllers.append(music)

        let state = Phase62ShellHostState()
        let host = NSHostingView(
            rootView: Phase62ShellTestHostView(
                engine: engine,
                musicController: music,
                hostState: state
            )
        )
        host.frame = NSRect(origin: .zero, size: windowSize)

        let window = NSWindow(
            contentRect: NSRect(x: -2400, y: -2400, width: windowSize.width, height: windowSize.height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        self.shellHostState = state
        self.shellHostingView = host
        self.testWindow = window

        return (engine, music, host, window)
    }

    private func pumpShellLayout(in hostingView: NSView, window: NSWindow, settleMs: Int = 20) async {
        autoreleasepool {
            hostingView.needsLayout = true
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
        }
        await Task.yield()
        autoreleasepool {
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(Double(settleMs) / 1000.0))
        }
        autoreleasepool {
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
        }
    }

    private func pumpAndDrainRelease(in hostingView: NSView, window: NSWindow) async {
        autoreleasepool {
            window.makeFirstResponder(nil)
            window.recalculateKeyViewLoop()
            hostingView.needsLayout = true
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            NSApp.updateWindows()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        try? await Task.sleep(for: .milliseconds(30))
    }

    private func waitForNavigation(
        on engine: BrowserEngine,
        expectedPercentEncodedPath: String,
        timeout: TimeInterval = 15.0
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let error = engine.activeTab.lastError {
                XCTFail("Navigation failed unexpectedly: \(error.message) (code \(error.errorCode))")
                return
            }

            let readyCheckWebView: WKWebView? = autoreleasepool {
                guard !engine.activeTab.isStartPage,
                      !engine.activeTab.isLoading,
                      let webView = engine.activeWebView,
                      !webView.isLoading,
                      let liveURL = webView.url,
                      let components = URLComponents(url: liveURL, resolvingAgainstBaseURL: false),
                      components.percentEncodedPath == expectedPercentEncodedPath
                else {
                    return nil
                }
                return webView
            }

            if let webView = readyCheckWebView {
                let readyState = (try? await evaluateOptionalString("document.readyState", in: webView)) ?? ""
                if readyState == "complete" {
                    return
                }
            }

            try await Task.sleep(for: .milliseconds(25))
        }

        XCTFail(
            "Timed out waiting for navigation to \(expectedPercentEncodedPath) "
                + "(tabURL=\(engine.activeTab.url?.absoluteString ?? "nil"), isLoading=\(engine.activeTab.isLoading))"
        )
    }

    private func waitUntil(
        timeout: TimeInterval,
        description: String,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for condition: \(description)")
    }

    private func waitUntilAsync(
        timeout: TimeInterval,
        description: String,
        condition: @MainActor () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for condition: \(description)")
    }

    private func drainMainRunLoop(milliseconds: Int) async {
        let end = Date().addingTimeInterval(Double(milliseconds) / 1000.0)
        while Date() < end {
            autoreleasepool {
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func runWithPooledMainRunLoop(_ operation: @escaping @MainActor () async throws -> Void) throws {
        // Mirror -[NSApplication run] by popping a fresh Swift autoreleasepool on every 20ms RunLoop.main turn
        // so async AppKit/CA/WebKit callbacks never accumulate in XCTestCore's unpopped outer pool.
        let driver = Phase62DriverBox()
        let task = Task { @MainActor in
            defer { driver.finished = true }
            do {
                try await operation()
            } catch {
                driver.error = error
            }
        }
        while !driver.finished {
            autoreleasepool {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        task.cancel()
        if let error = driver.error {
            throw error
        }
    }

    private func evaluateString(_ expression: String, in webView: WKWebView) async throws -> String {
        let result = try await webView.evaluateJavaScript(expression)
        return try XCTUnwrap(result as? String, "Expected String from JS '\(expression)', got \(String(describing: result))")
    }
}
