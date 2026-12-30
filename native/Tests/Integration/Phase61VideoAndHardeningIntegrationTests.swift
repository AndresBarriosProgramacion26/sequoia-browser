import AppKit
import AVFoundation
import CoreFoundation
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

private final class Phase61WeakRef<Object: AnyObject> {
    weak var value: Object?
    init(_ value: Object?) {
        self.value = value
    }
}

@MainActor
private final class Phase62SoakDriverBox {
    var finished: Bool = false
    var error: (any Error)?
}

/// Synthesizes bright moving-shape H.264 `.mp4` fixtures using native Apple `AVFoundation`
/// (`AVAssetWriter` + `CVPixelBuffer`). Every frame has high luminance (> 0.5 non-black fraction)
/// and a bright contrasting moving block sweeping left-to-right so time-separated snapshots have
/// measurable inter-frame pixel deltas (A112).
private enum SyntheticMovingMP4Generator {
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
            case .appendFailed(let msg): return "Failed to append moving video frame: \(msg)"
            case .finishFailed(let msg): return "AVAssetWriter finish failed: \(msg)"
            }
        }
    }

    nonisolated static func generateMovingH264MP4(
        width: Int,
        height: Int,
        durationSeconds: Int = 6,
        fps: Int = 12
    ) async throws -> Data {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SequoiaPhase61MP4Synth", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let outputURL = tempDir.appendingPathComponent("moving-\(width)x\(height)-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 260_000,
                AVVideoMaxKeyFrameIntervalKey: fps,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264BaselineAutoLevel,
            ],
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelBufferPixelFormatType_32BGRA_Value,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelBufferAttributes
        )

        guard writer.canAdd(input) else {
            throw GeneratorError.cannotAddInput
        }
        writer.add(input)

        // Include a real, valid near-silent (-60 dBFS) AAC mono audio track matching real YouTube watch media
        // so WebKit's background-media classifier treats this as genuine audio-bearing video (A139).
        let audioSampleRate: Double = 44_100
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: audioSampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw GeneratorError.cannotAddInput
        }
        writer.add(audioInput)

        guard writer.startWriting() else {
            throw GeneratorError.failedToStartWriting(writer.error?.localizedDescription ?? "unknown")
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = max(1, durationSeconds * fps)
        let samplesPerFrame = Int((audioSampleRate / Double(fps)).rounded())
        let blockWidth = max(48, width / 3)
        let blockHeight = max(48, height / 2)
        let blockTop = (height - blockHeight) / 2
        let travelSpan = max(1, width - blockWidth)

        var videoIndex = 0
        var audioIndex = 0

        // Non-deadlocking dual-track feed: service whichever input is ready for more data so AVAssetWriter
        // never stalls waiting on the opposite track's interleave buffer.
        while (videoIndex < totalFrames || audioIndex < totalFrames) && writer.status == .writing {
            var didAppend = false

            if videoIndex < totalFrames && input.isReadyForMoreMediaData {
                var maybeBuffer: CVPixelBuffer?
                if let pool = adaptor.pixelBufferPool {
                    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &maybeBuffer)
                } else {
                    CVPixelBufferCreate(
                        kCFAllocatorDefault,
                        width,
                        height,
                        kCVPixelFormatType_32BGRA,
                        nil,
                        &maybeBuffer
                    )
                }

                guard let pixelBuffer = maybeBuffer else {
                    throw GeneratorError.pixelBufferAllocationFailed
                }

                // Sweep left-to-right across full width once per second so any 300ms separation has large pixel delta.
                let phase = Double(videoIndex % fps) / Double(max(1, fps - 1))
                let blockLeft = Int((phase * Double(travelSpan)).rounded())
                let blockRight = min(width, blockLeft + blockWidth)
                let blockBottom = min(height, blockTop + blockHeight)

                // Alternate vibrant cyan/sky background with high-contrast coral-orange + bright yellow sweeping block.
                let bgB: UInt8 = 235
                let bgG: UInt8 = 170
                let bgR: UInt8 = 45

                let fgB: UInt8 = 30
                let fgG: UInt8 = 115
                let fgR: UInt8 = 250

                let coreB: UInt8 = 45
                let coreG: UInt8 = 240
                let coreR: UInt8 = 255

                let corePadX = blockWidth / 5
                let corePadY = blockHeight / 5

                CVPixelBufferLockBaseAddress(pixelBuffer, [])
                if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
                    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                    let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)

                    for y in 0..<height {
                        let row = ptr.advanced(by: y * bytesPerRow)
                        let inBlockY = y >= blockTop && y < blockBottom
                        let inCoreY = y >= (blockTop + corePadY) && y < (blockBottom - corePadY)
                        for x in 0..<width {
                            let offset = x * 4
                            if inBlockY && x >= blockLeft && x < blockRight {
                                if inCoreY && x >= (blockLeft + corePadX) && x < (blockRight - corePadX) {
                                    row[offset] = coreB
                                    row[offset + 1] = coreG
                                    row[offset + 2] = coreR
                                } else {
                                    row[offset] = fgB
                                    row[offset + 1] = fgG
                                    row[offset + 2] = fgR
                                }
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

            if audioIndex < totalFrames && audioInput.isReadyForMoreMediaData {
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
        if audioIndex < totalFrames {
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
        // Subtle -60 dBFS (~32 / 32767) 440 Hz tone: virtually silent yet genuine non-zero audio track.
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

    private nonisolated static let kCVPixelBufferPixelFormatType_32BGRA_Value: OSType = kCVPixelFormatType_32BGRA
}

private struct VideoPixelMetrics: Sendable {
    let meanLuminance: Double
    let nonBlackFraction: Double
    let frameDelta: Double
}

private struct Phase61VideoDiagnostics: Sendable {
    let paused: Bool
    let muted: Bool
    let currentTime: Double
    let duration: Double
    let videoWidth: Int
    let videoHeight: Int
    let rect: CGRect
    let totalVideoFrames: Int
    let hasFloatingStyle: Bool
    let floatingAttr: Bool
    let hasActiveClass: Bool
    let clickCount: Int
}

private struct Phase61PlaybackProperties: Sendable {
    let playbackRate: Double
    let volume: Double
    let muted: Bool
    let paused: Bool
}

private struct Phase61StubMediaCaptureAuthorizer: MediaCaptureAuthorizing {
    let status: SystemMediaAuthorizationStatus
    let grantOnRequest: Bool

    func authorizationStatus(for resource: MediaCaptureResource) async -> SystemMediaAuthorizationStatus {
        status
    }

    func requestAccess(for resource: MediaCaptureResource) async -> Bool {
        grantOnRequest
    }
}

private struct Phase61CaptureArtifactEntry: Codable, Sendable {
    let filename: String
    let pixelWidth: Int
    let pixelHeight: Int
    let byteCount: Int
    let distinctSampledColors: Int
}

private struct Phase61CaptureManifest: Codable, Sendable {
    let phase: String
    let scaleFactor: Int
    let captures: [Phase61CaptureArtifactEntry]
}

@MainActor
private struct Phase61VisualAuditShellHostView: View {
    let engine: BrowserEngine
    let musicController: MusicController
    @Bindable var hostState: Phase61ShellHostState
    let fixedClockDate: Date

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
            addressFocusRequestID: hostState.addressFocusRequestID,
            fixedClockDate: fixedClockDate
        ) {
            EmptyView()
        }
    }
}

@MainActor
private struct Phase61FloatingModesComparisonView: View {
    let sequoiaEngine: BrowserEngine
    let pageEngine: BrowserEngine
    let session: FloatingVideoSession

    var body: some View {
        HStack(spacing: 16) {
            modeCard(
                title: "Sequoia Controls (.sequoiaControls)",
                subtitle: "Frosted native overlay controls & scrub bar",
                engine: sequoiaEngine
            )
            modeCard(
                title: "Page Controls (.pageControls)",
                subtitle: "Direct webpage controls pass-through HUD",
                engine: pageEngine
            )
        }
        .padding(16)
        .frame(width: 860, height: 360)
        .background(Color(hex: "#141519"))
    }

    private func modeCard(
        title: String,
        subtitle: String,
        engine: BrowserEngine
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.68))
            }

            ZStack {
                LinearGradient(
                    colors: [
                        Color(hex: "#1E293B"),
                        Color(hex: "#0F766E"),
                        Color(hex: "#312E81")
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // Colorful synthetic video backdrop geometry for crisp visual contrast behind floating overlay.
                Circle()
                    .fill(Color(hex: "#F59E0B").opacity(0.55))
                    .frame(width: 110, height: 110)
                    .offset(x: -95, y: -35)

                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(hex: "#38BDF8").opacity(0.45))
                    .frame(width: 160, height: 84)
                    .offset(x: -70, y: 42)

                FloatingVideoOverlayView(
                    engine: engine,
                    session: session,
                    webView: nil,
                    isDark: true,
                    initialControlsVisible: true
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
private struct Phase62CompactWidthAuditView: View {
    let verticalEngine: BrowserEngine
    let verticalMusic: MusicController
    let compactEngine: BrowserEngine
    let compactMusic: MusicController
    @Bindable var verticalHostState: Phase61ShellHostState
    @Bindable var compactHostState: Phase61ShellHostState
    let fixedClockDate: Date

    var body: some View {
        VStack(spacing: 12) {
            Phase61VisualAuditShellHostView(
                engine: verticalEngine,
                musicController: verticalMusic,
                hostState: verticalHostState,
                fixedClockDate: fixedClockDate
            )
            .frame(width: 720, height: 304)
            .clipped()

            Phase61VisualAuditShellHostView(
                engine: compactEngine,
                musicController: compactMusic,
                hostState: compactHostState,
                fixedClockDate: fixedClockDate
            )
            .frame(width: 720, height: 304)
            .clipped()
        }
        .frame(width: 720, height: 620)
        .background(Color(hex: "#0D0E12"))
    }
}

@MainActor
private struct Phase62WideFloatingHUDAuditView: View {
    let engine: BrowserEngine
    let musicController: MusicController
    @Bindable var hostState: Phase61ShellHostState
    let session: FloatingVideoSession
    let fixedClockDate: Date

    var body: some View {
        ZStack {
            Phase61VisualAuditShellHostView(
                engine: engine,
                musicController: musicController,
                hostState: hostState,
                fixedClockDate: fixedClockDate
            )

            // Position the floating video HUD overlay inside the right-hand browser viewport area
            // so both the updated recovery banner (top) and floating HUD (bottom-right) render cleanly.
            FloatingVideoOverlayView(
                engine: engine,
                session: session,
                webView: nil,
                isDark: true,
                initialControlsVisible: true
            )
            .padding(.leading, 250)
            .padding(.top, 96)
        }
        .frame(width: 1440, height: 860)
    }
}

@MainActor
@Observable
private final class Phase61ShellHostState {
    var isCommandPalettePresented: Bool = false
    var commandPaletteOpensInNewTab: Bool = false
    var isSettingsPresented: Bool = false
    var isDownloadsPresented: Bool = false
    var isBookmarksPresented: Bool = false
    var isMusicPresented: Bool = false
    var addressFocusRequestID: UUID = UUID()
}

@MainActor
private struct Phase61ShellTestHostView: View {
    let engine: BrowserEngine
    let musicController: MusicController
    @Bindable var hostState: Phase61ShellHostState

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
final class Phase61VideoAndHardeningIntegrationTests: XCTestCase {
    private static let sharedDisposableSpaces: [BrowserSpace] = BrowserSpace.makeMultiSpaceDisposableTestSeeds()
    private static let sharedDisposableSpaceIDs: Set<UUID> = Set(sharedDisposableSpaces.map(\.id))
    private static var cachedMovingLandscapeMP4: Data?
    private static var cachedMovingPortraitMP4: Data?

    private var fixtures: FixtureEnvironment!
    private var testWindow: NSWindow?
    private var shellHostingView: NSHostingView<Phase61ShellTestHostView>?
    private var shellHostState: Phase61ShellHostState?
    private var activeEngines: [BrowserEngine] = []
    private var trackedMusicControllers: [MusicController] = []
    private var trackedDatabases: [BrowserDatabase] = []
    private var disposableSpaceIDs: [UUID] = []
    private var temporaryDirectories: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        fixtures = try await FixtureEnvironment.resolve()
        try await fixtures.resetAll()

        if Self.cachedMovingLandscapeMP4 == nil {
            Self.cachedMovingLandscapeMP4 = try await SyntheticMovingMP4Generator.generateMovingH264MP4(
                width: 320,
                height: 180,
                durationSeconds: 30,
                fps: 12
            )
        }
        if Self.cachedMovingPortraitMP4 == nil {
            Self.cachedMovingPortraitMP4 = try await SyntheticMovingMP4Generator.generateMovingH264MP4(
                width: 180,
                height: 320,
                durationSeconds: 6,
                fps: 12
            )
        }

        let landscapeData = try XCTUnwrap(Self.cachedMovingLandscapeMP4)
        let portraitData = try XCTUnwrap(Self.cachedMovingPortraitMP4)
        try await registerSyntheticMedia(named: "moving-16x9.mp4", data: landscapeData, on: fixtures.originA)
        try await registerSyntheticMedia(named: "moving-9x16.mp4", data: portraitData, on: fixtures.originA)

        activeEngines = []
        trackedMusicControllers = []
        trackedDatabases = []
        disposableSpaceIDs = []
        temporaryDirectories = []
    }

    override func tearDown() async throws {
        // Step 1: Detach hosted window views and close test window.
        testWindow?.makeFirstResponder(nil)
        testWindow?.contentView = nil
        testWindow?.close()
        testWindow = nil
        shellHostingView = nil
        shellHostState = nil

        // Step 2: Shut down all tracked MusicControllers cleanly.
        var controllersToShutdown = trackedMusicControllers
        trackedMusicControllers.removeAll()
        for controller in controllersToShutdown {
            controller.shutdown()
        }

        // Step 3: Clear website data ONLY for tracked persistent stores actually instantiated,
        // shut down engines, close engine storage, and remove only non-shared tracked stores.
        var enginesToTeardown = activeEngines
        activeEngines.removeAll()
        var nonSharedTrackedStoreIDs = Set<UUID>()
        for engine in enginesToTeardown {
            engine.dismissFloatingVideo(pauseSource: true)
            engine.onWebMediaSnapshot = nil
            engine.onWebMediaCleared = nil
            engine.onActiveBrowsingIdentityChanged = nil
            let trackedIDs = engine.registry.trackedPersistentStoreIdentifiers
            for spaceID in trackedIDs {
                await engine.clearWebsiteData(for: .space(spaceID))
                if !Self.sharedDisposableSpaceIDs.contains(spaceID) {
                    nonSharedTrackedStoreIDs.insert(spaceID)
                }
            }
            await engine.shutdownAndCloseStorage()
        }

        // Step 4: Remove any non-shared tracked disposable WKWebsiteDataStore identifiers.
        await drainMainRunLoop(milliseconds: 50)
        for storeID in nonSharedTrackedStoreIDs where !BrowserSpace.productionSeedIDs.contains(storeID) {
            try? await WKWebsiteDataStore.remove(forIdentifier: storeID)
        }
        disposableSpaceIDs.removeAll()

        // Step 5: Explicitly close every tracked BrowserDatabase.
        var databasesToClose = trackedDatabases
        trackedDatabases.removeAll()
        for db in databasesToClose {
            try? await db.closeStorage()
        }

        // Step 6: Release strong references and drain RunLoop so ARC & SQLite vnodes release completely.
        controllersToShutdown.removeAll()
        enginesToTeardown.removeAll()
        databasesToClose.removeAll()
        await drainMainRunLoop(milliseconds: 50)

        // Step 7: Only after all SQLite pools & WebKit resources are closed, remove temp directories.
        for dir in temporaryDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        temporaryDirectories.removeAll()

        fixtures?.tearDown()
        fixtures = nil
        try await super.tearDown()
    }

    // MARK: - Test 1: A112 Negative Control Detects Black & Frozen Surface Even While Time Advances

    func testA112NegativeControlDetectsBlackAndFrozenSurfaceEvenWhileTimeAdvances() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)

        let tab1ID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase61/youtube-realistic").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let webView = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: tab1ID, webView: webView, engine: engine)
        await pumpShellLayout(in: host, window: window)

        let diagPlaying = try await fetchVideoDiagnostics(in: webView)
        let visibleVideoRect = clampedSnapshotRect(diagPlaying.rect, inside: webView.bounds)

        // 1. Positive control: real moving bright video MUST report high non-black fraction and measurable motion.
        let movingMetrics = try await captureMovingVideoMetrics(in: webView, rect: visibleVideoRect, intervalMs: 350)
        XCTAssertGreaterThan(
            movingMetrics.nonBlackFraction,
            0.5,
            "Real bright moving video must be non-black (observed nonBlackFraction=\(movingMetrics.nonBlackFraction), meanLum=\(movingMetrics.meanLuminance))"
        )
        XCTAssertGreaterThan(
            movingMetrics.frameDelta,
            0.02,
            "Real moving video must produce measurable pixel motion across time (observed frameDelta=\(movingMetrics.frameDelta))"
        )

        // 2. Negative control A (Black player): occlude video with opaque black while playback & currentTime advance!
        let timeBeforeOcclude = (try await fetchVideoDiagnostics(in: webView)).currentTime
        _ = try await webView.evaluateJavaScript("window.setBlackOccluder(true)")
        await pumpShellLayout(in: host, window: window)

        let blackMetrics = try await captureMovingVideoMetrics(in: webView, rect: visibleVideoRect, intervalMs: 300)
        let diagAfterOcclude = try await fetchVideoDiagnostics(in: webView)
        XCTAssertFalse(diagAfterOcclude.paused, "Video must still be playing during black-occluder negative control")
        XCTAssertNotEqual(
            diagAfterOcclude.currentTime,
            timeBeforeOcclude,
            "Video currentTime must still advance while visually black"
        )
        XCTAssertLessThan(
            blackMetrics.nonBlackFraction,
            0.05,
            "A112 pixel verifier MUST detect a black surface even while currentTime advances (observed \(blackMetrics.nonBlackFraction))"
        )

        // 3. Negative control B (Frozen frame): remove black occluder and pause video -> detects frozen pixels!
        _ = try await webView.evaluateJavaScript("window.setBlackOccluder(false)")
        _ = try await webView.evaluateJavaScript("window.pausePrimaryVideo()")
        await pumpShellLayout(in: host, window: window)
        try await waitUntilAsync(timeout: 5.0, description: "video pauses for frozen-frame negative control") {
            let d = try await self.fetchVideoDiagnostics(in: webView)
            return d.paused
        }

        let frozenMetrics = try await captureMovingVideoMetrics(in: webView, rect: visibleVideoRect, intervalMs: 350)
        XCTAssertGreaterThan(frozenMetrics.nonBlackFraction, 0.5, "Paused bright video frame should remain visible")
        XCTAssertLessThan(
            frozenMetrics.frameDelta,
            0.005,
            "A112 pixel verifier MUST detect a frozen frame when playback is paused (observed frameDelta=\(frozenMetrics.frameDelta))"
        )
    }

    // MARK: - Test 2: A107/A108/A111/A112 YouTube-Realistic Floating & Return Preserves Moving Pixels & Zero Detachment

    func testA107A108A111A112YouTubeRealisticFloatingAndReturnPreservesMovingPixelsAndZeroDetachment() async throws {
        let tempRoot = try makeTempDirectory(prefix: "p61-yt-realistic-floating")
        let db = try makeTrackedDatabase(at: tempRoot.appendingPathComponent("sequoia.sqlite"))
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID, storage: db)
        await engine.persistSessionNow()

        try await fixtures.originA.resetStats()
        let tab1ID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase61/youtube-realistic").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let originalWebView = try XCTUnwrap(engine.activeWebView)
        let initialToken = try await evaluateString("window.__loadToken", in: originalWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: tab1ID, webView: originalWebView, engine: engine)
        await pumpShellLayout(in: host, window: window)

        // 1. Verify moving bright pixels inline BEFORE floating.
        let inlineDiag = try await fetchVideoDiagnostics(in: originalWebView)
        let inlineRect = clampedSnapshotRect(inlineDiag.rect, inside: originalWebView.bounds)
        let inlineMetrics = try await captureMovingVideoMetrics(in: originalWebView, rect: inlineRect, intervalMs: 350)
        XCTAssertGreaterThan(inlineMetrics.nonBlackFraction, 0.5, "Inline video must render bright pixels")
        XCTAssertGreaterThan(inlineMetrics.frameDelta, 0.02, "Inline video must render moving frames")

        // 2. Switch to Tab 2 -> floating activates on the EXACT same live WKWebView with zero detachment & moving pixels!
        let tab2 = engine.openNewTab(in: .space(spaceID), url: fixtures.originA.url(for: "/page-a"), activate: true)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")
        await pumpShellLayout(in: host, window: window)

        XCTAssertEqual(engine.activeTabID, tab2.id)
        XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, tab1ID)
        XCTAssertTrue(engine.floatingVideoWebView === originalWebView, "Floating player must reuse exact WKWebView")
        XCTAssertTrue(originalWebView.window === window, "Floating WKWebView must remain attached to the live NSWindow")
        XCTAssertNotNil(originalWebView.superview, "Floating WKWebView must remain mounted in superview")
        XCTAssertEqual(engine.registry.loadCount(for: tab1ID), 1)

        try await waitUntilAsync(timeout: 5.0, description: "floating CSS applied on realistic YouTube DOM") {
            let d = try await self.fetchVideoDiagnostics(in: originalWebView)
            return d.floatingAttr && d.hasFloatingStyle && d.hasActiveClass && !d.paused
        }

        // A117: Confirm loopback YouTube fixture targets #movie_player container (NOT bare <video>).
        let floatingContainerRaw = try await originalWebView.evaluateJavaScript(
            """
            (() => {
              const player = document.getElementById('movie_player');
              const video = document.getElementById('primary-video');
              return {
                moviePlayerTarget: player ? player.getAttribute('data-sequoia-floating-target') : null,
                videoTarget: video ? video.getAttribute('data-sequoia-floating-target') : null
              };
            })()
            """
        )
        let floatingContainerDict = try XCTUnwrap(floatingContainerRaw as? [String: Any])
        XCTAssertEqual(
            floatingContainerDict["moviePlayerTarget"] as? String,
            "1",
            "A117: Loopback YouTube fixture must target #movie_player with data-sequoia-floating-target='1'"
        )
        let bareVideoTarget = floatingContainerDict["videoTarget"]
        XCTAssertTrue(
            bareVideoTarget == nil || bareVideoTarget is NSNull,
            "A117: #primary-video must NOT receive data-sequoia-floating-target when #movie_player is targeted (got \(String(describing: bareVideoTarget)))"
        )

        // Capture real pixels on the floating WKWebView (catches A107/A111 black-square regressions!).
        let floatingMetrics = try await captureMovingVideoMetrics(in: originalWebView, rect: nil, intervalMs: 350)
        XCTAssertGreaterThan(
            floatingMetrics.nonBlackFraction,
            0.5,
            "Floating YouTube-realistic WKWebView must render bright video pixels, NOT a black square (observed \(floatingMetrics.nonBlackFraction))"
        )
        XCTAssertGreaterThan(
            floatingMetrics.frameDelta,
            0.02,
            "Floating YouTube-realistic WKWebView must render moving video frames (observed frameDelta=\(floatingMetrics.frameDelta))"
        )

        // 3. Switch across 10 other tabs in the same Space -> continuous floating, zero detachment, zero reloads.
        for idx in 0..<10 {
            let path = (idx % 2 == 0) ? "/page-b" : "/find-page"
            _ = engine.openNewTab(in: .space(spaceID), url: fixtures.originA.url(for: path), activate: true)
            await pumpShellLayout(in: host, window: window)
            XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, tab1ID)
            XCTAssertTrue(engine.floatingVideoWebView === originalWebView)
            XCTAssertTrue(originalWebView.window === window)
            XCTAssertNotNil(originalWebView.superview)
            XCTAssertEqual(engine.registry.loadCount(for: tab1ID), 1)
        }

        // 4. Return to YouTube tab -> zero detachment, clean CSS exit, moving pixels visible, page 100% interactive (A108).
        engine.returnToFloatingVideoSourceTab()
        await pumpShellLayout(in: host, window: window)

        XCTAssertNil(engine.floatingVideoSession)
        XCTAssertEqual(engine.activeTabID, tab1ID)
        XCTAssertTrue(engine.activeWebView === originalWebView)
        XCTAssertTrue(originalWebView.window === window)
        XCTAssertNotNil(originalWebView.superview)
        XCTAssertEqual(engine.registry.loadCount(for: tab1ID), 1)

        try await waitUntilAsync(timeout: 5.0, description: "floating CSS cleaned up cleanly on return") {
            let d = try await self.fetchVideoDiagnostics(in: originalWebView)
            return !d.hasFloatingStyle && !d.hasActiveClass && !d.floatingAttr && !d.paused
        }

        // A117: Confirm #movie_player cleared floating attribute and #primary-video's inline left/top survived verbatim.
        let restoredContainerRaw = try await originalWebView.evaluateJavaScript(
            """
            (() => {
              const player = document.getElementById('movie_player');
              const video = document.getElementById('primary-video');
              return {
                moviePlayerTarget: player ? player.getAttribute('data-sequoia-floating-target') : null,
                videoLeft: video ? video.style.left : '',
                videoTop: video ? video.style.top : ''
              };
            })()
            """
        )
        let restoredContainerDict = try XCTUnwrap(restoredContainerRaw as? [String: Any])
        let restoredPlayerTarget = restoredContainerDict["moviePlayerTarget"]
        XCTAssertTrue(
            restoredPlayerTarget == nil || restoredPlayerTarget is NSNull,
            "A117: #movie_player must clear data-sequoia-floating-target on return (got \(String(describing: restoredPlayerTarget)))"
        )
        XCTAssertEqual(
            restoredContainerDict["videoLeft"] as? String,
            "140px",
            "A117: #primary-video original inline style.left='140px' must remain preserved after floating exit"
        )
        XCTAssertEqual(
            restoredContainerDict["videoTop"] as? String,
            "80px",
            "A117: #primary-video original inline style.top='80px' must remain preserved after floating exit"
        )

        let returnDiag = try await fetchVideoDiagnostics(in: originalWebView)
        let returnRect = clampedSnapshotRect(returnDiag.rect, inside: originalWebView.bounds)
        let returnMetrics = try await captureMovingVideoMetrics(in: originalWebView, rect: returnRect, intervalMs: 350)
        XCTAssertGreaterThan(returnMetrics.nonBlackFraction, 0.5, "Returned inline video must stay bright & visible")
        XCTAssertGreaterThan(returnMetrics.frameDelta, 0.02, "Returned inline video must continue moving")

        // Verify page interactivity after floating exit (A108).
        _ = try await originalWebView.evaluateJavaScript("document.getElementById('page-click-counter').click(); true")
        let afterClickDiag = try await fetchVideoDiagnostics(in: originalWebView)
        XCTAssertEqual(afterClickDiag.clickCount, 1, "Page controls must remain 100% interactive after floating exit")

        let finalToken = try await evaluateString("window.__loadToken", in: originalWebView)
        XCTAssertEqual(finalToken, initialToken)
        let stats = try await fixtures.originA.fetchStats()
        XCTAssertEqual(stats.requestCount(forPath: "/phase61/youtube-realistic"), 1)
    }

    // MARK: - Test 3: A109/A110 Ordered Floating -> Fullscreen & Background System PiP Window Attachment

    func testA109A110OrderedFloatingFullscreenAndBackgroundSystemPiPWindowAttachment() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)

        let tab1ID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase61/youtube-realistic").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let originalWebView = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: tab1ID, webView: originalWebView, engine: engine)

        let tab2 = engine.openNewTab(in: .space(spaceID), url: fixtures.originA.url(for: "/page-a"), activate: true)
        await pumpShellLayout(in: host, window: window)
        XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, tab1ID)

        // 1. A109: Requesting fullscreen from floating exits floating CSS cleanly before requesting fullscreen,
        //    and handles BOTH real outcomes cleanly:
        //    (a) Real macOS element fullscreen entered (`fullscreenState != .notInFullscreen`) -> verify A109 Hard
        //        Fullscreen Guard protects `originalWebView` across tab switch & shell layout, then exit cleanly and
        //        verify reattachment to `window`.
        //    (b) WebKit declined fullscreen without a trusted user gesture -> verify `originalWebView` stays
        //        attached to `window` with zero black orphan state and honest `floatingVideoStatusNotice`.
        engine.requestFloatingVideoFullscreen()
        await pumpShellLayout(in: host, window: window)

        XCTAssertNil(engine.floatingVideoSession, "Floating session must exit before fullscreen transition")
        XCTAssertEqual(engine.activeTabID, tab1ID)
        XCTAssertNotNil(originalWebView.window, "WKWebView must remain attached to an NSWindow during/after fullscreen request")
        XCTAssertNotNil(originalWebView.superview)

        try await waitUntilAsync(timeout: 5.0, description: "floating CSS removed before fullscreen") {
            let d = try await self.fetchVideoDiagnostics(in: originalWebView)
            return !d.hasFloatingStyle && !d.hasActiveClass && !d.floatingAttr
        }

        // Wait briefly for the async fullscreen command & macOS fullscreen state transition to settle.
        await drainMainRunLoop(milliseconds: 250)
        await pumpShellLayout(in: host, window: window)

        if originalWebView.fullscreenState != .notInFullscreen {
            // Real macOS element fullscreen entered: verify A109 Hard Fullscreen Guard prevents tab switch
            // and shell layout passes from ripping the fullscreen WKWebView out of WebKit's fullscreen window.
            let fullscreenWindow = originalWebView.window
            XCTAssertNotNil(fullscreenWindow, "Fullscreen WKWebView must remain hosted in WebKit's fullscreen window")

            engine.selectTab(id: tab2.id)
            await pumpShellLayout(in: host, window: window)

            XCTAssertNotEqual(
                originalWebView.fullscreenState,
                .notInFullscreen,
                "A109 Hard Fullscreen Guard must protect a fullscreen WKWebView from being ripped out on tab switch"
            )
            XCTAssertTrue(
                originalWebView.window === fullscreenWindow,
                "A109 Hard Fullscreen Guard must keep fullscreen WKWebView inside WebKit's fullscreen window"
            )

            // Exit fullscreen cleanly and wait until WKWebView returns to our host NSWindow.
            engine.selectTab(id: tab1ID)
            _ = await engine.sendMediaCommandAsync(.exitFullscreen, to: tab1ID)
            await originalWebView.closeAllMediaPresentations()
            await pumpShellLayout(in: host, window: window)

            try await waitUntilAsync(timeout: 5.0, description: "WKWebView exits fullscreen and reattaches to host NSWindow") {
                await self.pumpShellLayout(in: host, window: window)
                return originalWebView.fullscreenState == .notInFullscreen && originalWebView.window === window
            }

            XCTAssertEqual(originalWebView.fullscreenState, .notInFullscreen)
            XCTAssertTrue(originalWebView.window === window, "WKWebView must reattach cleanly to host NSWindow after exiting fullscreen")
            XCTAssertNotNil(originalWebView.superview)

            // Ensure playback is active again in case closeAllMediaPresentations() paused the media element.
            let postExitDiag = try await fetchVideoDiagnostics(in: originalWebView)
            if postExitDiag.paused {
                try await startPrimaryVideoAndWaitForCandidate(tabID: tab1ID, webView: originalWebView, engine: engine)
            }
        } else {
            // WebKit declined fullscreen without a trusted user gesture: must remain attached with zero orphan state.
            XCTAssertTrue(originalWebView.window === window, "WKWebView must remain attached to host NSWindow when fullscreen is declined")
            XCTAssertNotNil(originalWebView.superview)
            if let notice = engine.floatingVideoStatusNotice {
                XCTAssertFalse(notice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }

        // 2. A110: Native System PiP active on Tab 1 -> switch to Tab 2 -> backgroundSystemPiPWebView keeps WKWebView attached to NSWindow!
        let originString = fixtures.originA.baseURL.absoluteString.lowercased()
        let pipSnapshot = WebMediaSnapshot(
            tabID: tab1ID,
            identity: .space(spaceID),
            documentGeneration: 2,
            origin: originString,
            title: "Sequoia Realistic YouTube Video",
            isPlaying: true,
            isMuted: false,
            volume: 0.01,
            currentTime: 1.5,
            duration: 6.0,
            isLive: false,
            hasVideo: true,
            videoWidth: 320,
            videoHeight: 180,
            isPrimaryCandidate: true,
            isSystemPiP: true,
            isUserInitiated: true,
            canControl: true
        )
        engine.handleValidatedMediaSnapshot(pipSnapshot)
        engine.selectTab(id: tab2.id)
        await pumpShellLayout(in: host, window: window)

        XCTAssertNil(engine.floatingVideoSession, "Must not show duplicate floating overlay while System PiP is active")
        XCTAssertTrue(
            engine.backgroundSystemPiPWebView === originalWebView,
            "backgroundSystemPiPWebView must track Tab 1's live WKWebView while viewing Tab 2"
        )
        XCTAssertTrue(
            originalWebView.window === window,
            "System PiP source WKWebView must NEVER detach from its NSWindow when switching tabs (A110)"
        )
        XCTAssertNotNil(originalWebView.superview)

        // Return to Tab 1 and exit System PiP -> full-bleed visible and moving pixels intact.
        let inlineResumeSnapshot = WebMediaSnapshot(
            tabID: tab1ID,
            identity: .space(spaceID),
            documentGeneration: 2,
            origin: originString,
            title: "Sequoia Realistic YouTube Video",
            isPlaying: true,
            isMuted: false,
            volume: 0.01,
            currentTime: 2.0,
            duration: 6.0,
            isLive: false,
            hasVideo: true,
            videoWidth: 320,
            videoHeight: 180,
            isPrimaryCandidate: true,
            isSystemPiP: false,
            isUserInitiated: true,
            canControl: true
        )
        engine.selectTab(id: tab1ID)
        engine.handleValidatedMediaSnapshot(inlineResumeSnapshot)
        await pumpShellLayout(in: host, window: window)

        XCTAssertTrue(engine.activeWebView === originalWebView)
        XCTAssertTrue(originalWebView.window === window)
        XCTAssertNil(engine.backgroundSystemPiPWebView)

        let resumedDiag = try await fetchVideoDiagnostics(in: originalWebView)
        let resumedRect = clampedSnapshotRect(resumedDiag.rect, inside: originalWebView.bounds)
        let resumedMetrics = try await captureMovingVideoMetrics(in: originalWebView, rect: resumedRect, intervalMs: 350)
        XCTAssertGreaterThan(resumedMetrics.nonBlackFraction, 0.5)
        XCTAssertGreaterThan(resumedMetrics.frameDelta, 0.02, "Returning from System PiP must preserve live moving video pixels")
    }

    // MARK: - Test 4: A92/A93/A94/A98/A99 Integrated Hardening Canaries

    func testA92A93A94A98A99IntegratedCanaries() async throws {
        let tempRoot = try makeTempDirectory(prefix: "p61-integrated-canaries")
        let db = try makeTrackedDatabase(at: tempRoot.appendingPathComponent("sequoia.sqlite"))
        let spaces = Self.sharedDisposableSpaces
        let spaceAID = spaces[0].id
        let (engine, music, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceAID, storage: db)
        await engine.persistSessionNow()

        // --- A92: Private Media Canary Hidden Immediately When Switching to Normal Space ---
        let canaryTitle = "CANARY_P61_PRIV_VIDEO"
        let privVideoTab = engine.openNewPrivateTab(
            url: fixtures.originA.url(for: "/phase61/youtube-realistic?title=\(canaryTitle)")
        )
        music.setAuthorizedBrowsingIdentity(privVideoTab.identity)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let privWebView = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: privVideoTab.id, webView: privWebView, engine: engine)
        try await waitUntil(timeout: 5.0, description: "private video snapshot visible while in Private session") {
            music.activeWebMedia?.tabID == privVideoTab.id
        }
        XCTAssertFalse(music.isNowPlayingPublished)

        // Switch to Normal Space A while Private session remains open -> MusicController MUST purge private metadata immediately!
        engine.selectSpace(id: spaceAID)
        music.setAuthorizedBrowsingIdentity(.space(spaceAID))
        await pumpShellLayout(in: host, window: window)

        XCTAssertNil(music.activeWebMedia, "Private media must not be activeWebMedia when viewing Normal Space")
        XCTAssertFalse(
            music.orderedWebMediaTabs.contains(where: \.isPrivate),
            "orderedWebMediaTabs must exclude Private tabs when viewing Normal Space"
        )
        XCTAssertFalse(music.displayTitle.contains(canaryTitle))
        XCTAssertFalse(music.displayArtist.contains("127.0.0.1"))
        XCTAssertFalse(music.isNowPlayingPublished)

        // Close Private session -> private snapshots purged completely.
        engine.closeActivePrivateSession()
        await drainMainRunLoop(milliseconds: 80)
        XCTAssertNil(engine.webMediaSnapshots[privVideoTab.id])

        // --- A93: Dirty Form Protection (Stay on Page Preserves Live DOM, Leave Page Closes Cleanly) ---
        let dirtyTab = engine.openNewTab(
            in: .space(spaceAID),
            url: fixtures.originA.url(for: "/phase61/dirty-form"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/dirty-form")

        let dirtyWebView = try XCTUnwrap(engine.activeWebView)
        let draftText = "Unsaved Sequoia Draft A93"
        _ = try await dirtyWebView.evaluateJavaScript("window.typeDraft('\(draftText)', 'Phase 6.1 notes')")
        try await waitUntil(timeout: 5.0, description: "dirty form state recorded for tab") {
            engine.tabStore.tab(withID: dirtyTab.id)?.hasUnsavedChanges == true
        }

        engine.requestCloseTab(id: dirtyTab.id)
        XCTAssertNotNil(engine.pendingUnsavedWorkPrompt, "Closing dirty form tab must prompt for confirmation (A93)")

        // Cancel ("Stay on Page") -> tab stays open with exact same live WKWebView & intact typed text!
        engine.cancelPendingUnsavedWorkAction()
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        XCTAssertNotNil(engine.tabStore.tab(withID: dirtyTab.id))
        XCTAssertTrue(engine.activeWebView === dirtyWebView)
        let savedDraftRaw = try await dirtyWebView.evaluateJavaScript("window.getDraftValues().input")
        XCTAssertEqual(savedDraftRaw as? String, draftText, "Cancelling close must preserve typed DOM input verbatim")

        // Confirm ("Leave Page") -> closes tab cleanly.
        engine.requestCloseTab(id: dirtyTab.id)
        XCTAssertNotNil(engine.pendingUnsavedWorkPrompt)
        engine.confirmPendingUnsavedWorkAction()
        try await waitUntil(timeout: 5.0, description: "confirmed dirty tab closes cleanly") {
            !engine.tabs.contains(where: { $0.id == dirtyTab.id }) && engine.pendingUnsavedWorkPrompt == nil
        }

        // --- A98 / A99: Hibernation Evicts Verified-Idle Normal Tab Only; Protects Private & Playing Media ---
        let idleNormalTab = engine.openNewTab(
            in: .space(spaceAID),
            url: fixtures.originA.url(for: "/page-a"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")

        let idlePrivateTab = engine.openNewPrivateTab(url: fixtures.originA.url(for: "/page-b"))
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-b")

        let mediaNormalTab = engine.openNewTab(
            in: .space(spaceAID),
            url: fixtures.originA.url(for: "/phase61/youtube-realistic"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")
        let mediaView = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: mediaNormalTab.id, webView: mediaView, engine: engine)

        // Explicit opt-in threshold (A114 default is .off) before running hibernation sweep.
        engine.updateTabHibernationThreshold(.fifteenMinutes)
        let futureDate = Date().addingTimeInterval(25 * 60)
        let sweptIDs = engine.runSafeTabHibernationSweep(
            now: futureDate,
            autoEvictionEnabled: true,
            verifiedIdleTabs: [idleNormalTab.id, idlePrivateTab.id, mediaNormalTab.id]
        )

        XCTAssertEqual(sweptIDs, [idleNormalTab.id], "ONLY verified-idle normal background tab may hibernate")

        let hibernatedNormal = try XCTUnwrap(engine.tabStore.tab(withID: idleNormalTab.id))
        XCTAssertTrue(hibernatedNormal.isHibernated)
        XCTAssertTrue(hibernatedNormal.isPendingLazyLoad)
        XCTAssertNil(engine.registry.existingWebView(for: idleNormalTab.id))

        let preservedPrivate = try XCTUnwrap(engine.tabStore.tab(withID: idlePrivateTab.id))
        XCTAssertTrue(preservedPrivate.identity.isPrivate)
        XCTAssertFalse(preservedPrivate.isHibernated, "Private tabs must NEVER be hibernated (A98/A99)")
        XCTAssertNotNil(engine.registry.existingWebView(for: idlePrivateTab.id))

        XCTAssertNotNil(engine.registry.existingWebView(for: mediaNormalTab.id))

        // Selecting hibernated normal tab cleanly lazy-restores and clears isHibernated.
        engine.selectTab(id: idleNormalTab.id)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")
        XCTAssertFalse(engine.activeTab.isHibernated)
        XCTAssertFalse(engine.activeTab.isPendingLazyLoad)
        XCTAssertNotNil(engine.activeWebView)

        engine.closeActivePrivateSession()
    }

    // MARK: - Test 5: A101 Single-Stage 50 & 100 Rapid Resident Tab-Switch Benchmarks

    func testA101SingleStageFiftyAndHundredResidentTabSwitchBenchmarks() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)

        let paths = ["/page-a", "/page-b", "/", "/find-page", "/storage", "/echo-ua"]
        var tabIDs: [UUID] = []
        tabIDs.reserveCapacity(paths.count)

        for (idx, path) in paths.enumerated() {
            let url = fixtures.originA.url(for: path)
            if idx == 0 {
                engine.navigate(input: url.absoluteString)
                tabIDs.append(engine.activeTabID)
            } else {
                let tab = engine.openNewTab(in: .space(spaceID), url: url, activate: true)
                tabIDs.append(tab.id)
            }
            await pumpShellLayout(in: host, window: window)
            try await waitForNavigation(on: engine, expectedPercentEncodedPath: path)
        }

        XCTAssertEqual(engine.registry.liveWebViewCount, 6)
        let weakRefs: [Phase61WeakRef<WKWebView>] = autoreleasepool {
            tabIDs.compactMap { engine.registry.existingWebView(for: $0).map { Phase61WeakRef($0) } }
        }
        XCTAssertEqual(weakRefs.count, 6)

        // 6 warm-up switches excluded from measurements.
        for i in 0..<6 {
            autoreleasepool {
                engine.selectTab(id: tabIDs[i % tabIDs.count])
                host.needsLayout = true
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
            }
        }

        let refreshHz = window.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 0

        func runBench(iterations: Int, tag: String) {
            let clock = ContinuousClock()
            var samplesMs: [Double] = []
            samplesMs.reserveCapacity(iterations)

            for i in 0..<iterations {
                let targetID = tabIDs[(i + 1) % tabIDs.count]
                let start = clock.now
                autoreleasepool {
                    engine.selectTab(id: targetID)
                    host.needsLayout = true
                    window.layoutIfNeeded()
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    CATransaction.flush()
                }
                samplesMs.append(Self.durationMilliseconds(start.duration(to: clock.now)))
            }

            var extraReloads = 0
            for tabID in tabIDs {
                let loads = engine.registry.loadCount(for: tabID)
                if loads > 1 { extraReloads += (loads - 1) }
                XCTAssertEqual(loads, 1, "\(tag): resident tab switch must never trigger a reload")
            }

            let sorted = samplesMs.sorted()
            let median = Self.percentile(0.50, sortedValues: sorted)
            let p95 = Self.percentile(0.95, sortedValues: sorted)
            let worst = sorted.last ?? 0
            print(
                String(
                    format: "%@ count=%d reloads=%d refresh_hz=%d median_ms=%.2f p95_ms=%.2f worst_ms=%.2f",
                    tag,
                    sorted.count,
                    extraReloads,
                    refreshHz,
                    median,
                    p95,
                    worst
                )
            )
        }

        runBench(iterations: 50, tag: "BENCHMARK_P61_TAB_SWITCH_50")
        runBench(iterations: 100, tag: "BENCHMARK_P61_TAB_SWITCH_100")

        // Close all 6 resident tabs and prove zero leaked WKWebViews.
        autoreleasepool {
            for tabID in tabIDs {
                engine.closeTab(id: tabID)
            }
        }
        await pumpAndDrainRelease(in: host, window: window)

        XCTAssertEqual(engine.registry.liveWebViewCount, 0)
        try await waitUntilAsync(timeout: 6.0, description: "all 6 benchmark WKWebViews deallocate cleanly") {
            await self.pumpAndDrainRelease(in: host, window: window)
            return weakRefs.allSatisfy { $0.value == nil }
        }
    }

    // MARK: - Test 6: Phase 6.1 Extended Video Matrix Coverage (V24/V25/V33/V35-V37/V39/V42-V43/V51-V52/V56-V57)

    func testPhase61ExtendedVideoMatrixCoverage() async throws {
        let spaces = Self.sharedDisposableSpaces
        let spaceID = spaces[0].id
        let (engine, _, host, window) = makeHostedShell(spaces: spaces, activeSpaceID: spaceID)

        // V24 / V25: Two video tabs — Tab 1 trusted playback floats on switch to Tab 2;
        // Tab 2 untrusted `?autoplayUnmuted=1` MUST NOT steal floating ownership;
        // trusted playback on Tab 2 transfers ownership cleanly when switching to Tab 3.
        let tab1ID = engine.activeTabID
        engine.navigate(input: fixtures.originA.url(for: "/phase61/youtube-realistic").absoluteString)
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let tab1WebView = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: tab1ID, webView: tab1WebView, engine: engine)

        let tab2 = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase61/youtube-realistic?autoplayUnmuted=1"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")
        await drainMainRunLoop(milliseconds: 300)

        XCTAssertEqual(
            engine.floatingVideoSession?.sourceTabID,
            tab1ID,
            "V24: Switching to Tab 2 must float Tab 1's trusted playing video"
        )
        XCTAssertTrue(engine.floatingVideoWebView === tab1WebView)

        let tab3 = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/page-a"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/page-a")

        XCTAssertNotEqual(
            engine.floatingVideoSession?.sourceTabID,
            tab2.id,
            "V25: Untrusted ?autoplayUnmuted=1 on Tab 2 must NEVER steal floating ownership"
        )
        XCTAssertEqual(
            engine.floatingVideoSession?.sourceTabID,
            tab1ID,
            "V25: Tab 1 must retain floating ownership when Tab 2 only has untrusted autoplay"
        )

        // Start trusted playback on Tab 2 and switch to Tab 3 -> floating ownership transfers to Tab 2.
        engine.selectTab(id: tab2.id)
        await pumpShellLayout(in: host, window: window)
        let tab2WebView = try XCTUnwrap(engine.activeWebView)
        _ = try await tab2WebView.evaluateJavaScript(
            "(() => { const v = document.getElementById('primary-video'); if (v) v.dataset.sequoiaTestPlay = '1'; return Boolean(v); })()"
        )
        try await startPrimaryVideoAndWaitForCandidate(tabID: tab2.id, webView: tab2WebView, engine: engine)

        engine.selectTab(id: tab3.id)
        await pumpShellLayout(in: host, window: window)
        XCTAssertEqual(
            engine.floatingVideoSession?.sourceTabID,
            tab2.id,
            "V24/V25: Trusted playback on Tab 2 must transfer floating ownership upon switching to Tab 3"
        )
        XCTAssertTrue(engine.floatingVideoWebView === tab2WebView)

        // Close Tab 2 cleanly and return to Tab 1 for V35/V36/V37/V42/V43/V56/V57.
        engine.closeTab(id: tab2.id)
        engine.selectTab(id: tab1ID)
        await pumpShellLayout(in: host, window: window)
        let preStateDiag = try await fetchVideoDiagnostics(in: tab1WebView)
        if preStateDiag.paused {
            try await startPrimaryVideoAndWaitForCandidate(tabID: tab1ID, webView: tab1WebView, engine: engine)
        }

        // V35 / V36 / V37: playbackRate (1.5), volume (0.42), and muted state survive inline -> floating -> return.
        _ = try await tab1WebView.evaluateJavaScript(
            "(() => { const v = document.getElementById('primary-video'); v.playbackRate = 1.5; v.volume = 0.42; v.muted = false; return true; })()"
        )
        let inlineProps = try await fetchPlaybackProperties(in: tab1WebView)
        XCTAssertEqual(inlineProps.playbackRate, 1.5, accuracy: 0.01)
        XCTAssertEqual(inlineProps.volume, 0.42, accuracy: 0.02)
        XCTAssertFalse(inlineProps.muted)

        engine.selectTab(id: tab3.id)
        await pumpShellLayout(in: host, window: window)
        XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, tab1ID)
        XCTAssertTrue(engine.floatingVideoWebView === tab1WebView)

        let floatingProps = try await fetchPlaybackProperties(in: tab1WebView)
        XCTAssertEqual(floatingProps.playbackRate, 1.5, accuracy: 0.01, "V35: playbackRate must survive inline -> floating")
        XCTAssertEqual(floatingProps.volume, 0.42, accuracy: 0.02, "V36: volume must survive inline -> floating")
        XCTAssertFalse(floatingProps.muted, "V37: muted state must survive inline -> floating")

        engine.toggleFloatingVideoMute()
        try await waitUntilAsync(timeout: 4.0, description: "V37 mute applied while floating") {
            let props = try await self.fetchPlaybackProperties(in: tab1WebView)
            return props.muted
        }
        engine.toggleFloatingVideoMute()
        try await waitUntilAsync(timeout: 4.0, description: "V37 unmute restored while floating") {
            let props = try await self.fetchPlaybackProperties(in: tab1WebView)
            return !props.muted
        }

        engine.returnToFloatingVideoSourceTab()
        await pumpShellLayout(in: host, window: window)
        XCTAssertNil(engine.floatingVideoSession)
        XCTAssertTrue(engine.activeWebView === tab1WebView)

        let returnedProps = try await fetchPlaybackProperties(in: tab1WebView)
        XCTAssertEqual(returnedProps.playbackRate, 1.5, accuracy: 0.01, "V35: playbackRate must survive floating -> return")
        XCTAssertEqual(returnedProps.volume, 0.42, accuracy: 0.02, "V36: volume must survive floating -> return")
        XCTAssertFalse(returnedProps.muted, "V37: muted state must survive floating -> return")

        // V42 / V43: All 3 layouts + sidebar collapse toggle during active playback -> 0 reloads, same WKWebView, bright frames.
        let loadTokenBefore = try await evaluateString("window.__loadToken", in: tab1WebView)
        let loadCountBefore = engine.registry.loadCount(for: tab1ID)
        let statsBeforeLayouts = try await fixtures.originA.fetchStats()
        let requestsBeforeLayouts = statsBeforeLayouts.requestCount(forPath: "/phase61/youtube-realistic")

        engine.toggleSidebarCollapsed()
        await pumpShellLayout(in: host, window: window)
        XCTAssertTrue(engine.settings.sidebarCollapsed, "V43: Sidebar collapse toggle must collapse vertical sidebar")
        engine.toggleSidebarCollapsed()
        await pumpShellLayout(in: host, window: window)
        XCTAssertFalse(engine.settings.sidebarCollapsed, "V43: Second sidebar toggle must restore sidebar")

        for arch in [TabArchitecture.compactTop, .classicTop, .verticalSidebar] {
            engine.setTabArchitecture(arch)
            await pumpShellLayout(in: host, window: window)
            XCTAssertTrue(engine.activeWebView === tab1WebView, "V42: Layout \(arch.rawValue) must preserve live WKWebView")
            XCTAssertTrue(tab1WebView.window === window, "V42: Layout \(arch.rawValue) must keep WKWebView attached to window")
        }

        let loadTokenAfter = try await evaluateString("window.__loadToken", in: tab1WebView)
        let statsAfterLayouts = try await fixtures.originA.fetchStats()
        XCTAssertEqual(loadTokenAfter, loadTokenBefore, "V42/V43: Layout and sidebar toggles must never reload active video")
        XCTAssertEqual(engine.registry.loadCount(for: tab1ID), loadCountBefore)
        XCTAssertEqual(statsAfterLayouts.requestCount(forPath: "/phase61/youtube-realistic"), requestsBeforeLayouts)

        let postLayoutDiag = try await fetchVideoDiagnostics(in: tab1WebView)
        let postLayoutRect = clampedSnapshotRect(postLayoutDiag.rect, inside: tab1WebView.bounds)
        let postLayoutMetrics = try await captureMovingVideoMetrics(in: tab1WebView, rect: postLayoutRect, intervalMs: 300)
        XCTAssertGreaterThan(postLayoutMetrics.nonBlackFraction, 0.5, "V42/V43: Video frames must remain bright after layout transitions")

        // V56 / V57: Interactivity & scroll on Tab 1 after floating return + Tab 3 responsiveness.
        engine.selectTab(id: tab3.id)
        await pumpShellLayout(in: host, window: window)
        XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, tab1ID)
        engine.returnToFloatingVideoSourceTab()
        await pumpShellLayout(in: host, window: window)
        try await waitUntilAsync(timeout: 4.0, description: "V56 floating CSS cleared after return") {
            let d = try await self.fetchVideoDiagnostics(in: tab1WebView)
            return !d.hasFloatingStyle && !d.floatingAttr
        }

        let clicksBefore = (try await fetchVideoDiagnostics(in: tab1WebView)).clickCount
        _ = try await tab1WebView.evaluateJavaScript("document.getElementById('page-click-counter').click(); true")
        let clicksAfter = (try await fetchVideoDiagnostics(in: tab1WebView)).clickCount
        XCTAssertEqual(clicksAfter, clicksBefore + 1, "V56: Page button click must work after exiting floating mode")

        let scrollYRaw = try await tab1WebView.evaluateJavaScript(
            """
            (() => {
              let spacer = document.getElementById('v56-scroll-spacer');
              if (!spacer) {
                spacer = document.createElement('div');
                spacer.id = 'v56-scroll-spacer';
                spacer.style.height = '1800px';
                document.body.appendChild(spacer);
              }
              window.scrollTo(0, 240);
              return window.scrollY;
            })()
            """
        )
        let scrollY = (scrollYRaw as? NSNumber)?.doubleValue ?? 0
        XCTAssertGreaterThan(scrollY, 0, "V56: Page scrolling must work cleanly after exiting floating mode")

        engine.selectTab(id: tab3.id)
        await pumpShellLayout(in: host, window: window)
        let tab3WebView = try XCTUnwrap(engine.activeWebView)
        let tab3Title = try await evaluateString("document.title", in: tab3WebView)
        XCTAssertFalse(tab3Title.isEmpty, "V57: Adjacent tab must remain fully responsive")

        // V33: Portrait 9:16 video preserves portrait aspect ratio (height > width, no stretching) within viewport.
        let portraitTab = engine.openNewTab(
            in: .space(spaceID),
            url: fixtures.originA.url(for: "/phase61/youtube-realistic?portrait=1"),
            activate: true
        )
        await pumpShellLayout(in: host, window: window)
        try await waitForNavigation(on: engine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let portraitWebView = try XCTUnwrap(engine.activeWebView)
        try await startPrimaryVideoAndWaitForCandidate(tabID: portraitTab.id, webView: portraitWebView, engine: engine)

        engine.selectTab(id: tab3.id)
        await pumpShellLayout(in: host, window: window)
        let portraitSession = try XCTUnwrap(engine.floatingVideoSession)
        XCTAssertEqual(portraitSession.sourceTabID, portraitTab.id)
        XCTAssertLessThan(portraitSession.aspectRatio, 0.7, "V33: Portrait 9:16 video must report portrait aspect ratio")

        let standardViewport = CGSize(width: 1180, height: 760)
        let portraitSize = FloatingVideoGeometry.resolvedSize(
            preferredWidth: FloatingVideoSettings.defaultWidthPt,
            aspectRatio: portraitSession.aspectRatio,
            viewportSize: standardViewport
        )
        XCTAssertGreaterThan(portraitSize.height, portraitSize.width, "V33: Portrait floating geometry must preserve height > width")
        XCTAssertEqual(
            Double(portraitSize.width / portraitSize.height),
            portraitSession.aspectRatio,
            accuracy: 0.06,
            "V33: Portrait floating geometry must not stretch to landscape"
        )
        XCTAssertLessThanOrEqual(portraitSize.width, standardViewport.width - FloatingVideoSettings.edgeInsetPt * 2)
        XCTAssertLessThanOrEqual(portraitSize.height, standardViewport.height - FloatingVideoSettings.edgeInsetPt * 2)

        // V39 / V51 / V52: Narrow 640x520 viewport clamping + 4-corner snapping without negative coords or overflow.
        let narrowViewport = CGSize(width: 640, height: 520)
        let inset = FloatingVideoSettings.edgeInsetPt
        for ratio in [16.0 / 9.0, 9.0 / 16.0] {
            let clampedSize = FloatingVideoGeometry.resolvedSize(
                preferredWidth: FloatingVideoSettings.maxWidthPt,
                aspectRatio: ratio,
                viewportSize: narrowViewport
            )
            XCTAssertGreaterThan(clampedSize.width, 0)
            XCTAssertGreaterThan(clampedSize.height, 0)
            XCTAssertLessThanOrEqual(clampedSize.width, narrowViewport.width - inset * 2 + 0.5)
            XCTAssertLessThanOrEqual(clampedSize.height, narrowViewport.height - inset * 2 + 0.5)

            for corner in FloatingVideoCorner.allCases {
                let origin = FloatingVideoGeometry.origin(
                    for: corner,
                    playerSize: clampedSize,
                    viewportSize: narrowViewport
                )
                XCTAssertGreaterThanOrEqual(origin.x, inset - 0.5, "V39/V51: \(corner.rawValue) X must never be negative or clipped")
                XCTAssertGreaterThanOrEqual(origin.y, inset - 0.5, "V39/V51: \(corner.rawValue) Y must never be negative or clipped")
                XCTAssertLessThanOrEqual(
                    origin.x + clampedSize.width,
                    narrowViewport.width - inset + 0.5,
                    "V39/V51: \(corner.rawValue) must not overflow narrow viewport width"
                )
                XCTAssertLessThanOrEqual(
                    origin.y + clampedSize.height,
                    narrowViewport.height - inset + 0.5,
                    "V39/V51: \(corner.rawValue) must not overflow narrow viewport height"
                )
                XCTAssertEqual(
                    FloatingVideoGeometry.nearestCorner(
                        for: origin,
                        playerSize: clampedSize,
                        viewportSize: narrowViewport
                    ),
                    corner,
                    "V52: Corner \(corner.rawValue) must snap back to itself"
                )
            }

            let outOfBoundsClamped = FloatingVideoGeometry.clampedOrigin(
                CGPoint(x: -500, y: 9999),
                playerSize: clampedSize,
                viewportSize: narrowViewport
            )
            XCTAssertGreaterThanOrEqual(outOfBoundsClamped.x, inset - 0.5)
            XCTAssertLessThanOrEqual(outOfBoundsClamped.y + clampedSize.height, narrowViewport.height - inset + 0.5)
        }
    }

    // MARK: - Test 7: Phase 6.1 Hardening 2x Retina Visual Audit Captures

    func testPhase61Hardening2xRetinaVisualAuditCaptures() async throws {
        let env = ProcessInfo.processInfo.environment
        let explicitPhase62Dir = env["SEQUOIA_PHASE62_SCREENSHOT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldExport = env["SEQUOIA_PHASE61_SCREENSHOT_EXPORT"] == "1"
        let outputDir: URL
        if let explicitPhase62Dir, !explicitPhase62Dir.isEmpty {
            outputDir = URL(fileURLWithPath: explicitPhase62Dir, isDirectory: true)
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
            print("[Phase61VisualAudit] exportedDir=\(outputDir.path)")
            print("[Phase62VisualAudit] exportedDir=\(outputDir.path)")
            fflush(stdout)
        } else if shouldExport {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SequoiaPhase61VisualExport", isDirectory: true)
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
            print("[Phase61VisualAudit] exportedDir=\(outputDir.path)")
            fflush(stdout)
        } else {
            outputDir = try makeTempDirectory(prefix: "p61-visual-audit")
        }

        var manifestEntries: [Phase61CaptureArtifactEntry] = []

        // 1. dark-phase61-permission-prompt.png (1180x760 -> 2360x1520)
        do {
            let (engine, music) = makeVisualAuditEngineAndMusic(
                theme: .dark,
                architecture: .verticalSidebar,
                startAmbientMusic: false
            )
            let spaceID = engine.activeSpaceID
            let meetTab = engine.openNewTab(
                in: .space(spaceID),
                url: URL(string: "https://meet.example.test/standup"),
                title: "Engineering Standup",
                activate: true,
                isPendingLazyLoad: true
            )
            engine.evaluateMediaCapturePermissionRequest(
                tabID: meetTab.id,
                originString: "https://meet.example.test",
                resource: .cameraAndMicrophone,
                completion: OnceCompletion(fallback: .deny) { _ in }
            )
            XCTAssertNotNil(
                engine.pendingMediaPermissionPrompt,
                "PendingMediaPermissionPrompt must be active for dark-phase61-permission-prompt capture"
            )

            let entry = try capturePhase61ShellPNG(
                filename: "dark-phase61-permission-prompt.png",
                in: outputDir,
                engine: engine,
                musicController: music,
                isDark: true,
                size: CGSize(width: 1180, height: 760)
            )
            engine.resolveMediaPermissionPrompt(decision: .deny)
            manifestEntries.append(entry)
        }

        // 2. dark-phase61-capture-and-sleeping-tab.png (1180x760 -> 2360x1520)
        do {
            let (engine, music) = makeVisualAuditEngineAndMusic(
                theme: .dark,
                architecture: .verticalSidebar,
                startAmbientMusic: false
            )
            let spaceID = engine.activeSpaceID
            let activeMeetingTab = engine.openNewTab(
                in: .space(spaceID),
                url: URL(string: "https://meet.example.test/design-review"),
                title: "Design Review Call",
                activate: true,
                isPendingLazyLoad: true
            )
            engine.tabStore.updateTab(id: activeMeetingTab.id) { tab in
                tab.isCapturingCamera = true
                tab.isCapturingMicrophone = true
            }

            let sleepingTab1 = engine.openNewTab(
                in: .space(spaceID),
                url: URL(string: "https://docs.example.test/reference"),
                title: "API Reference",
                activate: false,
                isPendingLazyLoad: true
            )
            let sleepingTab2 = engine.openNewTab(
                in: .space(spaceID),
                url: URL(string: "https://notes.example.test/roadmap"),
                title: "Q4 Architecture Notes",
                activate: false,
                isPendingLazyLoad: true
            )
            engine.tabStore.updateTab(id: sleepingTab1.id) { $0.isHibernated = true }
            engine.tabStore.updateTab(id: sleepingTab2.id) { $0.isHibernated = true }

            XCTAssertEqual(engine.tabStore.tab(withID: activeMeetingTab.id)?.isCapturingCamera, true)
            XCTAssertEqual(engine.tabStore.tab(withID: activeMeetingTab.id)?.isCapturingMicrophone, true)
            XCTAssertEqual(engine.tabStore.tab(withID: sleepingTab1.id)?.isHibernated, true)

            let entry = try capturePhase61ShellPNG(
                filename: "dark-phase61-capture-and-sleeping-tab.png",
                in: outputDir,
                engine: engine,
                musicController: music,
                isDark: true,
                size: CGSize(width: 1180, height: 760)
            )
            manifestEntries.append(entry)
        }

        // 3. dark-phase61-floating-modes.png (860x360 -> 1720x720)
        do {
            let (sequoiaEngine, _) = makeVisualAuditEngineAndMusic(
                theme: .dark,
                architecture: .verticalSidebar,
                startAmbientMusic: false
            )
            let (pageEngine, _) = makeVisualAuditEngineAndMusic(
                theme: .dark,
                architecture: .verticalSidebar,
                startAmbientMusic: false
            )
            sequoiaEngine.updateFloatingVideoSettings {
                $0.preferredCorner = .bottomRight
                $0.preferredWidthPt = 320
            }
            pageEngine.updateFloatingVideoSettings {
                $0.preferredCorner = .bottomRight
                $0.preferredWidthPt = 320
            }
            sequoiaEngine.setFloatingInteractionMode(.sequoiaControls)
            pageEngine.setFloatingInteractionMode(.pageControls)

            let session = FloatingVideoSession(
                sourceTabID: sequoiaEngine.activeTabID,
                identity: .space(sequoiaEngine.activeSpaceID),
                documentGeneration: 1,
                sourceOrigin: "https://www.youtube.com",
                title: "Sequoia Floating Mode Comparison",
                isPlaying: true,
                isMuted: false,
                volume: 0.72,
                currentTime: 48,
                duration: 210,
                isLive: false,
                aspectRatio: 16.0 / 9.0,
                canControl: true
            )

            let comparisonView = Phase61FloatingModesComparisonView(
                sequoiaEngine: sequoiaEngine,
                pageEngine: pageEngine,
                session: session
            )
            let entry = try captureStandaloneViewPNG(
                comparisonView,
                filename: "dark-phase61-floating-modes.png",
                in: outputDir,
                size: CGSize(width: 860, height: 360),
                isDark: true
            )
            manifestEntries.append(entry)
        }

        // 4. dark-phase61-settings-sleep-permissions.png (920x740 -> 1840x1480)
        do {
            let (engine, _) = makeVisualAuditEngineAndMusic(
                theme: .dark,
                architecture: .verticalSidebar,
                startAmbientMusic: false
            )
            let spaceID = engine.activeSpaceID
            engine.updateTabHibernationThreshold(.thirtyMinutes)

            // Seed deterministic synthetic camera/mic site permissions using stub authorizer (zero OS TCC).
            engine.evaluateMediaCapturePermissionRequest(
                tabID: engine.activeTabID,
                originString: "https://meet.example.test",
                resource: .cameraAndMicrophone,
                completion: OnceCompletion(fallback: .deny) { _ in }
            )
            engine.resolveMediaPermissionPrompt(decision: .allow)

            engine.evaluateMediaCapturePermissionRequest(
                tabID: engine.activeTabID,
                originString: "https://ads.example.test",
                resource: .microphone,
                completion: OnceCompletion(fallback: .deny) { _ in }
            )
            engine.resolveMediaPermissionPrompt(decision: .deny)

            XCTAssertEqual(
                engine.siteMediaPermissions(inSpace: spaceID).count,
                3,
                "Expected seeded camera + microphone permission records for settings audit"
            )

            let settingsView = BrowserSettingsSheetView(
                engine: engine,
                isDark: true,
                auditSection: .phase61PrivacyAndPermissions,
                onDismiss: {}
            )
            .frame(width: 920, height: 740)
            let entry = try captureStandaloneViewPNG(
                settingsView,
                filename: "dark-phase61-settings-sleep-permissions.png",
                in: outputDir,
                size: CGSize(width: 920, height: 740),
                isDark: true
            )
            manifestEntries.append(entry)
        }

        // 5. light-phase61-shell-audit.png (1180x760 -> 2360x1520)
        do {
            let (engine, music) = makeVisualAuditEngineAndMusic(
                theme: .light,
                architecture: .verticalSidebar,
                startAmbientMusic: true
            )
            let spaceID = engine.activeSpaceID
            let sleepingTab = engine.openNewTab(
                in: .space(spaceID),
                url: URL(string: "https://design.example.test/tokens"),
                title: "Design Tokens",
                activate: false,
                isPendingLazyLoad: true
            )
            engine.tabStore.updateTab(id: sleepingTab.id) { $0.isHibernated = true }

            let entry = try capturePhase61ShellPNG(
                filename: "light-phase61-shell-audit.png",
                in: outputDir,
                engine: engine,
                musicController: music,
                isDark: false,
                size: CGSize(width: 1180, height: 760)
            )
            manifestEntries.append(entry)
        }

        // 6. A150 compact-width-720-vertical-and-compact.png (720x620 -> 1440x1240)
        do {
            let (verticalEngine, verticalMusic) = makeVisualAuditEngineAndMusic(
                theme: .dark,
                architecture: .verticalSidebar,
                startAmbientMusic: false
            )
            let (compactEngine, compactMusic) = makeVisualAuditEngineAndMusic(
                theme: .dark,
                architecture: .compactTop,
                startAmbientMusic: true
            )
            let verticalState = Phase61ShellHostState()
            let compactState = Phase61ShellHostState()
            let compactAuditView = Phase62CompactWidthAuditView(
                verticalEngine: verticalEngine,
                verticalMusic: verticalMusic,
                compactEngine: compactEngine,
                compactMusic: compactMusic,
                verticalHostState: verticalState,
                compactHostState: compactState,
                fixedClockDate: Self.fixedAuditClockDate
            )
            let entry = try captureStandaloneViewPNG(
                compactAuditView,
                filename: "compact-width-720-vertical-and-compact.png",
                in: outputDir,
                size: CGSize(width: 720, height: 620),
                isDark: true
            )
            manifestEntries.append(entry)
        }

        // 7. A150 wide-width-1440-vertical-floating-hud.png (1440x860 -> 2880x1720)
        do {
            let (engine, music) = makeVisualAuditEngineAndMusic(
                theme: .dark,
                architecture: .verticalSidebar,
                startAmbientMusic: true
            )
            let spaceID = engine.activeSpaceID
            let videoTab = engine.openNewTab(
                in: .space(spaceID),
                url: URL(string: "https://video.example.test/watch?v=sequoia150"),
                title: "Sequoia Wide Responsive Video Audit",
                activate: false,
                isPendingLazyLoad: true
            )
            engine.updateFloatingVideoSettings {
                $0.preferredCorner = .bottomRight
                $0.preferredWidthPt = 360
            }
            engine.setFloatingInteractionMode(.sequoiaControls)

            // Trigger real truthful recovery notice so BrowserShellView renders the updated recovery banner.
            _ = await engine.recoverVideoPresentationDetailed(for: videoTab.id)
            XCTAssertNotNil(
                engine.floatingVideoStatusNotice,
                "A150: Expected updated recovery banner notice for wide responsive capture"
            )

            let floatingSession = FloatingVideoSession(
                sourceTabID: videoTab.id,
                identity: .space(spaceID),
                documentGeneration: 1,
                sourceOrigin: "https://video.example.test",
                title: "Sequoia Wide Responsive Video Audit",
                isPlaying: true,
                isMuted: false,
                volume: 0.75,
                currentTime: 94,
                duration: 420,
                isLive: false,
                aspectRatio: 16.0 / 9.0,
                canControl: true
            )

            let wideHostState = Phase61ShellHostState()
            let wideView = Phase62WideFloatingHUDAuditView(
                engine: engine,
                musicController: music,
                hostState: wideHostState,
                session: floatingSession,
                fixedClockDate: Self.fixedAuditClockDate
            )
            let entry = try captureStandaloneViewPNG(
                wideView,
                filename: "wide-width-1440-vertical-floating-hud.png",
                in: outputDir,
                size: CGSize(width: 1440, height: 860),
                isDark: true
            )
            manifestEntries.append(entry)
        }

        XCTAssertEqual(manifestEntries.count, 7)
        let manifest = Phase61CaptureManifest(
            phase: "Phase 6.2",
            scaleFactor: 2,
            captures: manifestEntries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(manifest)
        let manifestURL = outputDir.appendingPathComponent("capture-manifest.json")
        try manifestData.write(to: manifestURL, options: .atomic)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    // MARK: - Test 8: Phase 6.1 Multi-Tab Memory Ladder & Configurable Timed Stability Soak

    func testPhase61MultiTabFootprintAndTimedStabilitySoak() throws {
        // Drive the async soak from a synchronous @MainActor XCTest method with an explicit
        // 20ms autoreleasepool-wrapped RunLoop.main turn loop (mirroring -[NSApplication run])
        // so asynchronous AppKit/CA/WebKit callbacks never accumulate in XCTestCore's unpopped outer pool.
        let driver = Phase62SoakDriverBox()
        let soakTask = Task { @MainActor in
            defer { driver.finished = true }
            do {
                try await self.runMultiTabFootprintAndTimedStabilitySoakBody()
            } catch {
                driver.error = error
            }
        }
        while !driver.finished {
            autoreleasepool {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        soakTask.cancel()
        if let error = driver.error {
            throw error
        }
    }

    private func runMultiTabFootprintAndTimedStabilitySoakBody() async throws {
        // =========================================================================
        // PART 1: Multi-Tab Memory Ladder & Hibernation (1, 5, 10, 20, 30 tabs / 3 Spaces)
        // =========================================================================
        let ladderSpaces = Self.sharedDisposableSpaces
        XCTAssertEqual(ladderSpaces.count, 3)
        let (ladderEngine, _, ladderHost, ladderWindow) = makeHostedShell(
            spaces: ladderSpaces,
            activeSpaceID: ladderSpaces[0].id
        )
        await pumpShellLayout(in: ladderHost, window: ladderWindow)

        XCTAssertEqual(ladderEngine.registry.liveWebViewCount, 0)
        let startPageFootprint = currentPhysFootprintMiB()
        let startPageFDs = currentOpenFDCount()
        XCTAssertGreaterThan(startPageFootprint, 0, "Expected valid phys_footprint telemetry")
        XCTAssertGreaterThan(startPageFDs, 0, "Expected valid /dev/fd count telemetry")

        let milestones: Set<Int> = [1, 5, 10, 20, 30]
        var milestoneSegments: [String] = []
        var openedTabIDs: [UUID] = []
        var weakRefs: [Phase61WeakRef<WKWebView>] = []

        for index in 1...30 {
            let spaceIndex = (index - 1) / 10
            let targetSpaceID = ladderSpaces[spaceIndex].id
            let needsSpaceSwitch = autoreleasepool { ladderEngine.activeSpaceID != targetSpaceID }
            if needsSpaceSwitch {
                autoreleasepool {
                    ladderEngine.selectSpace(id: targetSpaceID)
                }
                await pumpShellLayout(in: ladderHost, window: ladderWindow)
            }

            let tab = autoreleasepool {
                ladderEngine.openNewTab(
                    in: .space(targetSpaceID),
                    url: fixtures.originA.url(for: "/page-a?id=\(index)"),
                    activate: true
                )
            }
            await pumpShellLayout(in: ladderHost, window: ladderWindow)
            try await waitForNavigation(on: ladderEngine, expectedPercentEncodedPath: "/page-a")

            let weakRef = try captureWeakActiveWebView(from: ladderEngine)
            openedTabIDs.append(tab.id)
            weakRefs.append(weakRef)

            if milestones.contains(index) {
                let footprint = currentPhysFootprintMiB()
                let fds = currentOpenFDCount()
                let liveCount = ladderEngine.registry.liveWebViewCount
                XCTAssertEqual(liveCount, index, "Expected \(index) live WKWebViews at milestone \(index)")
                milestoneSegments.append(
                    String(
                        format: "t%d_mib=%.2f t%d_live=%d t%d_fds=%d",
                        index, footprint, index, liveCount, index, fds
                    )
                )
            }
        }

        // Trigger hibernation on all 29 idle background tabs via injected future clock.
        let hibernatedIDs: [UUID] = autoreleasepool {
            ladderEngine.updateTabHibernationThreshold(.fifteenMinutes)
            let futureClock = Date().addingTimeInterval(3600)
            let activeForegroundTabID = ladderEngine.activeTabID
            let verifiedIdleTabs = Set(openedTabIDs.filter { $0 != activeForegroundTabID })
            return ladderEngine.runSafeTabHibernationSweep(
                now: futureClock,
                autoEvictionEnabled: true,
                verifiedIdleTabs: verifiedIdleTabs
            )
        }
        await pumpAndDrainRelease(in: ladderHost, window: ladderWindow)

        XCTAssertEqual(hibernatedIDs.count, 29, "All 29 verified-idle background tabs across 3 Spaces should hibernate")
        XCTAssertEqual(ladderEngine.registry.liveWebViewCount, 1, "Only the active foreground tab should remain live after hibernation")
        let afterHibernationFootprint = currentPhysFootprintMiB()
        let afterHibernationLive = ladderEngine.registry.liveWebViewCount
        let afterHibernationFDs = currentOpenFDCount()

        // Close all 30 tabs and verify zero leaked WKWebViews.
        autoreleasepool {
            for tabID in openedTabIDs {
                ladderEngine.closeTab(id: tabID)
            }
        }
        await pumpAndDrainRelease(in: ladderHost, window: ladderWindow)

        XCTAssertEqual(ladderEngine.registry.liveWebViewCount, 0)
        try await waitUntilAsync(timeout: 8.0, description: "all 30 memory-ladder WKWebViews deallocate cleanly") {
            await self.pumpAndDrainRelease(in: ladderHost, window: ladderWindow)
            return weakRefs.allSatisfy { $0.value == nil }
        }
        let leakedAfterLadder = weakRefs.filter { $0.value != nil }.count
        XCTAssertEqual(leakedAfterLadder, 0, "All 30 WKWebViews must deallocate with zero leaks")

        let afterClose30Footprint = currentPhysFootprintMiB()
        let afterClose30FDs = currentOpenFDCount()

        print(
            String(
                format: "[Phase61MemoryLadder] startPage_mib=%.2f startPage_fds=%d %@ afterHibernation_mib=%.2f hibernated=%d liveAfterHib=%d afterHibernation_fds=%d afterClose30_mib=%.2f afterClose30_fds=%d leakedWebViews=%d",
                startPageFootprint,
                startPageFDs,
                milestoneSegments.joined(separator: " "),
                afterHibernationFootprint,
                hibernatedIDs.count,
                afterHibernationLive,
                afterHibernationFDs,
                afterClose30Footprint,
                afterClose30FDs,
                leakedAfterLadder
            )
        )
        fflush(stdout)

        // =========================================================================
        // PART 2: Configurable Timed Mixed Video & Tab-Switch Stability Soak (A126)
        // =========================================================================
        let env = ProcessInfo.processInfo.environment
        let rcTrace = (env["SEQUOIA_PHASE62_RC_TRACE"] == "1")
        let rawSoakEnv = env["SEQUOIA_PHASE61_SOAK_SECONDS"]
        let requireFullSoak = (env["SEQUOIA_PHASE61_REQUIRE_FULL_SOAK"] == "1")
            || (env["SEQUOIA_PHASE62_REQUIRE_FULL_SOAK"] == "1")
        let parsedRequested = rawSoakEnv.flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let requestedForLog = rawSoakEnv ?? "unset(default=3.0)"
        let soakSeconds: Double
        if let parsedRequested, parsedRequested.isFinite {
            soakSeconds = min(3600.0, max(1.0, parsedRequested))
        } else {
            soakSeconds = 3.0
        }

        print(
            String(
                format: "[Phase62SoakConfig] requested=%@ received=%@ effective=%.2f requireFullSoak=%@",
                requestedForLog,
                parsedRequested.map { String(format: "%.2f", $0) } ?? "nil",
                soakSeconds,
                requireFullSoak ? "1" : "0"
            )
        )
        fflush(stdout)

        if requireFullSoak {
            XCTAssertNotNil(
                rawSoakEnv,
                "A126: SEQUOIA_PHASE61_REQUIRE_FULL_SOAK=1 requires SEQUOIA_PHASE61_SOAK_SECONDS to be explicitly set"
            )
            let explicitRequested = try XCTUnwrap(
                parsedRequested,
                "A126: SEQUOIA_PHASE61_SOAK_SECONDS must be a valid finite number when REQUIRE_FULL_SOAK=1"
            )
            XCTAssertTrue(explicitRequested.isFinite && explicitRequested >= 1.0 && explicitRequested <= 3600.0)
            XCTAssertEqual(
                soakSeconds,
                explicitRequested,
                accuracy: 0.001,
                "A126: Effective soak duration must not be silently clipped when SEQUOIA_PHASE61_REQUIRE_FULL_SOAK=1"
            )
        }

        let soakSpaces = Self.sharedDisposableSpaces
        let soakSpaceID = soakSpaces[0].id
        let secondarySpaceID = soakSpaces[1].id
        let (soakEngine, _, soakHost, soakWindow) = makeHostedShell(
            spaces: soakSpaces,
            activeSpaceID: soakSpaceID
        )

        let videoTabID = soakEngine.activeTabID
        _ = autoreleasepool {
            soakEngine.navigate(input: fixtures.originA.url(for: "/phase61/youtube-realistic").absoluteString)
        }
        await pumpShellLayout(in: soakHost, window: soakWindow)
        try await waitForNavigation(on: soakEngine, expectedPercentEncodedPath: "/phase61/youtube-realistic")

        let weakVideoRef = try captureWeakActiveWebView(from: soakEngine)
        let stage = try XCTUnwrap(findWebViewStage(in: soakHost), "Expected single persistent WebViewStageNSView")
        assertWeakWebViewMounted(weakVideoRef, in: stage, message: "Video WKWebView must mount directly inside WebViewStageNSView")

        try await verifyInitialSoakVideoReady(
            tabID: videoTabID,
            weakVideoRef: weakVideoRef,
            stage: stage,
            engine: soakEngine
        )

        // Open 3 ordinary loopback tabs and warm them so all 4 tabs stay resident during the soak.
        var ordinaryTabIDs: [UUID] = []
        var ordinaryWeakRefs: [Phase61WeakRef<WKWebView>] = []
        let ordinaryPaths = ["/page-a?soak=1", "/page-b?soak=2", "/page-a?soak=3"]
        let expectedPaths = ["/page-a", "/page-b", "/page-a"]
        for idx in 0..<ordinaryPaths.count {
            let tab = autoreleasepool {
                soakEngine.openNewTab(
                    in: .space(soakSpaceID),
                    url: fixtures.originA.url(for: ordinaryPaths[idx]),
                    activate: true
                )
            }
            await pumpShellLayout(in: soakHost, window: soakWindow)
            try await waitForNavigation(on: soakEngine, expectedPercentEncodedPath: expectedPaths[idx])
            let weakWV = try captureWeakActiveWebView(from: soakEngine)
            ordinaryTabIDs.append(tab.id)
            ordinaryWeakRefs.append(weakWV)
        }

        // Return to video tab before starting monotonic timed soak loop.
        autoreleasepool {
            soakEngine.selectTab(id: videoTabID)
        }
        await pumpShellLayout(in: soakHost, window: soakWindow)
        XCTAssertNil(soakEngine.floatingVideoSession)
        assertWeakWebViewMounted(weakVideoRef, in: stage, message: "Video WKWebView must remain mounted before soak start")

        let soakStartFootprint = currentPhysFootprintMiB()
        let soakStartFDs = currentOpenFDCount()
        let soakStartUptime = ProcessInfo.processInfo.systemUptime
        let soakStartWallDate = Date()
        var lastCycleEndUptime = soakStartUptime
        var maxCycleGapSec = 0.0
        var lastHeartbeatUptime = soakStartUptime
        var lastMotionCheckUptime = soakStartUptime - 60.0
        var cycles = 0
        var motionChecks = 0
        var blackFrames = 0
        var frozenFrames = 0

        // Read-only NSWorkspace host power/session observers for correlating lock/sleep events during long soaks.
        let workspaceNC = NSWorkspace.shared.notificationCenter
        let watchedHostEvents: [(Notification.Name, String)] = [
            (NSWorkspace.sessionDidResignActiveNotification, "sessionDidResignActive"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "sessionDidBecomeActive"),
            (NSWorkspace.screensDidSleepNotification, "screensDidSleep"),
            (NSWorkspace.screensDidWakeNotification, "screensDidWake"),
        ]
        let workspaceObservers: [NSObjectProtocol] = watchedHostEvents.map { name, label in
            workspaceNC.addObserver(forName: name, object: nil, queue: .main) { _ in
                let elapsed = ProcessInfo.processInfo.systemUptime - soakStartUptime
                let wall = Date().timeIntervalSince(soakStartWallDate)
                print(String(format: "[Phase62SoakHostEvent] event=%@ elapsedSec=%.2f wallSec=%.2f", label, elapsed, wall))
                fflush(stdout)
            }
        }
        defer {
            for observer in workspaceObservers {
                workspaceNC.removeObserver(observer)
            }
        }

        let checkpointSchedule: [(label: String, seconds: Double)] = [
            ("5m", 300.0),
            ("10m", 600.0),
            ("15m", 900.0),
            ("30m", 1800.0),
            ("45m", 2700.0),
            ("60m", 3600.0),
        ]
        var loggedCheckpoints: Set<String> = []

        print(
            String(
                format: "[Phase62SoakCheckpoint] label=start elapsedSec=0.00 wallSec=0.00 maxGapSec=0.00 cycles=0 motionChecks=0 reloads=0 blackFrames=0 frozenFrames=0 physFootprintMiB=%.2f fds=%d",
                soakStartFootprint,
                soakStartFDs
            )
        )
        fflush(stdout)

        repeat {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let shouldRunMotionCheck = (cycles == 0) || (cycles % 5 == 0) || ((nowUptime - lastMotionCheckUptime) >= 10.0)

            let cycleResult = try await runSingleSoakCycle(
                cycleIndex: cycles,
                shouldRunMotionCheck: shouldRunMotionCheck,
                rcTrace: rcTrace,
                soakStartUptime: soakStartUptime,
                soakEngine: soakEngine,
                soakHost: soakHost,
                soakWindow: soakWindow,
                stage: stage,
                soakSpaceID: soakSpaceID,
                secondarySpaceID: secondarySpaceID,
                videoTabID: videoTabID,
                weakVideoRef: weakVideoRef,
                ordinaryTabIDs: ordinaryTabIDs,
                ordinaryWeakRefs: ordinaryWeakRefs
            )
            motionChecks += cycleResult.motionChecksDelta
            blackFrames += cycleResult.blackFramesDelta
            frozenFrames += cycleResult.frozenFramesDelta
            if cycleResult.ranMotionCheck {
                lastMotionCheckUptime = ProcessInfo.processInfo.systemUptime
            }

            cycles += 1
            let cycleEndUptime = ProcessInfo.processInfo.systemUptime
            let cycleGap = cycleEndUptime - lastCycleEndUptime
            if cycleGap > maxCycleGapSec {
                maxCycleGapSec = cycleGap
            }
            lastCycleEndUptime = cycleEndUptime
            let elapsedNow = cycleEndUptime - soakStartUptime
            let wallNow = Date().timeIntervalSince(soakStartWallDate)
            let currentFootprint = currentPhysFootprintMiB()
            let currentFDs = currentOpenFDCount()
            let reloadsNow = max(0, soakEngine.registry.loadCount(for: videoTabID) - 1)

            if (cycleEndUptime - lastHeartbeatUptime) >= 30.0 {
                lastHeartbeatUptime = cycleEndUptime
                print(
                    String(
                        format: "[Phase62SoakHeartbeat] elapsedSec=%.2f wallSec=%.2f maxGapSec=%.2f cycles=%d motionChecks=%d reloads=%d blackFrames=%d frozenFrames=%d physFootprintMiB=%.2f fds=%d",
                        elapsedNow,
                        wallNow,
                        maxCycleGapSec,
                        cycles,
                        motionChecks,
                        reloadsNow,
                        blackFrames,
                        frozenFrames,
                        currentFootprint,
                        currentFDs
                    )
                )
                fflush(stdout)
                if rcTrace {
                    logHeartbeatRCTrace(
                        elapsedSec: elapsedNow,
                        cycles: cycles,
                        weakVideoRef: weakVideoRef,
                        ordinaryWeakRefs: ordinaryWeakRefs,
                        window: soakWindow
                    )
                }
            }

            for checkpoint in checkpointSchedule where elapsedNow >= checkpoint.seconds && !loggedCheckpoints.contains(checkpoint.label) {
                loggedCheckpoints.insert(checkpoint.label)
                print(
                    String(
                        format: "[Phase62SoakCheckpoint] label=%@ elapsedSec=%.2f wallSec=%.2f maxGapSec=%.2f cycles=%d motionChecks=%d reloads=%d blackFrames=%d frozenFrames=%d physFootprintMiB=%.2f fds=%d",
                        checkpoint.label,
                        elapsedNow,
                        wallNow,
                        maxCycleGapSec,
                        cycles,
                        motionChecks,
                        reloadsNow,
                        blackFrames,
                        frozenFrames,
                        currentFootprint,
                        currentFDs
                    )
                )
                fflush(stdout)
                if rcTrace {
                    logHeartbeatRCTrace(
                        elapsedSec: elapsedNow,
                        cycles: cycles,
                        weakVideoRef: weakVideoRef,
                        ordinaryWeakRefs: ordinaryWeakRefs,
                        window: soakWindow
                    )
                }
            }

            if elapsedNow < soakSeconds {
                let remainingMs = Int(min(250.0, max(10.0, (soakSeconds - elapsedNow) * 1000.0)))
                try await Task.sleep(for: .milliseconds(remainingMs))
            }
        } while (ProcessInfo.processInfo.systemUptime - soakStartUptime) < soakSeconds

        let elapsedSec = ProcessInfo.processInfo.systemUptime - soakStartUptime
        let wallSec = Date().timeIntervalSince(soakStartWallDate)
        let reloads = max(0, soakEngine.registry.loadCount(for: videoTabID) - 1)
        let soakEndFootprint = currentPhysFootprintMiB()
        let soakEndFDs = currentOpenFDCount()

        // Emit any boundary checkpoint crossed during the final loop sleep (e.g., `10m` on a 600.00s soak or `60m` on a 3600.00s soak).
        for checkpoint in checkpointSchedule where elapsedSec >= checkpoint.seconds && !loggedCheckpoints.contains(checkpoint.label) {
            loggedCheckpoints.insert(checkpoint.label)
            print(
                String(
                    format: "[Phase62SoakCheckpoint] label=%@ elapsedSec=%.2f wallSec=%.2f maxGapSec=%.2f cycles=%d motionChecks=%d reloads=%d blackFrames=%d frozenFrames=%d physFootprintMiB=%.2f fds=%d",
                    checkpoint.label,
                    elapsedSec,
                    wallSec,
                    maxCycleGapSec,
                    cycles,
                    motionChecks,
                    reloads,
                    blackFrames,
                    frozenFrames,
                    soakEndFootprint,
                    soakEndFDs
                )
            )
            fflush(stdout)
            if rcTrace {
                logHeartbeatRCTrace(
                    elapsedSec: elapsedSec,
                    cycles: cycles,
                    weakVideoRef: weakVideoRef,
                    ordinaryWeakRefs: ordinaryWeakRefs,
                    window: soakWindow
                )
            }
        }

        if requireFullSoak {
            XCTAssertGreaterThanOrEqual(
                elapsedSec,
                soakSeconds,
                "A126: Monotonic elapsed duration (\(elapsedSec)s) fell short of required full soak (\(soakSeconds)s)"
            )
        }

        print(
            String(
                format: "[Phase61TimedSoak] elapsedSec=%.2f wallSec=%.2f maxGapSec=%.2f cycles=%d motionChecks=%d reloads=%d blackFrames=%d frozenFrames=%d startFootprintMiB=%.2f endFootprintMiB=%.2f startFDs=%d endFDs=%d",
                elapsedSec,
                wallSec,
                maxCycleGapSec,
                cycles,
                motionChecks,
                reloads,
                blackFrames,
                frozenFrames,
                soakStartFootprint,
                soakEndFootprint,
                soakStartFDs,
                soakEndFDs
            )
        )
        fflush(stdout)

        XCTAssertGreaterThanOrEqual(cycles, 1)
        XCTAssertGreaterThanOrEqual(motionChecks, 2, "Soak must perform time-separated motion checks on BOTH floating and returned views")
        XCTAssertEqual(reloads, 0, "Timed stability soak must trigger zero video reloads")
        XCTAssertEqual(blackFrames, 0, "Timed stability soak must produce zero black video frames")
        XCTAssertEqual(frozenFrames, 0, "Timed stability soak must produce zero frozen video frames")

        // Cooldown teardown verification: keep soakWindow mounted while closing all soak tabs to strictly
        // prove A133 weak SwiftUI refs let all 4 WKWebViews deallocate with zero leaks (zero strong WKWebView
        // locals exist on this outer async Task stack).
        autoreleasepool {
            for tabID in ordinaryTabIDs {
                soakEngine.closeTab(id: tabID)
            }
            soakEngine.closeTab(id: videoTabID)
        }
        if rcTrace {
            logCooldownRCTrace(elapsedSec: 0.0, weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }
        await pumpAndDrainRelease(in: soakHost, window: soakWindow)
        XCTAssertEqual(soakEngine.registry.liveWebViewCount, 0)
        let cooldownStart = Date()
        let deallocDeadline = cooldownStart.addingTimeInterval(6.0)
        var lastRCTraceAt = cooldownStart
        while Date() < deallocDeadline {
            await self.pumpAndDrainRelease(in: soakHost, window: soakWindow)
            if weakVideoRef.value == nil && ordinaryWeakRefs.allSatisfy({ $0.value == nil }) {
                break
            }
            if rcTrace && Date().timeIntervalSince(lastRCTraceAt) >= 1.0 {
                lastRCTraceAt = Date()
                logCooldownRCTrace(
                    elapsedSec: lastRCTraceAt.timeIntervalSince(cooldownStart),
                    weakVideoRef: weakVideoRef,
                    ordinaryWeakRefs: ordinaryWeakRefs
                )
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        if rcTrace {
            logCooldownRCTrace(
                elapsedSec: Date().timeIntervalSince(cooldownStart),
                weakVideoRef: weakVideoRef,
                ordinaryWeakRefs: ordinaryWeakRefs
            )
        }

        let retainedOrdinaryIndices = ordinaryWeakRefs.enumerated().compactMap { idx, ref in
            ref.value != nil ? idx : nil
        }
        let leakedAfterSoak = (weakVideoRef.value != nil ? 1 : 0) + retainedOrdinaryIndices.count
        if leakedAfterSoak > 0 {
            let videoRetainCount: Int = autoreleasepool {
                weakVideoRef.value.map { Int(CFGetRetainCount($0)) } ?? 0
            }
            let retainedOrdinaryRetainCounts: [Int] = autoreleasepool {
                retainedOrdinaryIndices.map { idx in
                    ordinaryWeakRefs[idx].value.map { Int(CFGetRetainCount($0)) } ?? 0
                }
            }
            print(
                "[Phase62SoakLeakDiag] weakVideoRetained=\(weakVideoRef.value != nil) videoRetainCount=\(videoRetainCount) retainedOrdinaryIndices=\(retainedOrdinaryIndices) retainedOrdinaryRetainCounts=\(retainedOrdinaryRetainCounts) liveCount=\(soakEngine.registry.liveWebViewCount)"
            )
            fflush(stdout)
        }

        let cooldownFootprint = currentPhysFootprintMiB()
        let cooldownFDs = currentOpenFDCount()
        let cooldownElapsedSec = ProcessInfo.processInfo.systemUptime - soakStartUptime
        let cooldownWallSec = Date().timeIntervalSince(soakStartWallDate)
        print(
            String(
                format: "[Phase62SoakCheckpoint] label=cooldown elapsedSec=%.2f wallSec=%.2f maxGapSec=%.2f cycles=%d motionChecks=%d reloads=%d blackFrames=%d frozenFrames=%d physFootprintMiB=%.2f fds=%d leakedWebViews=%d",
                cooldownElapsedSec,
                cooldownWallSec,
                maxCycleGapSec,
                cycles,
                motionChecks,
                reloads,
                blackFrames,
                frozenFrames,
                cooldownFootprint,
                cooldownFDs,
                leakedAfterSoak
            )
        )
        fflush(stdout)

        XCTAssertEqual(
            leakedAfterSoak,
            0,
            "All soak WKWebViews must deallocate cleanly while shell remains mounted (weakVideoRetained=\(weakVideoRef.value != nil), retainedOrdinaryIndices=\(retainedOrdinaryIndices))"
        )
    }

    // MARK: - Isolated Soak Frame Helpers (Zero Strong WKWebView Locals on Outer Async Task Stack)

    private func captureWeakActiveWebView(from engine: BrowserEngine) throws -> Phase61WeakRef<WKWebView> {
        try autoreleasepool {
            let webView = try XCTUnwrap(engine.activeWebView, "Expected live active WKWebView")
            return Phase61WeakRef(webView)
        }
    }

    private func assertWeakWebViewMounted(
        _ weakRef: Phase61WeakRef<WKWebView>,
        in stage: WebViewStageNSView,
        message: String
    ) {
        autoreleasepool {
            XCTAssertTrue(weakRef.value?.superview === stage, message)
        }
    }

    private func verifyInitialSoakVideoReady(
        tabID: UUID,
        weakVideoRef: Phase61WeakRef<WKWebView>,
        stage: WebViewStageNSView,
        engine: BrowserEngine
    ) async throws {
        let activeVideoView = try XCTUnwrap(weakVideoRef.value, "Expected live soak video WKWebView")
        XCTAssertTrue(activeVideoView.superview === stage)
        try await startPrimaryVideoAndWaitForCandidate(tabID: tabID, webView: activeVideoView, engine: engine)
        // Observable A/V readiness: wait for CoreMedia AAC+H.264 playback clock to begin advancing past initial priming.
        try await waitUntilAsync(timeout: 5.0, description: "soak A/V playback clock advances past priming") {
            let d = try await self.fetchVideoDiagnostics(in: activeVideoView)
            return !d.paused && d.currentTime > 0.15
        }

        let initialDiag = try await fetchVideoDiagnostics(in: activeVideoView)
        let initialRect = clampedSnapshotRect(initialDiag.rect, inside: activeVideoView.bounds)
        let initialMetrics = try await captureMovingVideoMetrics(in: activeVideoView, rect: initialRect, intervalMs: 500)
        XCTAssertGreaterThan(initialMetrics.nonBlackFraction, 0.5, "Initial soak video must display bright frames")
        XCTAssertGreaterThan(initialMetrics.frameDelta, 0.015, "Initial soak video must display moving frames")
    }

    private func logSoakAnomalyIfNeeded(
        phase: String,
        nonBlack: Double,
        frameDelta: Double?,
        soakStartUptime: TimeInterval,
        webView: WKWebView
    ) async {
        let isBlack = nonBlack <= 0.5
        let isFrozen = frameDelta.map { $0 <= 0.015 } ?? false
        guard isBlack || isFrozen else { return }
        let sample: (ct: Double, paused: Bool, readyState: Int, eventsJSON: String) = await withCheckedContinuation { continuation in
            autoreleasepool {
                webView.evaluateJavaScript(
                    "(() => { const v = document.getElementById('primary-video'); return { currentTime: v ? v.currentTime : -1, paused: v ? v.paused : true, readyState: v ? v.readyState : -1, events: JSON.stringify(window.__videoEventLog || []) }; })()"
                ) { raw, _ in
                    autoreleasepool {
                        let dict = raw as? [String: Any]
                        let ct = (dict?["currentTime"] as? NSNumber)?.doubleValue ?? -1
                        let paused = (dict?["paused"] as? Bool) ?? (dict?["paused"] as? NSNumber)?.boolValue ?? true
                        let readyState = (dict?["readyState"] as? NSNumber)?.intValue ?? -1
                        let eventsJSON = (dict?["events"] as? String) ?? "[]"
                        continuation.resume(returning: (ct, paused, readyState, eventsJSON))
                    }
                }
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - soakStartUptime
        print(
            String(
                format: "[Phase62SoakAnomaly] elapsedSec=%.2f phase=%@ nonBlack=%.4f frameDelta=%@ currentTime=%.3f paused=%@ readyState=%d events=%@",
                elapsed,
                phase,
                nonBlack,
                frameDelta.map { String(format: "%.4f", $0) } ?? "na",
                sample.ct,
                sample.paused ? "1" : "0",
                sample.readyState,
                sample.eventsJSON
            )
        )
        fflush(stdout)
    }

    private func retainCountOf(_ ref: Phase61WeakRef<WKWebView>) -> Int {
        autoreleasepool {
            ref.value.map { Int(CFGetRetainCount($0)) } ?? 0
        }
    }

    private func logCycleRCTrace(
        cycleIndex: Int,
        step: String,
        weakVideoRef: Phase61WeakRef<WKWebView>,
        ordinaryWeakRefs: [Phase61WeakRef<WKWebView>]
    ) {
        let v = retainCountOf(weakVideoRef)
        let o0 = ordinaryWeakRefs.indices.contains(0) ? retainCountOf(ordinaryWeakRefs[0]) : 0
        let o1 = ordinaryWeakRefs.indices.contains(1) ? retainCountOf(ordinaryWeakRefs[1]) : 0
        let o2 = ordinaryWeakRefs.indices.contains(2) ? retainCountOf(ordinaryWeakRefs[2]) : 0
        print("[RCTrace] c=\(cycleIndex) step=\(step) v=\(v) o0=\(o0) o1=\(o1) o2=\(o2)")
        fflush(stdout)
    }

    private func logHeartbeatRCTrace(
        elapsedSec: TimeInterval,
        cycles: Int,
        weakVideoRef: Phase61WeakRef<WKWebView>,
        ordinaryWeakRefs: [Phase61WeakRef<WKWebView>],
        window: NSWindow
    ) {
        let v = retainCountOf(weakVideoRef)
        let o0 = ordinaryWeakRefs.indices.contains(0) ? retainCountOf(ordinaryWeakRefs[0]) : 0
        let o1 = ordinaryWeakRefs.indices.contains(1) ? retainCountOf(ordinaryWeakRefs[1]) : 0
        let o2 = ordinaryWeakRefs.indices.contains(2) ? retainCountOf(ordinaryWeakRefs[2]) : 0
        print(
            "[RCTrace] hb t=\(String(format: "%.1f", elapsedSec)) c=\(cycles) v=\(v) o0=\(o0) o1=\(o1) o2=\(o2) occ=\(window.occlusionState.rawValue) appActive=\(NSApp.isActive ? 1 : 0)"
        )
        fflush(stdout)
    }

    private func logCooldownRCTrace(
        elapsedSec: TimeInterval,
        weakVideoRef: Phase61WeakRef<WKWebView>,
        ordinaryWeakRefs: [Phase61WeakRef<WKWebView>]
    ) {
        let v = retainCountOf(weakVideoRef)
        let o0 = ordinaryWeakRefs.indices.contains(0) ? retainCountOf(ordinaryWeakRefs[0]) : 0
        let o1 = ordinaryWeakRefs.indices.contains(1) ? retainCountOf(ordinaryWeakRefs[1]) : 0
        let o2 = ordinaryWeakRefs.indices.contains(2) ? retainCountOf(ordinaryWeakRefs[2]) : 0
        print(String(format: "[RCTrace] cooldown t=%.2f v=%d o0=%d o1=%d o2=%d", elapsedSec, v, o0, o1, o2))
        fflush(stdout)
    }

    private func runSingleSoakCycle(
        cycleIndex: Int,
        shouldRunMotionCheck: Bool,
        rcTrace: Bool,
        soakStartUptime: TimeInterval,
        soakEngine: BrowserEngine,
        soakHost: NSView,
        soakWindow: NSWindow,
        stage: WebViewStageNSView,
        soakSpaceID: UUID,
        secondarySpaceID: UUID,
        videoTabID: UUID,
        weakVideoRef: Phase61WeakRef<WKWebView>,
        ordinaryTabIDs: [UUID],
        ordinaryWeakRefs: [Phase61WeakRef<WKWebView>]
    ) async throws -> (motionChecksDelta: Int, blackFramesDelta: Int, frozenFramesDelta: Int, ranMotionCheck: Bool) {
        let shouldTraceCycle = rcTrace && cycleIndex < 5
        if shouldTraceCycle {
            logCycleRCTrace(cycleIndex: cycleIndex, step: "start", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }
        let activeVideoView = try XCTUnwrap(weakVideoRef.value, "Expected live soak video WKWebView during cycle \(cycleIndex)")
        var motionChecksDelta = 0
        var blackFramesDelta = 0
        var frozenFramesDelta = 0
        var ranMotionCheck = false

        // 1. Switch to ordinary tab 1 -> activates automatic floating on persistent stage.
        autoreleasepool {
            soakEngine.selectTab(id: ordinaryTabIDs[0])
        }
        await pumpShellLayout(in: soakHost, window: soakWindow)
        autoreleasepool {
            XCTAssertEqual(soakEngine.floatingVideoSession?.sourceTabID, videoTabID)
            XCTAssertTrue(soakEngine.floatingVideoWebView === activeVideoView)
            XCTAssertTrue(activeVideoView.superview === stage, "Floating WKWebView must remain mounted in WebViewStageNSView")
        }
        if shouldTraceCycle {
            logCycleRCTrace(cycleIndex: cycleIndex, step: "afterOrd0", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }

        if shouldRunMotionCheck {
            let floatingMotion = try await captureMovingVideoMetrics(in: activeVideoView, rect: nil, intervalMs: 500)
            motionChecksDelta += 1
            if floatingMotion.nonBlackFraction <= 0.5 {
                blackFramesDelta += 1
            }
            if floatingMotion.frameDelta <= 0.015 {
                frozenFramesDelta += 1
            }
            await logSoakAnomalyIfNeeded(
                phase: "floating",
                nonBlack: floatingMotion.nonBlackFraction,
                frameDelta: floatingMotion.frameDelta,
                soakStartUptime: soakStartUptime,
                webView: activeVideoView
            )
        } else {
            let floatingSnap = try await takeSnapshot(of: activeVideoView, rect: nil)
            let floatingNonBlack = autoreleasepool {
                analyzeLuminance(image: floatingSnap).nonBlackFraction
            }
            if floatingNonBlack <= 0.5 {
                blackFramesDelta += 1
                await logSoakAnomalyIfNeeded(
                    phase: "floating-lum",
                    nonBlack: floatingNonBlack,
                    frameDelta: nil,
                    soakStartUptime: soakStartUptime,
                    webView: activeVideoView
                )
            }
        }
        if shouldTraceCycle {
            logCycleRCTrace(cycleIndex: cycleIndex, step: "afterFloatSnap", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }

        // 2. Switch across remaining ordinary tabs while cycling all 3 layouts.
        autoreleasepool {
            soakEngine.setTabArchitecture(.compactTop)
            soakEngine.selectTab(id: ordinaryTabIDs[1])
        }
        await pumpShellLayout(in: soakHost, window: soakWindow)
        autoreleasepool {
            XCTAssertTrue(activeVideoView.superview === stage)
            XCTAssertEqual(soakEngine.floatingVideoSession?.sourceTabID, videoTabID)
        }
        if shouldTraceCycle {
            logCycleRCTrace(cycleIndex: cycleIndex, step: "afterOrd1", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }

        autoreleasepool {
            soakEngine.setTabArchitecture(.classicTop)
            soakEngine.selectTab(id: ordinaryTabIDs[2])
        }
        await pumpShellLayout(in: soakHost, window: soakWindow)
        autoreleasepool {
            XCTAssertTrue(activeVideoView.superview === stage)
            XCTAssertEqual(soakEngine.floatingVideoSession?.sourceTabID, videoTabID)
        }
        if shouldTraceCycle {
            logCycleRCTrace(cycleIndex: cycleIndex, step: "afterOrd2", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }

        autoreleasepool {
            soakEngine.setTabArchitecture(.verticalSidebar)
        }
        await pumpShellLayout(in: soakHost, window: soakWindow)
        if shouldTraceCycle {
            logCycleRCTrace(cycleIndex: cycleIndex, step: "afterVert", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }

        // 3. Periodically exercise Space switch and Private tab open/close lifecycle.
        if cycleIndex % 3 == 0 {
            autoreleasepool {
                soakEngine.selectSpace(id: secondarySpaceID)
            }
            await pumpShellLayout(in: soakHost, window: soakWindow)
            XCTAssertNil(soakEngine.floatingVideoSession, "Space switch must dismiss normal-Space floating video")

            autoreleasepool {
                _ = soakEngine.openNewPrivateTab(url: fixtures.originA.url(for: "/page-b?soakPriv=\(cycleIndex)"))
            }
            await pumpShellLayout(in: soakHost, window: soakWindow)
            try await waitForNavigation(on: soakEngine, expectedPercentEncodedPath: "/page-b")
            autoreleasepool {
                soakEngine.closeActivePrivateSession()
            }
            await pumpShellLayout(in: soakHost, window: soakWindow)

            autoreleasepool {
                soakEngine.selectSpace(id: soakSpaceID)
            }
            await pumpShellLayout(in: soakHost, window: soakWindow)
            if shouldTraceCycle {
                logCycleRCTrace(cycleIndex: cycleIndex, step: "afterPriv", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
            }
        }

        // 4. Return to Tab 1 -> verify floating dismissed, bright moving frames, zero reloads.
        autoreleasepool {
            if soakEngine.floatingVideoSession != nil {
                soakEngine.returnToFloatingVideoSourceTab()
            } else {
                soakEngine.selectTab(id: videoTabID)
            }
        }
        await pumpShellLayout(in: soakHost, window: soakWindow)
        autoreleasepool {
            XCTAssertNil(soakEngine.floatingVideoSession)
            XCTAssertEqual(soakEngine.activeTabID, videoTabID)
            XCTAssertTrue(soakEngine.activeWebView === activeVideoView)
            XCTAssertTrue(activeVideoView.superview === stage)
            XCTAssertEqual(soakEngine.registry.loadCount(for: videoTabID), 1)
        }
        if shouldTraceCycle {
            logCycleRCTrace(cycleIndex: cycleIndex, step: "afterReturn", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }

        let returnDiag = try await fetchVideoDiagnostics(in: activeVideoView)
        let returnRect = clampedSnapshotRect(returnDiag.rect, inside: activeVideoView.bounds)
        if shouldRunMotionCheck {
            let returnMotion = try await captureMovingVideoMetrics(in: activeVideoView, rect: returnRect, intervalMs: 500)
            motionChecksDelta += 1
            ranMotionCheck = true
            if returnMotion.nonBlackFraction <= 0.5 {
                blackFramesDelta += 1
            }
            if returnMotion.frameDelta <= 0.015 {
                frozenFramesDelta += 1
            }
            await logSoakAnomalyIfNeeded(
                phase: "return",
                nonBlack: returnMotion.nonBlackFraction,
                frameDelta: returnMotion.frameDelta,
                soakStartUptime: soakStartUptime,
                webView: activeVideoView
            )
        } else {
            let returnSnap = try await takeSnapshot(of: activeVideoView, rect: returnRect)
            let returnNonBlack = autoreleasepool {
                analyzeLuminance(image: returnSnap).nonBlackFraction
            }
            if returnNonBlack <= 0.5 {
                blackFramesDelta += 1
                await logSoakAnomalyIfNeeded(
                    phase: "return-lum",
                    nonBlack: returnNonBlack,
                    frameDelta: nil,
                    soakStartUptime: soakStartUptime,
                    webView: activeVideoView
                )
            }
        }
        if shouldTraceCycle {
            logCycleRCTrace(cycleIndex: cycleIndex, step: "afterReturnSnap", weakVideoRef: weakVideoRef, ordinaryWeakRefs: ordinaryWeakRefs)
        }

        return (motionChecksDelta, blackFramesDelta, frozenFramesDelta, ranMotionCheck)
    }

    // MARK: - Pixel Verification Helpers (A112)

    private func captureMovingVideoMetrics(
        in webView: WKWebView,
        rect: CGRect?,
        intervalMs: Int
    ) async throws -> VideoPixelMetrics {
        // 3-frame mirror-safe sampling prevents 2.0s triangle-wave turnaround aliasing
        // (`sweep(t0) == sweep(t2)`) across long soaks while keeping black & frozen negative controls 100% strict.
        let stepMs = max(120, intervalMs / 2)
        let img0 = try await takeSnapshot(of: webView, rect: rect)
        try await Task.sleep(for: .milliseconds(stepMs))
        let img1 = try await takeSnapshot(of: webView, rect: rect)
        try await Task.sleep(for: .milliseconds(stepMs))
        let img2 = try await takeSnapshot(of: webView, rect: rect)

        return autoreleasepool {
            let lum0 = analyzeLuminance(image: img0)
            let lum1 = analyzeLuminance(image: img1)
            let lum2 = analyzeLuminance(image: img2)
            let d01 = measureFrameDelta(between: img0, and: img1)
            let d12 = measureFrameDelta(between: img1, and: img2)
            let d02 = measureFrameDelta(between: img0, and: img2)

            return VideoPixelMetrics(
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
                                    domain: "Phase61Snapshot",
                                    code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "WKWebView.takeSnapshot returned nil image."]
                                )
                            )
                        }
                    }
                }
            }
        }
    }

    private func clampedSnapshotRect(_ domRect: CGRect, inside bounds: CGRect) -> CGRect? {
        let intersected = domRect.intersection(bounds)
        guard intersected.width >= 24, intersected.height >= 24 else {
            return nil
        }
        return intersected.integral
    }

    private func renderNormalizedRGBA(_ image: NSImage, width: Int = 160, height: Int = 90) -> [UInt8]? {
        var proposed = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            return nil
        }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &buffer,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private func analyzeLuminance(image: NSImage) -> (meanLuminance: Double, nonBlackFraction: Double) {
        guard let pixels = renderNormalizedRGBA(image) else {
            return (0, 0)
        }
        let pixelCount = pixels.count / 4
        guard pixelCount > 0 else { return (0, 0) }
        var totalLum = 0.0
        var nonBlack = 0
        for i in 0..<pixelCount {
            let base = i * 4
            let r = Double(pixels[base]) / 255.0
            let g = Double(pixels[base + 1]) / 255.0
            let b = Double(pixels[base + 2]) / 255.0
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            totalLum += lum
            if lum > 0.12 {
                nonBlack += 1
            }
        }
        return (totalLum / Double(pixelCount), Double(nonBlack) / Double(pixelCount))
    }

    private func measureFrameDelta(between imgA: NSImage, and imgB: NSImage) -> Double {
        guard let a = renderNormalizedRGBA(imgA),
              let b = renderNormalizedRGBA(imgB),
              a.count == b.count
        else {
            return 0
        }
        let pixelCount = a.count / 4
        guard pixelCount > 0 else { return 0 }
        var changed = 0
        for i in 0..<pixelCount {
            let base = i * 4
            let dr = abs(Int(a[base]) - Int(b[base]))
            let dg = abs(Int(a[base + 1]) - Int(b[base + 1]))
            let db = abs(Int(a[base + 2]) - Int(b[base + 2]))
            if (dr + dg + db) > 45 {
                changed += 1
            }
        }
        return Double(changed) / Double(pixelCount)
    }

    // MARK: - General Helpers

    private func registerSyntheticMedia(
        named name: String,
        data: Data,
        on origin: FixtureEndpointClient
    ) async throws {
        let endpoint = origin.url(for: "/__register-media/\(name)")
        var request = URLRequest(url: endpoint)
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
        XCTAssertEqual(status, 200, "Failed to register moving MP4 '\(name)'")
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
        XCTAssertEqual(startedRaw as? Bool, true, "Primary moving H.264 video should start cleanly")

        try await waitUntil(timeout: 10.0, description: "moving video reported as playing primary candidate") {
            guard let snap = engine.webMediaSnapshots[tabID] else { return false }
            return snap.hasVideo
                && snap.isPlaying
                && snap.isPrimaryCandidate
                && !snap.isMuted
                && (snap.duration ?? 0) > 1.0
        }
    }

    private func fetchVideoDiagnostics(in webView: WKWebView) async throws -> Phase61VideoDiagnostics {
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
                                    domain: "Phase61Diagnostics",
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
                            returning: Phase61VideoDiagnostics(
                                paused: (dict["paused"] as? Bool) ?? (dict["paused"] as? NSNumber)?.boolValue ?? true,
                                muted: (dict["muted"] as? Bool) ?? (dict["muted"] as? NSNumber)?.boolValue ?? true,
                                currentTime: (dict["currentTime"] as? NSNumber)?.doubleValue ?? 0,
                                duration: (dict["duration"] as? NSNumber)?.doubleValue ?? 0,
                                videoWidth: (dict["videoWidth"] as? NSNumber)?.intValue ?? 0,
                                videoHeight: (dict["videoHeight"] as? NSNumber)?.intValue ?? 0,
                                rect: rect,
                                totalVideoFrames: (dict["totalVideoFrames"] as? NSNumber)?.intValue ?? 0,
                                hasFloatingStyle: (dict["hasFloatingStyle"] as? Bool) ?? (dict["hasFloatingStyle"] as? NSNumber)?.boolValue ?? false,
                                floatingAttr: (dict["floatingAttr"] as? Bool) ?? (dict["floatingAttr"] as? NSNumber)?.boolValue ?? false,
                                hasActiveClass: (dict["hasActiveClass"] as? Bool) ?? (dict["hasActiveClass"] as? NSNumber)?.boolValue ?? false,
                                clickCount: (dict["clickCount"] as? NSNumber)?.intValue ?? 0
                            )
                        )
                    }
                }
            }
        }
    }

    private func makeTrackedDatabase(at url: URL) throws -> BrowserDatabase {
        let db = try BrowserDatabase(databaseURL: url)
        trackedDatabases.append(db)
        return db
    }

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SequoiaPhase61Tests", isDirectory: true)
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
        windowSize: NSSize = NSSize(width: 1180, height: 760)
    ) -> (BrowserEngine, MusicController, NSHostingView<Phase61ShellTestHostView>, NSWindow) {
        XCTAssertTrue(
            BrowserSpace.productionSeedIDs.isDisjoint(with: Set(spaces.map(\.id))),
            "Phase 6.1 tests must exclusively use disposable Space UUIDs"
        )
        for space in spaces where !disposableSpaceIDs.contains(space.id) {
            disposableSpaceIDs.append(space.id)
        }

        testWindow?.contentView = nil
        testWindow?.close()

        let testRuntime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let tabStore = TabStore(spaces: spaces, activeSpaceID: activeSpaceID)
        let engine = BrowserEngine(
            runtime: testRuntime,
            tabStore: tabStore,
            registry: WebViewRegistry(runtime: testRuntime),
            urlResolver: URLResolver(),
            commandSearch: CommandSearchEngine(),
            storage: storage,
            settings: settings
        )
        let music = MusicController(
            runtime: testRuntime,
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

        let state = Phase61ShellHostState()
        let host = NSHostingView(
            rootView: Phase61ShellTestHostView(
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

    private func pumpShellLayout(in hostingView: NSView, window: NSWindow) async {
        autoreleasepool {
            hostingView.needsLayout = true
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
        }
        await Task.yield()
        autoreleasepool {
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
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
                let readyState: String = await withCheckedContinuation { continuation in
                    autoreleasepool {
                        webView.evaluateJavaScript("document.readyState") { value, _ in
                            autoreleasepool {
                                continuation.resume(returning: (value as? String) ?? "")
                            }
                        }
                    }
                }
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

    private func evaluateString(_ expression: String, in webView: WKWebView) async throws -> String {
        let result = try await webView.evaluateJavaScript(expression)
        return try XCTUnwrap(result as? String, "Expected String from JS '\(expression)', got \(String(describing: result))")
    }

    private func fetchPlaybackProperties(in webView: WKWebView) async throws -> Phase61PlaybackProperties {
        let raw = try await webView.evaluateJavaScript(
            "(() => { const v = document.getElementById('primary-video'); return { playbackRate: v ? v.playbackRate : 0, volume: v ? v.volume : 0, muted: v ? v.muted : true, paused: v ? v.paused : true }; })()"
        )
        let dict = try XCTUnwrap(raw as? [String: Any], "Expected playback properties dictionary")
        return Phase61PlaybackProperties(
            playbackRate: (dict["playbackRate"] as? NSNumber)?.doubleValue ?? 0,
            volume: (dict["volume"] as? NSNumber)?.doubleValue ?? 0,
            muted: (dict["muted"] as? Bool) ?? (dict["muted"] as? NSNumber)?.boolValue ?? true,
            paused: (dict["paused"] as? Bool) ?? (dict["paused"] as? NSNumber)?.boolValue ?? true
        )
    }

    private static let fixedAuditClockDate: Date = {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        comps.year = 2026
        comps.month = 6
        comps.day = 15
        comps.hour = 9
        comps.minute = 41
        return comps.date ?? Date(timeIntervalSince1970: 1_781_516_460)
    }()

    private func makeVisualAuditEngineAndMusic(
        theme: ThemePreference,
        architecture: TabArchitecture,
        startAmbientMusic: Bool
    ) -> (BrowserEngine, MusicController) {
        let spaces = Self.sharedDisposableSpaces
        XCTAssertTrue(
            BrowserSpace.productionSeedIDs.isDisjoint(with: Set(spaces.map(\.id))),
            "Phase 6.1 visual audit must exclusively use disposable Space UUIDs"
        )
        for space in spaces where !disposableSpaceIDs.contains(space.id) {
            disposableSpaceIDs.append(space.id)
        }
        let engID = spaces[0].id
        var settings = BrowserSettings.default
        settings.theme = theme
        settings.tabArchitecture = architecture
        settings.paletteID = .macosBlue

        let testRuntime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let tabStore = TabStore(spaces: spaces, activeSpaceID: engID)
        let blocker = NoOpContentBlocker(status: .active(ruleCount: 180, version: "1.1.0", usingFallback: false))
        let stubAuthorizer = Phase61StubMediaCaptureAuthorizer(status: .authorized, grantOnRequest: true)

        let engine = BrowserEngine(
            runtime: testRuntime,
            tabStore: tabStore,
            registry: WebViewRegistry(runtime: testRuntime),
            urlResolver: URLResolver(),
            commandSearch: CommandSearchEngine(),
            storage: NoOpBrowserStorage(),
            contentBlocker: blocker,
            mediaCaptureAuthorizer: stubAuthorizer,
            settings: settings
        )

        engine.updateFavoriteSlot(spaceID: engID, slotIndex: 0, title: "Docs", url: "https://docs.example.test/")
        engine.updateFavoriteSlot(spaceID: engID, slotIndex: 1, title: "Design", url: "https://design.example.test/")
        engine.updateFavoriteSlot(spaceID: engID, slotIndex: 2, title: "Notes", url: "https://notes.example.test/")
        _ = engine.openNewTab(
            in: .space(engID),
            url: URL(string: "https://swift.example.test/concurrency"),
            title: "Swift 6 Concurrency",
            activate: false,
            isPendingLazyLoad: true
        )
        _ = engine.openNewTab(
            in: .space(engID),
            url: URL(string: "https://webkit.example.test/architecture"),
            title: "WebKit Engine",
            activate: false,
            isPendingLazyLoad: true
        )

        let music = MusicController(
            runtime: testRuntime,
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
        if startAmbientMusic {
            music.selectAmbientPreset(index: 0)
        }

        activeEngines.append(engine)
        trackedMusicControllers.append(music)
        return (engine, music)
    }

    private func capturePhase61ShellPNG(
        filename: String,
        in directory: URL,
        engine: BrowserEngine,
        musicController: MusicController,
        isDark: Bool,
        size: CGSize
    ) throws -> Phase61CaptureArtifactEntry {
        let state = Phase61ShellHostState()
        let rootView = Phase61VisualAuditShellHostView(
            engine: engine,
            musicController: musicController,
            hostState: state,
            fixedClockDate: Self.fixedAuditClockDate
        )
        return try captureStandaloneViewPNG(
            rootView,
            filename: filename,
            in: directory,
            size: size,
            isDark: isDark
        )
    }

    private func captureStandaloneViewPNG<Content: View>(
        _ content: Content,
        filename: String,
        in directory: URL,
        size: CGSize,
        isDark: Bool
    ) throws -> Phase61CaptureArtifactEntry {
        let hostingView = NSHostingView(
            rootView: content.preferredColorScheme(isDark ? .dark : .light)
        )
        hostingView.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.backgroundColor = NSColor(hex: isDark ? "#141519" : "#F5F5F7")
        window.contentView = hostingView
        window.setFrame(NSRect(x: -4000, y: -4000, width: size.width, height: size.height), display: true)
        window.layoutIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        hostingView.layoutSubtreeIfNeeded()
        defer {
            window.contentView = nil
            window.close()
        }

        let targetURL = directory.appendingPathComponent(filename)
        let (rep, pngData) = try renderAndWriteRetinaPNG(of: hostingView, size: size, to: targetURL)
        let expectedWidth = Int(size.width) * 2
        let expectedHeight = Int(size.height) * 2
        let (ihdrWidth, ihdrHeight) = try verifyRetinaPNGArtifact(
            at: targetURL,
            expectedPixelWidth: expectedWidth,
            expectedPixelHeight: expectedHeight
        )
        let distinctColors = countDistinctSampledColors(in: rep)
        XCTAssertGreaterThan(
            distinctColors,
            10,
            "Captured PNG \(filename) appears blank or uniform (distinctColors=\(distinctColors))"
        )
        return Phase61CaptureArtifactEntry(
            filename: filename,
            pixelWidth: ihdrWidth,
            pixelHeight: ihdrHeight,
            byteCount: pngData.count,
            distinctSampledColors: distinctColors
        )
    }

    private func renderAndWriteRetinaPNG(
        of view: NSView,
        size: CGSize,
        to url: URL
    ) throws -> (NSBitmapImageRep, Data) {
        view.layoutSubtreeIfNeeded()
        let scale = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * scale,
            pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            XCTFail("Failed to allocate 2x NSBitmapImageRep for \(url.lastPathComponent)")
            throw NSError(domain: "Phase61Capture", code: 1)
        }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            XCTFail("Failed to encode PNG data for \(url.lastPathComponent)")
            throw NSError(domain: "Phase61Capture", code: 2)
        }
        try pngData.write(to: url, options: .atomic)
        return (rep, pngData)
    }

    private func verifyRetinaPNGArtifact(
        at url: URL,
        expectedPixelWidth: Int,
        expectedPixelHeight: Int
    ) throws -> (width: Int, height: Int) {
        let data = try Data(contentsOf: url)
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        XCTAssertGreaterThan(data.count, 1_024, "PNG artifact unexpectedly small: \(url.lastPathComponent)")
        XCTAssertEqual(Array(data.prefix(8)), pngSignature, "Invalid PNG magic bytes: \(url.lastPathComponent)")

        func readBigEndianUInt32(at offset: Int) -> Int {
            let b0 = Int(data[offset]) << 24
            let b1 = Int(data[offset + 1]) << 16
            let b2 = Int(data[offset + 2]) << 8
            let b3 = Int(data[offset + 3])
            return b0 | b1 | b2 | b3
        }

        let width = readBigEndianUInt32(at: 16)
        let height = readBigEndianUInt32(at: 20)
        XCTAssertEqual(width, expectedPixelWidth, "Unexpected PNG pixel width for \(url.lastPathComponent)")
        XCTAssertEqual(height, expectedPixelHeight, "Unexpected PNG pixel height for \(url.lastPathComponent)")
        return (width, height)
    }

    private func countDistinctSampledColors(in rep: NSBitmapImageRep) -> Int {
        let w = rep.pixelsWide
        let h = rep.pixelsHigh
        guard w > 0, h > 0 else { return 0 }
        let stepX = max(1, w / 40)
        let stepY = max(1, h / 40)
        var seen: Set<UInt32> = []
        for y in stride(from: 0, to: h, by: stepY) {
            for x in stride(from: 0, to: w, by: stepX) {
                var pixel = [Int](repeating: 0, count: 4)
                rep.getPixel(&pixel, atX: x, y: y)
                let packed = (UInt32(pixel[0] & 0xFF) << 16)
                    | (UInt32(pixel[1] & 0xFF) << 8)
                    | UInt32(pixel[2] & 0xFF)
                seen.insert(packed)
            }
        }
        return seen.count
    }

    private static func durationMilliseconds(_ duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1_000_000_000_000_000.0
    }

    private static func percentile(_ p: Double, sortedValues: [Double]) -> Double {
        guard !sortedValues.isEmpty else { return 0 }
        let clamped = min(1.0, max(0.0, p))
        let index = Int((Double(sortedValues.count - 1) * clamped).rounded(.toNearestOrAwayFromZero))
        return sortedValues[index]
    }

    private func currentPhysFootprintMiB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(task_self_trap(), task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return -1.0 }
        return Double(info.phys_footprint) / 1_048_576.0
    }

    private func currentOpenFDCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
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
}
