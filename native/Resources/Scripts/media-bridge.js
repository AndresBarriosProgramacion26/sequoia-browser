(() => {
  'use strict';

  const BRIDGE_SYMBOL = '__sequoiaMediaBridgeControl';
  if (Object.prototype.hasOwnProperty.call(globalThis, BRIDGE_SYMBOL)) {
    return;
  }

  // A131: Read explicit test-only fixture authorization once at startup and immediately delete it.
  // Ordinary Release builds (even on localhost) default to false and fail closed.
  const ALLOW_FIXTURE_HOOKS = globalThis.__sequoiaAllowFixtureHooks === true;
  try {
    delete globalThis.__sequoiaAllowFixtureHooks;
  } catch {
    // Ignore non-configurable property deletion failures.
  }

  const HANDLER_NAME = 'sequoiaMedia';
  const PROGRESS_THROTTLE_MS = 1000;
  const FULL_SCAN_INTERVAL_MS = 8000;
  const STRUCTURAL_DEBOUNCE_MS = 50;
  const MAX_TITLE_LENGTH = 240;
  const FLOATING_STYLE_ID = 'sequoia-floating-video-style';
  const FLOATING_TARGET_ATTR = 'data-sequoia-floating-target';
  const FLOATING_ANCESTOR_ATTR = 'data-sequoia-floating-ancestor';
  const FLOATING_ACTIVE_CLASS = 'sequoia-floating-active';
  const TRUSTED_GESTURE_WINDOW_MS = 2500;

  function currentRoutePathAndSearch() {
    try {
      return (
        (globalThis.location &&
          `${globalThis.location.pathname || ''}${globalThis.location.search || ''}`) ||
        ''
      );
    } catch {
      return '';
    }
  }

  let documentGeneration = 1;
  let lastRoutePathAndSearch = currentRoutePathAndSearch();
  let activeMediaElement = null;
  let activeMediaSrc = '';
  let lastProgressSentAt = 0;
  let lastFullScanAt = 0;
  let hasReportedActiveMedia = false;
  let structuralDebounceTimer = null;

  // A95: Strict per-element / per-player trusted user-intent tracking (reset cleanly on navigation).
  let trustedElements = new WeakSet();
  let directTrustedClickElements = new WeakSet();
  let trustedContainers = new WeakSet();
  let lastTrustedGestureAt = 0;
  let lastTrustedTarget = null;
  let playlistContinuationTrusted = false;

  // A130: Track pending single-shot rVFC handles with source & documentGeneration guards.
  let rvfcFrameCounts = new WeakMap();
  let rvfcPendingHandles = new WeakMap();

  // A111: Narrow reversible floating cinema presentation state (ZERO inline-style mutation).
  let isFloatingPresentationActive = false;
  let floatingTargetElement = null;
  let savedScrollX = 0;
  let savedScrollY = 0;
  let hasSavedScroll = false;
  let pendingSpaTimer = null;

  // A93, A121, A122, A142 & A143: Privacy-safe per-form/per-editor dirty-work & upload/RTC hooks
  // (ZERO reading or retaining of .value, .textContent, filenames, or payloads).
  const RECENT_UPLOAD_WINDOW_MS = 120000;
  const dirtyControlsByForm = new Map();
  const dirtyStandaloneEditors = new Set();
  const pendingMultipartForms = new Set();
  const selectedFileInputs = new Set();
  const observedLiveTracks = new Set();
  const observedMediaStreams = new WeakSet();
  let recentUploadActivityAt = 0;
  let hasEmittedDirtyState = false;
  let lastPostedDirtySignature = null;

  function getNowMs() {
    if (typeof performance !== 'undefined' && performance && typeof performance.now === 'function') {
      return performance.now();
    }
    return Date.now();
  }

  function getMessageHandler() {
    const wk = globalThis.webkit;
    const handlers = wk && wk.messageHandlers;
    const handler = handlers && handlers[HANDLER_NAME];
    return handler && typeof handler.postMessage === 'function' ? handler : null;
  }

  function postPayload(payload) {
    const handler = getMessageHandler();
    if (!handler) {
      return;
    }
    try {
      handler.postMessage(payload);
    } catch {
      // Ignore postMessage failures when the page is tearing down.
    }
  }

  function clampNumber(value, min, max) {
    if (typeof value !== 'number' || !Number.isFinite(value)) {
      return min;
    }
    return Math.min(max, Math.max(min, value));
  }

  function sanitizeTitle(raw) {
    if (typeof raw !== 'string') {
      return '';
    }
    const normalized = raw.replace(/\s+/g, ' ').trim();
    if (normalized.length <= MAX_TITLE_LENGTH) {
      return normalized;
    }
    return normalized.slice(0, MAX_TITLE_LENGTH);
  }

  function resolveMediaTitle(el) {
    try {
      const msTitle =
        navigator &&
        navigator.mediaSession &&
        navigator.mediaSession.metadata &&
        navigator.mediaSession.metadata.title;
      const cleanSessionTitle = sanitizeTitle(msTitle);
      if (cleanSessionTitle.length > 0) {
        return cleanSessionTitle;
      }
    } catch {
      // Ignore restricted mediaSession access.
    }

    const docTitle = sanitizeTitle(document.title || '');
    if (docTitle.length > 0) {
      return docTitle;
    }

    if (el) {
      const attrTitle = sanitizeTitle(el.getAttribute('title') || el.getAttribute('aria-label') || '');
      if (attrTitle.length > 0) {
        return attrTitle;
      }
    }

    return sanitizeTitle(location.hostname || 'Web Media') || 'Web Media';
  }

  function isMediaElement(node) {
    if (!node || typeof node !== 'object') {
      return false;
    }
    const tag = node.tagName;
    return tag === 'VIDEO' || tag === 'AUDIO';
  }

  function getMediaSourceKey(el) {
    if (!el) {
      return '';
    }
    if (typeof el.currentSrc === 'string' && el.currentSrc.length > 0) {
      return el.currentSrc;
    }
    if (typeof el.src === 'string' && el.src.length > 0) {
      return el.src;
    }
    return el.srcObject != null ? 'srcObject' : '';
  }

  function hasUsableSource(el) {
    if (!el || !el.isConnected) {
      return false;
    }
    if (typeof el.currentSrc === 'string' && el.currentSrc.length > 0) {
      return true;
    }
    if (typeof el.src === 'string' && el.src.length > 0) {
      return true;
    }
    if (el.srcObject != null) {
      return true;
    }
    return el.readyState > 0;
  }

  function isLoopbackYouTubeFixture() {
    if (!ALLOW_FIXTURE_HOOKS) {
      return false;
    }
    try {
      const host = ((location && location.hostname) || '').toLowerCase();
      const path = (location && location.pathname) || '';
      return (
        (host === '127.0.0.1' || host === 'localhost') &&
        (path.startsWith('/phase51/youtube-') || path.startsWith('/phase61/youtube-'))
      );
    } catch {
      return false;
    }
  }

  function isYouTubeHost() {
    const host = ((location && location.hostname) || '').toLowerCase();
    return (
      host === 'youtube.com' ||
      host.endsWith('.youtube.com') ||
      host === 'youtu.be' ||
      isLoopbackYouTubeFixture()
    );
  }

  function isYouTubePreviewVideo(el) {
    if (!el || el.tagName !== 'VIDEO' || !isYouTubeHost()) {
      return false;
    }
    try {
      if (typeof el.closest === 'function') {
        if (
          el.closest(
            'ytd-moving-thumbnail-renderer, .ytd-moving-thumbnail-renderer, #inline-preview-player, ytd-video-preview, ytd-thumbnail-overlay-inline-unplayable-renderer'
          )
        ) {
          return true;
        }
      }
    } catch {
      // Ignore selector errors.
    }
    return false;
  }

  function isYouTubePrimaryVideo(el) {
    if (!el || el.tagName !== 'VIDEO' || !isYouTubeHost()) {
      return false;
    }
    if (isYouTubePreviewVideo(el)) {
      return false;
    }
    try {
      if (typeof el.matches === 'function' && el.matches('#movie_player video.html5-main-video')) {
        return true;
      }
      if (typeof el.closest === 'function' && el.closest('#movie_player, ytd-player')) {
        return true;
      }
    } catch {
      // Ignore selector errors.
    }
    return false;
  }

  function isElementInAdContainer(el) {
    if (!el || typeof el.closest !== 'function') {
      return false;
    }
    try {
      return Boolean(el.closest('.ad-showing, .ad-interrupting, [data-ad="true"]'));
    } catch {
      return false;
    }
  }

  function hasYouTubeLiveBadge() {
    if (!isYouTubeHost()) {
      return false;
    }
    try {
      const player = document.querySelector('#movie_player, .html5-video-player');
      if (player && player.classList.contains('ytp-live')) {
        return true;
      }
      const badge = document.querySelector('.ytp-live-badge');
      if (badge && badge.offsetParent !== null) {
        return true;
      }
    } catch {
      // Ignore selector issues.
    }
    return false;
  }

  function isLiveMedia(el) {
    if (!el) {
      return false;
    }
    const dur = el.duration;
    if (dur === Infinity) {
      return true;
    }
    if (el.readyState >= 1 && !Number.isFinite(dur) && !Number.isNaN(dur)) {
      return true;
    }
    if (el.tagName === 'VIDEO' && hasYouTubeLiveBadge()) {
      return true;
    }
    return false;
  }

  function isDecorativeHiddenElement(el, skipComputedStyle) {
    try {
      if (el.getAttribute('aria-hidden') === 'true') {
        return true;
      }
      if (typeof el.closest === 'function' && el.closest('[aria-hidden="true"]')) {
        return true;
      }
      if (!skipComputedStyle && typeof globalThis.getComputedStyle === 'function') {
        const cs = globalThis.getComputedStyle(el);
        if (cs) {
          if (cs.display === 'none' || cs.visibility === 'hidden') {
            return true;
          }
          const opacity = parseFloat(cs.opacity);
          if (Number.isFinite(opacity) && opacity <= 0.01) {
            return true;
          }
        }
      }
    } catch {
      // Ignore computed style / selector failures.
    }
    return false;
  }

  function isElementFullscreenNow() {
    try {
      return Boolean(document.fullscreenElement || document.webkitFullscreenElement);
    } catch {
      return false;
    }
  }

  function isSystemPiPForElement(el) {
    if (!el || el.tagName !== 'VIDEO') {
      return false;
    }
    try {
      if (document.pictureInPictureElement === el) {
        return true;
      }
      if (el.webkitPresentationMode === 'picture-in-picture') {
        return true;
      }
    } catch {
      // Ignore PiP property access errors.
    }
    return false;
  }

  function currentPresentationMode(el) {
    if (isElementFullscreenNow()) {
      return 'elementFullscreen';
    }
    if (isSystemPiPForElement(el)) {
      return 'systemPiP';
    }
    if (isFloatingPresentationActive) {
      return 'floating';
    }
    return 'inline';
  }

  // MARK: - A95 & A131 Trusted Media Intent Classification

  function hasActiveUserActivation() {
    try {
      return Boolean(navigator && navigator.userActivation && navigator.userActivation.isActive);
    } catch {
      return false;
    }
  }

  function isExplicitFixtureTestPlay(el) {
    if (!ALLOW_FIXTURE_HOOKS) {
      return false;
    }
    // Only our local integration fixtures (with explicit __sequoiaAllowFixtureHooks) simulate a trusted play gesture.
    return (
      el?.dataset?.sequoiaTestPlay === '1' &&
      (location.hostname === '127.0.0.1' || location.hostname === 'localhost') &&
      (location.pathname.startsWith('/phase51/') ||
        location.pathname.startsWith('/phase61/') ||
        location.pathname.startsWith('/phase62/'))
    );
  }

  function findPlayerContainerForNode(node) {
    if (!node || typeof node.closest !== 'function') {
      return null;
    }
    try {
      return node.closest('#movie_player, .html5-video-player, ytd-player, video, audio');
    } catch {
      return null;
    }
  }

  function markElementTrusted(el, directClick) {
    if (!isMediaElement(el)) {
      return;
    }
    trustedElements.add(el);
    if (directClick) {
      directTrustedClickElements.add(el);
    }
    const container = findPlayerContainerForNode(el);
    if (container) {
      trustedContainers.add(container);
    }
  }

  function isWithinTrustedContainer(el) {
    let cursor = el;
    while (cursor && cursor !== document.documentElement) {
      if (trustedContainers.has(cursor)) {
        return true;
      }
      cursor = cursor.parentElement;
    }
    return false;
  }

  function isElementRelatedToRecentGesture(el) {
    if (!lastTrustedTarget || Date.now() - lastTrustedGestureAt > TRUSTED_GESTURE_WINDOW_MS) {
      return false;
    }
    if (lastTrustedTarget === el) {
      return true;
    }
    const targetContainer = findPlayerContainerForNode(lastTrustedTarget);
    const elContainer = findPlayerContainerForNode(el);
    if (targetContainer && elContainer && targetContainer === elContainer) {
      return true;
    }
    if (targetContainer && typeof targetContainer.contains === 'function' && targetContainer.contains(el)) {
      return true;
    }
    return false;
  }

  function hasTrustedIntentForElement(el) {
    if (!isMediaElement(el)) {
      return false;
    }
    if (trustedElements.has(el) || isWithinTrustedContainer(el)) {
      return true;
    }
    if (isExplicitFixtureTestPlay(el)) {
      return true;
    }
    if (playlistContinuationTrusted && isYouTubePrimaryVideo(el)) {
      trustedElements.add(el);
      return true;
    }
    return false;
  }

  function recordTrustedInteraction(event) {
    if (!event || event.isTrusted !== true) {
      return;
    }
    const target = event.target;
    if (!target || typeof target !== 'object') {
      return;
    }

    if (event.type === 'keydown') {
      const tag = target.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || target.isContentEditable) {
        return;
      }
      const key = event.key;
      const isMediaKey =
        key === ' ' ||
        key === 'k' ||
        key === 'K' ||
        key === 'Enter' ||
        key === 'MediaPlayPause' ||
        key === 'm' ||
        key === 'M';
      if (!isMediaKey) {
        return;
      }
      lastTrustedGestureAt = Date.now();
      lastTrustedTarget = activeMediaElement || target;
      if (activeMediaElement && hasUsableSource(activeMediaElement)) {
        markElementTrusted(activeMediaElement, true);
      }
      return;
    }

    // pointerdown / click
    lastTrustedGestureAt = Date.now();
    lastTrustedTarget = target;

    const container = findPlayerContainerForNode(target);
    if (!container) {
      return;
    }

    trustedContainers.add(container);
    if (isMediaElement(container)) {
      markElementTrusted(container, true);
    } else if (typeof container.querySelectorAll === 'function') {
      const nestedMedia = container.querySelectorAll('video, audio');
      for (let i = 0; i < nestedMedia.length; i += 1) {
        markElementTrusted(nestedMedia[i], true);
      }
    }
  }

  function resetTrustedIntentForRouteChange() {
    const hadTrustedYTPrimary = Boolean(
      activeMediaElement &&
        hasTrustedIntentForElement(activeMediaElement) &&
        isYouTubePrimaryVideo(activeMediaElement)
    );
    trustedElements = new WeakSet();
    directTrustedClickElements = new WeakSet();
    trustedContainers = new WeakSet();
    lastTrustedGestureAt = 0;
    lastTrustedTarget = null;
    playlistContinuationTrusted = hadTrustedYTPrimary;
  }

  // MARK: - A112 & A130 Real Video Frame Telemetry with Handle Cancellation

  function cancelPendingVideoFrameSample(el, clearCount) {
    if (!el) {
      return;
    }
    const pending = rvfcPendingHandles.get(el);
    if (pending) {
      rvfcPendingHandles.delete(el);
      if (typeof el.cancelVideoFrameCallback === 'function' && pending.id !== undefined) {
        try {
          el.cancelVideoFrameCallback(pending.id);
        } catch {
          // Ignore cancellation errors on torn-down elements.
        }
      }
    }
    if (clearCount) {
      rvfcFrameCounts.delete(el);
    }
  }

  // A single outstanding sample per element. Never re-arm from the callback:
  // the next progress event or explicit probe decides whether another sample is needed.
  function sampleNextVideoFrame(el) {
    if (
      typeof el.requestVideoFrameCallback !== 'function' ||
      el.paused ||
      el.ended ||
      !el.isConnected ||
      rvfcPendingHandles.has(el)
    ) {
      return;
    }
    const expectedSrc = getMediaSourceKey(el);
    const expectedGen = documentGeneration;
    const entry = { id: undefined, src: expectedSrc, gen: expectedGen };
    rvfcPendingHandles.set(el, entry);
    try {
      const handleId = el.requestVideoFrameCallback((_, metadata) => {
        if (rvfcPendingHandles.get(el) === entry) {
          rvfcPendingHandles.delete(el);
        }
        if (
          !el.isConnected ||
          getMediaSourceKey(el) !== entry.src ||
          documentGeneration !== entry.gen
        ) {
          return;
        }
        if (Number.isFinite(metadata?.presentedFrames)) {
          rvfcFrameCounts.set(el, Math.max(0, Math.floor(metadata.presentedFrames)));
        }
      });
      entry.id = handleId;
    } catch {
      if (rvfcPendingHandles.get(el) === entry) {
        rvfcPendingHandles.delete(el);
      }
    }
  }

  function readVideoFrameTelemetry(el) {
    if (!el || el.tagName !== 'VIDEO') {
      return { totalVideoFrames: 0, droppedVideoFrames: 0 };
    }
    let qualityTotal = 0;
    let qualityDropped = 0;
    let qualityAvailable = false;
    try {
      if (typeof el.getVideoPlaybackQuality === 'function') {
        const q = el.getVideoPlaybackQuality();
        if (q) {
          if (typeof q.totalVideoFrames === 'number' && Number.isFinite(q.totalVideoFrames)) {
            qualityTotal = Math.max(0, Math.round(q.totalVideoFrames));
            qualityAvailable = qualityTotal > 0;
          }
          if (typeof q.droppedVideoFrames === 'number' && Number.isFinite(q.droppedVideoFrames)) {
            qualityDropped = Math.max(0, Math.round(q.droppedVideoFrames));
          }
        }
      }
    } catch {
      qualityAvailable = false;
      qualityTotal = 0;
    }
    // WebKit normally provides cumulative counters without any per-frame JS.
    // Fall back to a single-shot rVFC sample only when quality counters are absent, zero, or threw.
    if (!qualityAvailable) {
      sampleNextVideoFrame(el);
    }
    const rvfcTotal = rvfcFrameCounts.get(el) || 0;
    return {
      totalVideoFrames: qualityTotal > 0 ? qualityTotal : rvfcTotal,
      droppedVideoFrames: qualityDropped,
    };
  }

  function computeVideoRectValid(el, rect, isHidden) {
    if (!el || el.tagName !== 'VIDEO') {
      return true;
    }
    if (isHidden || !rect) {
      return false;
    }
    const width = Number.isFinite(rect.width) ? rect.width : 0;
    const height = Number.isFinite(rect.height) ? rect.height : 0;
    if (width < 16 || height < 16) {
      return false;
    }
    if (!isFloatingPresentationActive) {
      return true;
    }
    const vpWidth = Number.isFinite(globalThis.innerWidth) ? globalThis.innerWidth : 0;
    const vpHeight = Number.isFinite(globalThis.innerHeight) ? globalThis.innerHeight : 0;
    if (vpWidth <= 0 || vpHeight <= 0) {
      return true;
    }
    return rect.right > 0 && rect.bottom > 0 && rect.left < vpWidth && rect.top < vpHeight;
  }

  function hasActiveCaptionTrack(el) {
    if (!el || !el.textTracks) {
      return false;
    }
    try {
      for (let i = 0; i < el.textTracks.length; i += 1) {
        const track = el.textTracks[i];
        if (track && track.mode === 'showing') {
          return true;
        }
      }
    } catch {
      return false;
    }
    return false;
  }

  // MARK: - Primary Media Scoring & State Serialization

  function measureMediaElement(el, options) {
    const skipComputedStyle = Boolean(options && options.skipComputedStyle === true);
    const isVideo = el.tagName === 'VIDEO';
    let rect = null;
    let rectWidth = 0;
    let rectHeight = 0;
    if (isVideo) {
      try {
        rect = el.getBoundingClientRect();
        rectWidth = Number.isFinite(rect.width) ? rect.width : 0;
        rectHeight = Number.isFinite(rect.height) ? rect.height : 0;
      } catch {
        rect = null;
        rectWidth = 0;
        rectHeight = 0;
      }
    }

    const naturalWidth = isVideo && Number.isFinite(el.videoWidth) ? el.videoWidth : 0;
    const naturalHeight = isVideo && Number.isFinite(el.videoHeight) ? el.videoHeight : 0;
    const videoWidth = Math.max(0, Math.round(naturalWidth > 0 ? naturalWidth : rectWidth));
    const videoHeight = Math.max(0, Math.round(naturalHeight > 0 ? naturalHeight : rectHeight));

    const meetsNaturalSize = naturalWidth >= 160 && naturalHeight >= 90;
    const meetsRenderedSize = rectWidth >= 160 && rectHeight >= 90;
    const isTinyRendered = isVideo && rectWidth > 0 && rectHeight > 0 && (rectWidth < 160 || rectHeight < 90);
    const meetsVideoSize = isVideo && !isTinyRendered && (meetsNaturalSize || meetsRenderedSize);

    const isPlaying = !el.paused && !el.ended;
    const hasCurrentData =
      el.readyState >= 2 || (el.readyState >= 1 && Boolean(el.seeking) && meetsNaturalSize);
    const isAudible = !el.muted && el.volume > 0;
    const isSystemPiP = isSystemPiPForElement(el);
    const isElementFullscreen = isElementFullscreenNow();
    const isYTPrimary = isYouTubePrimaryVideo(el);
    const isYTPreview = isYouTubePreviewVideo(el);
    const isHidden = isDecorativeHiddenElement(el, skipComputedStyle);
    const isAdContainer = isElementInAdContainer(el);
    const hasTrustedIntent = hasTrustedIntentForElement(el);
    const videoRectValid = computeVideoRectValid(el, rect, isHidden);

    const isUnclickedAd = isAdContainer && !directTrustedClickElements.has(el);
    const isDecorativeBackground = isHidden || isYTPreview || isUnclickedAd;

    const isPrimaryCandidate = Boolean(
      isVideo &&
        isPlaying &&
        hasCurrentData &&
        meetsVideoSize &&
        videoRectValid &&
        hasUsableSource(el) &&
        hasTrustedIntent &&
        !isSystemPiP &&
        !isElementFullscreen &&
        !isDecorativeBackground
    );

    const area = Math.min(videoWidth * videoHeight, 1920 * 1080);

    let score = 0;
    if (isPlaying) score += 1000;
    if (hasCurrentData) score += 150;
    if (isVideo) score += 200;
    if (meetsVideoSize) score += 320;
    if (hasTrustedIntent) score += 700;
    if (isAudible) score += 250;
    if (isYTPrimary) score += 900;
    if (isPrimaryCandidate) score += 600;
    if (isYTPreview) score -= 1400;
    if (isHidden) score -= 1200;
    if (isUnclickedAd) score -= 900;
    if (!hasTrustedIntent && el.muted) score -= 850;
    if (el === activeMediaElement) score += 75;
    if (isSystemPiP) score += 400;
    score += Math.round(area / 4096);

    return {
      el,
      isVideo,
      isPlaying,
      isAudible,
      videoWidth,
      videoHeight,
      meetsVideoSize,
      isSystemPiP,
      isElementFullscreen,
      isYTPrimary,
      isYTPreview,
      isHidden,
      hasTrustedIntent,
      videoRectValid,
      isPrimaryCandidate,
      score,
    };
  }

  function selectPrimaryMediaElement(preferredEl) {
    lastFullScanAt = getNowMs();
    let nodes;
    try {
      nodes = document.querySelectorAll('video, audio');
    } catch {
      nodes = [];
    }

    let best = null;
    for (let i = 0; i < nodes.length; i += 1) {
      const candidate = nodes[i];
      if (!hasUsableSource(candidate)) {
        continue;
      }
      const metrics = measureMediaElement(candidate);
      if (candidate === preferredEl && metrics.isPlaying && !metrics.isYTPreview) {
        metrics.score += 120;
      }
      if (!best || metrics.score > best.score) {
        best = metrics;
      }
    }

    if (best) {
      return best;
    }

    if (preferredEl && hasUsableSource(preferredEl)) {
      return measureMediaElement(preferredEl);
    }

    if (activeMediaElement && hasUsableSource(activeMediaElement)) {
      return measureMediaElement(activeMediaElement);
    }

    return null;
  }

  function buildStatePayload(metrics) {
    const el = metrics.el;
    const frameTelemetry = readVideoFrameTelemetry(el);
    const live = isLiveMedia(el);
    const rawDuration = el.duration;
    const duration =
      !live && typeof rawDuration === 'number' && Number.isFinite(rawDuration) && rawDuration > 0
        ? rawDuration
        : null;
    const rawCurrentTime = el.currentTime;
    const currentTime =
      typeof rawCurrentTime === 'number' && Number.isFinite(rawCurrentTime) && rawCurrentTime >= 0
        ? rawCurrentTime
        : 0;
    const volume = clampNumber(el.volume, 0, 1);
    const isMuted = Boolean(el.muted || volume === 0);
    const isPlaying = Boolean(!el.paused && !el.ended);
    const readyState = Number.isInteger(el.readyState) ? el.readyState : 0;
    const networkState = Number.isInteger(el.networkState) ? el.networkState : 0;
    const playbackRate =
      typeof el.playbackRate === 'number' && Number.isFinite(el.playbackRate)
        ? el.playbackRate
        : 1.0;
    const canControl = Boolean(
      el.isConnected && typeof el.play === 'function' && typeof el.pause === 'function'
    );

    return {
      type: 'state',
      documentGeneration,
      title: resolveMediaTitle(el),
      isPlaying,
      isMuted,
      volume,
      currentTime,
      duration,
      isLive: live,
      hasVideo: metrics.isVideo,
      videoWidth: metrics.videoWidth,
      videoHeight: metrics.videoHeight,
      isPrimaryCandidate: metrics.isPrimaryCandidate,
      isSystemPiP: metrics.isSystemPiP,
      isUserInitiated: metrics.hasTrustedIntent,
      hasTrustedMediaIntent: metrics.hasTrustedIntent,
      isElementFullscreen: metrics.isElementFullscreen,
      readyState,
      networkState,
      totalVideoFrames: frameTelemetry.totalVideoFrames,
      droppedVideoFrames: frameTelemetry.droppedVideoFrames,
      videoRectValid: metrics.videoRectValid,
      playbackRate,
      hasActiveCaptionTrack: hasActiveCaptionTrack(el),
      isLooping: Boolean(el.loop),
      canControl,
    };
  }

  function emitClearedIfNeeded() {
    if (!hasReportedActiveMedia) {
      return;
    }
    if (activeMediaElement) {
      cancelPendingVideoFrameSample(activeMediaElement, true);
    }
    hasReportedActiveMedia = false;
    activeMediaElement = null;
    activeMediaSrc = '';
    lastProgressSentAt = 0;
    postPayload({
      type: 'cleared',
      documentGeneration,
    });
  }

  function syncFloatingTargetIfActive(selected) {
    if (!isFloatingPresentationActive || isElementFullscreenNow() || !selected || !selected.isVideo) {
      return;
    }
    const desiredTarget = resolveFloatingContainer(selected.el);
    if (!desiredTarget || !desiredTarget.isConnected) {
      return;
    }
    if (desiredTarget !== floatingTargetElement || !document.getElementById(FLOATING_STYLE_ID)) {
      applyFloatingPresentationDOM(desiredTarget);
    }
  }

  function cancelPendingStructuralEvaluation() {
    if (structuralDebounceTimer !== null && typeof clearTimeout === 'function') {
      clearTimeout(structuralDebounceTimer);
      structuralDebounceTimer = null;
    }
  }

  function postSelectedMetrics(selected) {
    activeMediaElement = selected.el;
    activeMediaSrc = getMediaSourceKey(selected.el);

    if (isFloatingPresentationActive && (selected.isPrimaryCandidate || selected.isYTPrimary)) {
      syncFloatingTargetIfActive(selected);
    }

    const payload = buildStatePayload(selected);
    lastProgressSentAt = getNowMs();
    hasReportedActiveMedia = true;
    postPayload(payload);
  }

  function evaluateAndPost(preferredEl) {
    cancelPendingStructuralEvaluation();
    const selected = selectPrimaryMediaElement(preferredEl);
    if (!selected) {
      emitClearedIfNeeded();
      return;
    }
    postSelectedMetrics(selected);
  }

  function scheduleCoalescedEvaluation(preferredEl) {
    if (typeof setTimeout !== 'function') {
      evaluateAndPost(preferredEl);
      return;
    }
    cancelPendingStructuralEvaluation();
    structuralDebounceTimer = setTimeout(() => {
      structuralDebounceTimer = null;
      evaluateAndPost(preferredEl);
    }, STRUCTURAL_DEBOUNCE_MS);
  }

  function handleMediaEvent(event) {
    const target = event && event.target;
    if (!isMediaElement(target)) {
      return;
    }

    const eventType = event.type;

    if (eventType === 'play' || eventType === 'playing') {
      // A95: Grant trusted intent ONLY on real browser user activation, related trusted gesture,
      // explicit fixture marker (when ALLOW_FIXTURE_HOOKS), or YouTube playlist continuation.
      if (hasActiveUserActivation() || isElementRelatedToRecentGesture(target)) {
        markElementTrusted(target, false);
      } else if (playlistContinuationTrusted && isYouTubePrimaryVideo(target)) {
        markElementTrusted(target, false);
      }
    }

    if (eventType === 'timeupdate') {
      const now = getNowMs();
      // Coalesce progress across the document before scanning nodes or forcing layout.
      if (activeMediaElement?.isConnected && now - lastProgressSentAt < PROGRESS_THROTTLE_MS) {
        return;
      }

      const candidate = activeMediaElement?.isConnected ? activeMediaElement : target;

      // A127 Hotspot #7: Skip progress IPC for hidden, muted background media not in floating/PiP.
      if (
        document.hidden === true &&
        (candidate.muted || candidate.volume === 0) &&
        !isFloatingPresentationActive &&
        !isSystemPiPForElement(candidate)
      ) {
        return;
      }

      // Fast-path: steady-state playing active element with unchanged src skips DOM querySelectorAll & getComputedStyle.
      const currentSrc = getMediaSourceKey(candidate);
      if (
        candidate === activeMediaElement &&
        candidate.isConnected &&
        !candidate.paused &&
        !candidate.ended &&
        currentSrc === activeMediaSrc &&
        now - lastFullScanAt < FULL_SCAN_INTERVAL_MS
      ) {
        const fastMetrics = measureMediaElement(candidate, { skipComputedStyle: true });
        postSelectedMetrics(fastMetrics);
        return;
      }

      evaluateAndPost(candidate);
      return;
    }

    if (eventType === 'emptied') {
      cancelPendingVideoFrameSample(target, true);
      if (target === activeMediaElement) {
        evaluateAndPost(null);
      }
      return;
    }

    if (eventType === 'pause' || eventType === 'ended') {
      cancelPendingVideoFrameSample(target, false);
      evaluateAndPost(target);
      return;
    }

    if (
      eventType === 'loadedmetadata' ||
      eventType === 'loadeddata' ||
      eventType === 'canplay' ||
      eventType === 'resize'
    ) {
      scheduleCoalescedEvaluation(target);
      return;
    }

    evaluateAndPost(target);
  }

  function handleFullscreenEvent() {
    if (isElementFullscreenNow() && isFloatingPresentationActive) {
      exitFloatingPresentation({ restoreScroll: false });
    }
    evaluateAndPost(activeMediaElement);
  }

  // MARK: - A111 Narrow, Strictly Reversible Floating CSS (Zero Inline-Style Clobbering)

  function resolveFloatingContainer(videoEl) {
    if (!videoEl || videoEl.tagName !== 'VIDEO') {
      return null;
    }
    try {
      if (isYouTubeHost()) {
        const ytMoviePlayer = videoEl.closest('#movie_player');
        if (ytMoviePlayer) {
          return ytMoviePlayer;
        }
        const ytPlayer = videoEl.closest('.html5-video-player');
        if (ytPlayer) {
          return ytPlayer;
        }
      }
    } catch {
      // Fall back directly to the video element.
    }
    return videoEl;
  }

  function ancestorBreaksFixedPositioning(element) {
    if (!element || typeof globalThis.getComputedStyle !== 'function') {
      return false;
    }
    try {
      const cs = globalThis.getComputedStyle(element);
      if (!cs) {
        return false;
      }
      if (cs.transform && cs.transform !== 'none') {
        return true;
      }
      if (cs.filter && cs.filter !== 'none') {
        return true;
      }
      if (cs.perspective && cs.perspective !== 'none') {
        return true;
      }
      if (cs.backdropFilter && cs.backdropFilter !== 'none') {
        return true;
      }
      if (cs.contain && /\b(layout|paint|strict|content)\b/.test(cs.contain)) {
        return true;
      }
      if (cs.willChange && /\b(transform|filter|perspective)\b/.test(cs.willChange)) {
        return true;
      }
    } catch {
      return false;
    }
    return false;
  }

  function clearFloatingTagsOnly() {
    try {
      const markedTargets = document.querySelectorAll(`[${FLOATING_TARGET_ATTR}]`);
      for (let i = 0; i < markedTargets.length; i += 1) {
        markedTargets[i].removeAttribute(FLOATING_TARGET_ATTR);
      }
      const markedAncestors = document.querySelectorAll(`[${FLOATING_ANCESTOR_ATTR}]`);
      for (let i = 0; i < markedAncestors.length; i += 1) {
        markedAncestors[i].removeAttribute(FLOATING_ANCESTOR_ATTR);
      }
    } catch {
      // Ignore cleanup errors during teardown.
    }
    floatingTargetElement = null;
  }

  function ensureFloatingStyleElement() {
    let styleEl = document.getElementById(FLOATING_STYLE_ID);
    if (!styleEl) {
      styleEl = document.createElement('style');
      styleEl.id = FLOATING_STYLE_ID;
      styleEl.textContent = [
        `html.${FLOATING_ACTIVE_CLASS},`,
        `body.${FLOATING_ACTIVE_CLASS} {`,
        '  overflow: hidden !important;',
        '}',
        `html.${FLOATING_ACTIVE_CLASS} [${FLOATING_ANCESTOR_ATTR}="1"] {`,
        '  transform: none !important;',
        '  filter: none !important;',
        '  perspective: none !important;',
        '  backdrop-filter: none !important;',
        '  contain: none !important;',
        '  will-change: auto !important;',
        '  overflow: visible !important;',
        '}',
        `html.${FLOATING_ACTIVE_CLASS} [${FLOATING_TARGET_ATTR}="1"]:not(:fullscreen):not(:-webkit-full-screen) {`,
        '  position: fixed !important;',
        '  inset: 0 !important;',
        '  left: 0 !important;',
        '  top: 0 !important;',
        '  width: 100vw !important;',
        '  height: 100vh !important;',
        '  max-width: 100vw !important;',
        '  max-height: 100vh !important;',
        '  z-index: 2147483640 !important;',
        '  background: #000 !important;',
        '  margin: 0 !important;',
        '  padding: 0 !important;',
        '  transform: none !important;',
        '  object-fit: contain !important;',
        '}',
        `html.${FLOATING_ACTIVE_CLASS} [${FLOATING_TARGET_ATTR}="1"]:not(:fullscreen):not(:-webkit-full-screen) .html5-video-container,`,
        `html.${FLOATING_ACTIVE_CLASS} [${FLOATING_TARGET_ATTR}="1"]:not(:fullscreen):not(:-webkit-full-screen) video {`,
        '  position: absolute !important;',
        '  inset: 0 !important;',
        '  left: 0 !important;',
        '  top: 0 !important;',
        '  width: 100% !important;',
        '  height: 100% !important;',
        '  max-width: 100% !important;',
        '  max-height: 100% !important;',
        '  transform: none !important;',
        '  object-fit: contain !important;',
        '}',
      ].join('\n');
      (document.head || document.documentElement).appendChild(styleEl);
    }
    return styleEl;
  }

  function applyFloatingPresentationDOM(target) {
    clearFloatingTagsOnly();
    ensureFloatingStyleElement();

    floatingTargetElement = target;
    target.setAttribute(FLOATING_TARGET_ATTR, '1');

    // Selective containing-block tagging: ONLY tag ancestors that actually break position: fixed.
    let cursor = target.parentElement;
    while (cursor && cursor !== document.documentElement) {
      if (ancestorBreaksFixedPositioning(cursor)) {
        cursor.setAttribute(FLOATING_ANCESTOR_ATTR, '1');
      }
      cursor = cursor.parentElement;
    }

    if (document.documentElement) {
      document.documentElement.classList.add(FLOATING_ACTIVE_CLASS);
    }
    if (document.body) {
      document.body.classList.add(FLOATING_ACTIVE_CLASS);
    }
  }

  function exitFloatingPresentation(options) {
    const shouldRestoreScroll = !(options && options.restoreScroll === false);
    const restoreX = savedScrollX;
    const restoreY = savedScrollY;
    const hadScroll = hasSavedScroll;
    const wasActive = isFloatingPresentationActive || Boolean(document.getElementById(FLOATING_STYLE_ID));

    clearFloatingTagsOnly();

    try {
      const styleEl = document.getElementById(FLOATING_STYLE_ID);
      if (styleEl && styleEl.parentNode) {
        styleEl.parentNode.removeChild(styleEl);
      }
      if (document.documentElement) {
        document.documentElement.classList.remove(FLOATING_ACTIVE_CLASS);
      }
      if (document.body) {
        document.body.classList.remove(FLOATING_ACTIVE_CLASS);
      }
    } catch {
      // Ignore cleanup errors during teardown.
    }

    isFloatingPresentationActive = false;
    hasSavedScroll = false;
    savedScrollX = 0;
    savedScrollY = 0;

    if (wasActive && typeof globalThis.requestAnimationFrame === 'function') {
      globalThis.requestAnimationFrame(() => {
        try {
          if (shouldRestoreScroll && hadScroll && typeof globalThis.scrollTo === 'function') {
            globalThis.scrollTo(restoreX, restoreY);
          }
          globalThis.dispatchEvent(new Event('resize'));
        } catch {
          // Ignore post-exit layout errors.
        }
      });
    }

    return true;
  }

  function enterFloatingPresentation(videoEl) {
    if (isElementFullscreenNow()) {
      return { status: 'invalidState', detail: 'Cannot enter floating presentation while fullscreen is active.' };
    }
    const target = resolveFloatingContainer(videoEl);
    if (!target || !target.isConnected) {
      return { status: 'unavailableMedia', detail: 'No connected video element available for floating presentation.' };
    }

    try {
      if (!isFloatingPresentationActive) {
        savedScrollX = Number.isFinite(globalThis.scrollX) ? globalThis.scrollX : 0;
        savedScrollY = Number.isFinite(globalThis.scrollY) ? globalThis.scrollY : 0;
        hasSavedScroll = true;
      }

      applyFloatingPresentationDOM(target);
      isFloatingPresentationActive = true;
      return { status: 'success', detail: null };
    } catch {
      exitFloatingPresentation({ restoreScroll: false });
      return { status: 'invalidState', detail: 'Failed to apply floating presentation styles.' };
    }
  }

  // MARK: - A93, A121, A122, A142 & A143 Privacy-Safe Per-Form Dirty-Work & Activity Evidence Hooks

  function isElementStillConnected(el) {
    return Boolean(el && el.isConnected !== false);
  }

  function resolveOwningForm(target) {
    if (!target || typeof target !== 'object') {
      return null;
    }
    try {
      if (target.form && target.form.tagName === 'FORM') {
        return target.form;
      }
      if (typeof target.closest === 'function') {
        const nearest = target.closest('form');
        if (nearest && nearest.tagName === 'FORM') {
          return nearest;
        }
      }
    } catch {
      return null;
    }
    return null;
  }

  function isTrackableEditableElement(target) {
    if (!target || typeof target !== 'object') {
      return false;
    }
    const tag = target.tagName;
    if (tag === 'TEXTAREA' || tag === 'SELECT') {
      return true;
    }
    if (tag === 'INPUT') {
      const inputType = typeof target.type === 'string' ? target.type.toLowerCase() : 'text';
      if (
        inputType === 'search' ||
        inputType === 'button' ||
        inputType === 'submit' ||
        inputType === 'reset' ||
        inputType === 'image' ||
        inputType === 'hidden'
      ) {
        return false;
      }
      return true;
    }
    if (target.isContentEditable === true) {
      return true;
    }
    try {
      if (typeof target.closest === 'function') {
        return Boolean(target.closest('[contenteditable]:not([contenteditable="false"])'));
      }
    } catch {
      return false;
    }
    return false;
  }

  function markEditableElementDirty(target) {
    // Strictly reference/boolean-only: NEVER read target.value, target.textContent, filenames, or passwords.
    const form = resolveOwningForm(target);
    if (form) {
      let controls = dirtyControlsByForm.get(form);
      if (!controls) {
        controls = new Set();
        dirtyControlsByForm.set(form, controls);
      }
      controls.add(target);
    } else {
      dirtyStandaloneEditors.add(target);
    }
  }

  function hasAnyDirtyFormOrEditor() {
    for (const [form, controls] of dirtyControlsByForm) {
      if (!isElementStillConnected(form)) {
        dirtyControlsByForm.delete(form);
        continue;
      }
      for (const control of controls) {
        if (!isElementStillConnected(control)) {
          controls.delete(control);
        }
      }
      if (controls.size === 0) {
        dirtyControlsByForm.delete(form);
      } else {
        return true;
      }
    }
    for (const editor of dirtyStandaloneEditors) {
      if (!isElementStillConnected(editor)) {
        dirtyStandaloneEditors.delete(editor);
      } else {
        return true;
      }
    }
    return false;
  }

  function clearAllDirtyAndUploadState() {
    dirtyControlsByForm.clear();
    dirtyStandaloneEditors.clear();
    pendingMultipartForms.clear();
    selectedFileInputs.clear();
    observedLiveTracks.clear();
    recentUploadActivityAt = 0;
  }

  function checkBeforeUnloadHandler() {
    try {
      const hasWindowHandler = typeof globalThis.onbeforeunload === 'function';
      const hasBodyAttr = Boolean(document.body && document.body.hasAttribute('onbeforeunload'));
      return { value: hasWindowHandler || hasBodyAttr, ok: true };
    } catch {
      return { value: false, ok: false };
    }
  }

  function hasObservedBeforeUnloadHandler() {
    return checkBeforeUnloadHandler().value;
  }

  function hasRecentUploadWindowActive() {
    if (recentUploadActivityAt <= 0) {
      return false;
    }
    const elapsed = getNowMs() - recentUploadActivityAt;
    if (elapsed >= 0 && elapsed <= RECENT_UPLOAD_WINDOW_MS) {
      return true;
    }
    recentUploadActivityAt = 0;
    return false;
  }

  function formHasSelectedFiles(form) {
    if (!form) {
      return false;
    }
    for (const input of selectedFileInputs) {
      if (!isElementStillConnected(input)) {
        selectedFileInputs.delete(input);
        continue;
      }
      if (resolveOwningForm(input) === form && input.files && input.files.length > 0) {
        return true;
      }
    }
    try {
      if (typeof form.getElementsByTagName === 'function') {
        const inputs = form.getElementsByTagName('input');
        for (let i = 0; i < inputs.length; i += 1) {
          const input = inputs[i];
          if (
            input &&
            typeof input.type === 'string' &&
            input.type.toLowerCase() === 'file' &&
            input.files &&
            input.files.length > 0
          ) {
            return true;
          }
        }
      }
    } catch {
      return false;
    }
    return false;
  }

  function observeMediaStreamTracks(stream) {
    if (!stream || typeof stream.getTracks !== 'function') {
      return { hasLive: false, ok: true };
    }
    try {
      if (!observedMediaStreams.has(stream) && typeof stream.addEventListener === 'function') {
        observedMediaStreams.add(stream);
        stream.addEventListener(
          'addtrack',
          (ev) => {
            const track = ev && ev.track;
            if (track && track.readyState === 'live') {
              observedLiveTracks.add(track);
            }
          },
          { passive: true }
        );
      }
      const tracks = stream.getTracks();
      if (!tracks) {
        return { hasLive: false, ok: true };
      }
      let hasLive = false;
      for (let i = 0; i < tracks.length; i += 1) {
        const track = tracks[i];
        if (track && track.readyState === 'live') {
          observedLiveTracks.add(track);
          hasLive = true;
        }
      }
      return { hasLive, ok: true };
    } catch {
      return { hasLive: false, ok: false };
    }
  }

  // A143: Positive, complete, and conservative activity safety evidence probe.
  // ZERO querySelectorAll, ZERO getBoundingClientRect, ZERO rVFC, ZERO value/filename inspection.
  function evaluateActivityProbe() {
    let isComplete = true;
    let hasUncertain = false;

    // 1. Dirty form & standalone editor evaluation
    let hasUnsavedChanges = false;
    try {
      hasUnsavedChanges = hasAnyDirtyFormOrEditor();
    } catch {
      isComplete = false;
      hasUncertain = true;
    }

    // 2. beforeunload handler check
    const beforeUnloadCheck = checkBeforeUnloadHandler();
    if (!beforeUnloadCheck.ok) {
      isComplete = false;
      hasUncertain = true;
    }

    // 3. Active uploads, file selections, cleared file inputs, and dropped files
    let hasActiveUpload = false;
    try {
      for (const form of pendingMultipartForms) {
        if (!isElementStillConnected(form)) {
          pendingMultipartForms.delete(form);
        } else {
          hasActiveUpload = true;
        }
      }

      for (const input of selectedFileInputs) {
        if (!isElementStillConnected(input)) {
          selectedFileInputs.delete(input);
          continue;
        }
        const files = input.files;
        if (files && files.length > 0) {
          hasActiveUpload = true;
        } else {
          // File input had files selected and was programmatically cleared without an explicit reset:
          // conservatively protect the in-flight upload for the bounded window.
          selectedFileInputs.delete(input);
          recentUploadActivityAt = getNowMs();
        }
      }

      if (hasRecentUploadWindowActive()) {
        hasActiveUpload = true;
        hasUncertain = true;
      }

      if (typeof document.getElementsByTagName !== 'function') {
        isComplete = false;
        hasUncertain = true;
      } else {
        const inputs = document.getElementsByTagName('input');
        for (let i = 0; i < inputs.length; i += 1) {
          const input = inputs[i];
          if (
            input &&
            typeof input.type === 'string' &&
            input.type.toLowerCase() === 'file' &&
            input.files &&
            input.files.length > 0
          ) {
            selectedFileInputs.add(input);
            hasActiveUpload = true;
          }
        }
      }
    } catch {
      isComplete = false;
      hasUncertain = true;
    }

    // 4. Live MediaStream / WebRTC capture tracks on <video> and <audio>
    let hasActiveRealtime = false;
    try {
      for (const track of observedLiveTracks) {
        if (track && track.readyState === 'live') {
          hasActiveRealtime = true;
        } else {
          observedLiveTracks.delete(track);
        }
      }

      if (activeMediaElement && activeMediaElement.srcObject) {
        const res = observeMediaStreamTracks(activeMediaElement.srcObject);
        if (!res.ok) {
          isComplete = false;
          hasUncertain = true;
        } else if (res.hasLive) {
          hasActiveRealtime = true;
        }
      }

      if (typeof document.getElementsByTagName !== 'function') {
        isComplete = false;
        hasUncertain = true;
      } else {
        const videos = document.getElementsByTagName('video');
        for (let i = 0; i < videos.length; i += 1) {
          if (videos[i] && videos[i].srcObject) {
            const res = observeMediaStreamTracks(videos[i].srcObject);
            if (!res.ok) {
              isComplete = false;
              hasUncertain = true;
            } else if (res.hasLive) {
              hasActiveRealtime = true;
            }
          }
        }
        const audios = document.getElementsByTagName('audio');
        for (let i = 0; i < audios.length; i += 1) {
          if (audios[i] && audios[i].srcObject) {
            const res = observeMediaStreamTracks(audios[i].srcObject);
            if (!res.ok) {
              isComplete = false;
              hasUncertain = true;
            } else if (res.hasLive) {
              hasActiveRealtime = true;
            }
          }
        }
      }
    } catch {
      isComplete = false;
      hasUncertain = true;
    }

    return {
      hasUnsavedChanges,
      hasBeforeUnloadHandler: beforeUnloadCheck.value,
      hasActiveUploadOrFileSelection: hasActiveUpload,
      hasActiveRealtimeCaptureOrRTC: hasActiveRealtime,
      isActivityProbeComplete: isComplete,
      hasUncertainActivity: hasUncertain,
    };
  }

  function emitDirtyFormStateIfChanged() {
    const dirty = hasAnyDirtyFormOrEditor();
    const beforeUnload = hasObservedBeforeUnloadHandler();
    if (!dirty && !beforeUnload && !hasEmittedDirtyState) {
      return;
    }
    const sig = `${documentGeneration}|${dirty ? 1 : 0}|${beforeUnload ? 1 : 0}`;
    if (sig === lastPostedDirtySignature) {
      return;
    }
    lastPostedDirtySignature = sig;
    hasEmittedDirtyState = true;
    postPayload({
      type: 'dirtyForm',
      documentGeneration,
      hasUnsavedChanges: dirty,
      hasBeforeUnloadHandler: beforeUnload,
    });
  }

  function handleEditableMutationEvent(event) {
    const target = event && event.target;
    if (!target) {
      return;
    }
    if (
      target.tagName === 'INPUT' &&
      typeof target.type === 'string' &&
      target.type.toLowerCase() === 'file'
    ) {
      if (target.files && target.files.length > 0) {
        selectedFileInputs.add(target);
      } else if (selectedFileInputs.has(target)) {
        selectedFileInputs.delete(target);
        recentUploadActivityAt = getNowMs();
      }
    }
    if (!isTrackableEditableElement(target)) {
      return;
    }
    markEditableElementDirty(target);
    emitDirtyFormStateIfChanged();
  }

  function handleFileDropEvent(event) {
    try {
      const files = event && event.dataTransfer && event.dataTransfer.files;
      if (files && files.length > 0) {
        // Strictly boolean-only: NEVER read filenames, sizes, or dropped payloads.
        recentUploadActivityAt = getNowMs();
      }
    } catch {
      // Ignore restricted dataTransfer access.
    }
  }

  // A142: Bubble-phase submit handler — respects event.defaultPrevented and never clears unrelated forms/editors.
  function handleFormSubmitEvent(event) {
    const form = event && event.target;
    const isForm = Boolean(form && form.tagName === 'FORM');

    if (isForm) {
      const enctype = typeof form.enctype === 'string' ? form.enctype.toLowerCase() : '';
      if (enctype === 'multipart/form-data' || formHasSelectedFiles(form)) {
        pendingMultipartForms.add(form);
        recentUploadActivityAt = getNowMs();
      }
    }

    // Cancelled / SPA-prevented submit MUST NOT clear dirty state.
    if (event && event.defaultPrevented === true) {
      return;
    }

    if (isForm) {
      dirtyControlsByForm.delete(form);
      emitDirtyFormStateIfChanged();
    }
  }

  // A142: Bubble-phase reset handler — clears ONLY the reset form's dirty controls and file inputs.
  function handleFormResetEvent(event) {
    if (event && event.defaultPrevented === true) {
      return;
    }
    const form = event && event.target;
    if (form && form.tagName === 'FORM') {
      dirtyControlsByForm.delete(form);
      const hadPendingMultipart = pendingMultipartForms.delete(form);
      let clearedFormFileInput = false;
      for (const input of selectedFileInputs) {
        if (input && resolveOwningForm(input) === form) {
          selectedFileInputs.delete(input);
          clearedFormFileInput = true;
        }
      }
      if ((hadPendingMultipart || clearedFormFileInput) && pendingMultipartForms.size === 0 && selectedFileInputs.size === 0) {
        recentUploadActivityAt = 0;
      }
      emitDirtyFormStateIfChanged();
    }
  }

  // MARK: - A96 & A120 Typed Async Command Receiver (Isolated Content World Only)

  function resolveCommandTarget() {
    if (activeMediaElement && hasUsableSource(activeMediaElement)) {
      return activeMediaElement;
    }
    const selected = selectPrimaryMediaElement(null);
    if (selected) {
      activeMediaElement = selected.el;
      activeMediaSrc = getMediaSourceKey(selected.el);
      return selected.el;
    }
    return null;
  }

  function buildCommandResult(status, detail, el, extra) {
    const metrics = el && el.isConnected ? measureMediaElement(el) : null;
    const telemetry = el ? readVideoFrameTelemetry(el) : null;
    const rawCurrentTime =
      el && typeof el.currentTime === 'number' && Number.isFinite(el.currentTime) && el.currentTime >= 0
        ? el.currentTime
        : null;

    const result = {
      status,
      detail: detail || null,
      presentationMode: currentPresentationMode(el),
      isPlaying: el ? Boolean(!el.paused && !el.ended) : null,
      isMuted: el ? Boolean(el.muted || el.volume === 0) : null,
      currentTime: rawCurrentTime,
      totalVideoFrames: telemetry ? telemetry.totalVideoFrames : null,
      videoRectValid: metrics ? metrics.videoRectValid : null,
      hasUnsavedChanges:
        extra && typeof extra.hasUnsavedChanges === 'boolean'
          ? extra.hasUnsavedChanges
          : hasAnyDirtyFormOrEditor(),
      hasBeforeUnloadHandler:
        extra && typeof extra.hasBeforeUnloadHandler === 'boolean'
          ? extra.hasBeforeUnloadHandler
          : hasObservedBeforeUnloadHandler(),
      isPaused: el ? Boolean(el.paused) : null,
      isSeeking: el ? Boolean(el.seeking) : null,
      isEnded: el ? Boolean(el.ended) : null,
      isLooping: el ? Boolean(el.loop) : null,
      readyState: el ? (Number(el.readyState) || 0) : null,
      networkState: el ? (Number(el.networkState) || 0) : null,
    };

    if (extra && typeof extra === 'object') {
      if (typeof extra.hasActiveUploadOrFileSelection === 'boolean') {
        result.hasActiveUploadOrFileSelection = extra.hasActiveUploadOrFileSelection;
      }
      if (typeof extra.hasActiveRealtimeCaptureOrRTC === 'boolean') {
        result.hasActiveRealtimeCaptureOrRTC = extra.hasActiveRealtimeCaptureOrRTC;
      }
      if (typeof extra.isActivityProbeComplete === 'boolean') {
        result.isActivityProbeComplete = extra.isActivityProbeComplete;
      }
      if (typeof extra.hasUncertainActivity === 'boolean') {
        result.hasUncertainActivity = extra.hasUncertainActivity;
      }
    }

    return result;
  }

  function mapPromiseErrorToStatus(err) {
    const name = err && typeof err.name === 'string' ? err.name : '';
    if (name === 'NotAllowedError') {
      return 'userActivationRequired';
    }
    if (name === 'SecurityError') {
      return 'permissionDenied';
    }
    if (name === 'NotSupportedError') {
      return 'unsupported';
    }
    if (name === 'InvalidStateError') {
      return 'invalidState';
    }
    return 'rejectedPromise';
  }

  async function executeCommand(action, value) {
    if (typeof action !== 'string') {
      return buildCommandResult('invalidState', 'Invalid command action.', null);
    }

    if (action === 'probeDirtyFormState') {
      const probe = evaluateActivityProbe();
      emitDirtyFormStateIfChanged();
      // Background form & active-work checks need only lightweight booleans.
      // Never resolve media layout or request a video frame in an idle tab.
      return buildCommandResult('success', null, null, probe);
    }

    if (action === 'exitFloatingPresentation') {
      exitFloatingPresentation({ restoreScroll: true });
      const currentEl = resolveCommandTarget();
      if (currentEl) {
        evaluateAndPost(currentEl);
      }
      return buildCommandResult('success', null, currentEl);
    }

    if (action === 'exitFullscreen') {
      try {
        if (document.fullscreenElement && typeof document.exitFullscreen === 'function') {
          await document.exitFullscreen();
          const currentEl = resolveCommandTarget();
          evaluateAndPost(currentEl);
          return buildCommandResult('success', null, currentEl);
        }
        if (document.webkitFullscreenElement && typeof document.webkitExitFullscreen === 'function') {
          document.webkitExitFullscreen();
          const currentEl = resolveCommandTarget();
          evaluateAndPost(currentEl);
          return buildCommandResult('success', null, currentEl);
        }
        const currentEl = resolveCommandTarget();
        if (currentEl && typeof currentEl.webkitExitFullscreen === 'function') {
          currentEl.webkitExitFullscreen();
          evaluateAndPost(currentEl);
          return buildCommandResult('success', null, currentEl);
        }
        return buildCommandResult('success', 'Already outside fullscreen.', currentEl);
      } catch (err) {
        return buildCommandResult(
          mapPromiseErrorToStatus(err),
          err && err.message ? String(err.message) : 'Failed to exit fullscreen.',
          resolveCommandTarget()
        );
      }
    }

    if (action === 'exitSystemPiP') {
      const currentEl = resolveCommandTarget();
      try {
        if (
          currentEl &&
          typeof currentEl.webkitSetPresentationMode === 'function' &&
          currentEl.webkitPresentationMode === 'picture-in-picture'
        ) {
          currentEl.webkitSetPresentationMode('inline');
          evaluateAndPost(currentEl);
          return buildCommandResult('success', null, currentEl);
        }
        if (document.pictureInPictureElement && typeof document.exitPictureInPicture === 'function') {
          await document.exitPictureInPicture();
          evaluateAndPost(currentEl);
          return buildCommandResult('success', null, currentEl);
        }
        return buildCommandResult('success', 'Already outside Picture-in-Picture.', currentEl);
      } catch (err) {
        return buildCommandResult(
          mapPromiseErrorToStatus(err),
          err && err.message ? String(err.message) : 'Failed to exit Picture-in-Picture.',
          currentEl
        );
      }
    }

    if (action === 'reconcilePresentation') {
      if (isElementFullscreenNow() && isFloatingPresentationActive) {
        exitFloatingPresentation({ restoreScroll: false });
      }
      const currentEl = resolveCommandTarget();
      if (isFloatingPresentationActive) {
        if (currentEl && currentEl.tagName === 'VIDEO') {
          const desired = resolveFloatingContainer(currentEl);
          if (desired && desired.isConnected) {
            applyFloatingPresentationDOM(desired);
          } else {
            exitFloatingPresentation({ restoreScroll: false });
          }
        } else {
          exitFloatingPresentation({ restoreScroll: false });
        }
      }
      if (currentEl) {
        evaluateAndPost(currentEl);
      } else {
        emitClearedIfNeeded();
      }
      return buildCommandResult('success', null, currentEl);
    }

    const el = resolveCommandTarget();
    if (!el) {
      return buildCommandResult('unavailableMedia', 'No controllable media element found.', null);
    }

    if (action === 'probeVideoFrames') {
      evaluateAndPost(el);
      return buildCommandResult('success', null, el);
    }

    markElementTrusted(el, false);

    try {
      switch (action) {
        case 'play': {
          try {
            const promise = el.play();
            if (promise && typeof promise.then === 'function') {
              await promise;
            }
            evaluateAndPost(el);
            return buildCommandResult('success', null, el);
          } catch (err) {
            evaluateAndPost(el);
            return buildCommandResult(
              mapPromiseErrorToStatus(err),
              err && err.message ? String(err.message) : 'Playback was rejected.',
              el
            );
          }
        }

        case 'pause': {
          cancelPendingVideoFrameSample(el, false);
          el.pause();
          evaluateAndPost(el);
          return buildCommandResult('success', null, el);
        }

        case 'togglePlayPause': {
          if (el.paused || el.ended) {
            try {
              const promise = el.play();
              if (promise && typeof promise.then === 'function') {
                await promise;
              }
              evaluateAndPost(el);
              return buildCommandResult('success', null, el);
            } catch (err) {
              evaluateAndPost(el);
              return buildCommandResult(
                mapPromiseErrorToStatus(err),
                err && err.message ? String(err.message) : 'Playback was rejected.',
                el
              );
            }
          }
          cancelPendingVideoFrameSample(el, false);
          el.pause();
          evaluateAndPost(el);
          return buildCommandResult('success', null, el);
        }

        case 'setMuted': {
          const muted = Boolean(value);
          el.muted = muted;
          if (!muted && el.volume === 0) {
            el.volume = 0.5;
          }
          evaluateAndPost(el);
          return buildCommandResult('success', null, el);
        }

        case 'setVolume': {
          if (typeof value !== 'number' || !Number.isFinite(value)) {
            return buildCommandResult('invalidState', 'Volume must be a finite number.', el);
          }
          const clamped = clampNumber(value, 0, 1);
          el.volume = clamped;
          el.muted = clamped === 0;
          evaluateAndPost(el);
          return buildCommandResult('success', null, el);
        }

        case 'seekTo': {
          if (typeof value !== 'number' || !Number.isFinite(value)) {
            return buildCommandResult('invalidState', 'Seek target must be a finite number.', el);
          }
          if (isLiveMedia(el)) {
            return buildCommandResult('unsupported', 'Cannot seek live media.', el);
          }
          const maxDuration =
            Number.isFinite(el.duration) && el.duration > 0 ? el.duration : Math.max(0, value);
          el.currentTime = clampNumber(value, 0, maxDuration);
          evaluateAndPost(el);
          return buildCommandResult('success', null, el);
        }

        case 'seekBy': {
          if (typeof value !== 'number' || !Number.isFinite(value)) {
            return buildCommandResult('invalidState', 'Seek delta must be a finite number.', el);
          }
          if (isLiveMedia(el)) {
            return buildCommandResult('unsupported', 'Cannot seek live media.', el);
          }
          const base = Number.isFinite(el.currentTime) ? el.currentTime : 0;
          const maxDuration =
            Number.isFinite(el.duration) && el.duration > 0
              ? el.duration
              : Math.max(0, base + value);
          el.currentTime = clampNumber(base + value, 0, maxDuration);
          evaluateAndPost(el);
          return buildCommandResult('success', null, el);
        }

        case 'enterFloatingPresentation': {
          const outcome = enterFloatingPresentation(el);
          evaluateAndPost(el);
          return buildCommandResult(outcome.status, outcome.detail, el);
        }

        case 'requestFullscreen': {
          if (isFloatingPresentationActive) {
            exitFloatingPresentation({ restoreScroll: false });
          }
          const fsTarget = resolveFloatingContainer(el) || el;
          if (typeof fsTarget.requestFullscreen === 'function') {
            try {
              const p = fsTarget.requestFullscreen();
              if (p && typeof p.then === 'function') {
                await p;
              }
              evaluateAndPost(el);
              if (isElementFullscreenNow()) {
                return buildCommandResult('success', null, el);
              }
              return buildCommandResult(
                hasActiveUserActivation() ? 'platformRestriction' : 'userActivationRequired',
                'Fullscreen transition did not activate.',
                el
              );
            } catch (err) {
              evaluateAndPost(el);
              return buildCommandResult(
                mapPromiseErrorToStatus(err),
                err && err.message ? String(err.message) : 'Fullscreen request was rejected.',
                el
              );
            }
          }
          if (el.tagName === 'VIDEO' && typeof el.webkitEnterFullscreen === 'function') {
            if (el.webkitSupportsFullscreen === false) {
              return buildCommandResult('unsupported', 'Video does not support WebKit fullscreen.', el);
            }
            try {
              el.webkitEnterFullscreen();
              evaluateAndPost(el);
              return buildCommandResult('success', null, el);
            } catch (err) {
              evaluateAndPost(el);
              return buildCommandResult(
                mapPromiseErrorToStatus(err),
                err && err.message ? String(err.message) : 'WebKit fullscreen failed.',
                el
              );
            }
          }
          return buildCommandResult('unsupported', 'Fullscreen API is unavailable for this element.', el);
        }

        case 'requestSystemPiP': {
          if (el.tagName !== 'VIDEO') {
            return buildCommandResult('unsupported', 'Picture-in-Picture requires a video element.', el);
          }
          if (el.disablePictureInPicture === true) {
            return buildCommandResult('platformRestriction', 'Site disabled Picture-in-Picture on this video.', el);
          }
          if (typeof el.webkitSetPresentationMode === 'function') {
            if (
              typeof el.webkitSupportsPresentationMode === 'function' &&
              !el.webkitSupportsPresentationMode('picture-in-picture')
            ) {
              return buildCommandResult('unsupported', 'WebKit Picture-in-Picture is unsupported for this video.', el);
            }
            try {
              el.webkitSetPresentationMode('picture-in-picture');
              await new Promise((resolve) => setTimeout(resolve, 50));
              evaluateAndPost(el);
              if (isSystemPiPForElement(el)) {
                return buildCommandResult('success', null, el);
              }
              return buildCommandResult(
                hasActiveUserActivation() ? 'platformRestriction' : 'userActivationRequired',
                'System Picture-in-Picture requires a user gesture or supported video.',
                el
              );
            } catch (err) {
              evaluateAndPost(el);
              return buildCommandResult(
                mapPromiseErrorToStatus(err),
                err && err.message ? String(err.message) : 'System Picture-in-Picture failed.',
                el
              );
            }
          }
          if (
            document.pictureInPictureEnabled &&
            typeof el.requestPictureInPicture === 'function'
          ) {
            try {
              await el.requestPictureInPicture();
              evaluateAndPost(el);
              return buildCommandResult('success', null, el);
            } catch (err) {
              evaluateAndPost(el);
              return buildCommandResult(
                mapPromiseErrorToStatus(err),
                err && err.message ? String(err.message) : 'Picture-in-Picture request was rejected.',
                el
              );
            }
          }
          return buildCommandResult('unsupported', 'System Picture-in-Picture is unavailable.', el);
        }

        default:
          return buildCommandResult('unsupported', 'Unsupported media command.', el);
      }
    } catch (err) {
      return buildCommandResult(
        mapPromiseErrorToStatus(err),
        err && err.message ? String(err.message) : 'Media command failed.',
        el
      );
    }
  }

  Object.defineProperty(globalThis, BRIDGE_SYMBOL, {
    value: Object.freeze({ execute: executeCommand }),
    enumerable: false,
    writable: false,
    configurable: false,
  });

  // MARK: - Passive Event-Driven Listeners (Zero DOM Subtree Observer Overhead)

  const MEDIA_EVENTS = [
    'play',
    'playing',
    'pause',
    'ended',
    'timeupdate',
    'seeked',
    'ratechange',
    'volumechange',
    'durationchange',
    'loadedmetadata',
    'loadeddata',
    'canplay',
    'resize',
    'emptied',
    'enterpictureinpicture',
    'leavepictureinpicture',
    'webkitpresentationmodechanged',
  ];

  const PASSIVE_CAPTURE = { capture: true, passive: true };
  for (let i = 0; i < MEDIA_EVENTS.length; i += 1) {
    document.addEventListener(MEDIA_EVENTS[i], handleMediaEvent, PASSIVE_CAPTURE);
  }

  document.addEventListener('fullscreenchange', handleFullscreenEvent, PASSIVE_CAPTURE);
  document.addEventListener('webkitfullscreenchange', handleFullscreenEvent, PASSIVE_CAPTURE);

  // A135: Reconcile active media immediately when returning to visible (zero work when hidden or non-media).
  function handleVisibilityChange() {
    if (document.hidden === true) {
      return;
    }
    if (!activeMediaElement && !hasReportedActiveMedia) {
      return;
    }
    if (activeMediaElement && hasUsableSource(activeMediaElement)) {
      postSelectedMetrics(measureMediaElement(activeMediaElement));
      return;
    }
    evaluateAndPost(null);
  }
  document.addEventListener('visibilitychange', handleVisibilityChange, { passive: true });

  // A95: Lightweight trusted interaction capture (O(1) on non-media pages).
  document.addEventListener('pointerdown', recordTrustedInteraction, PASSIVE_CAPTURE);
  document.addEventListener('click', recordTrustedInteraction, PASSIVE_CAPTURE);
  document.addEventListener('keydown', recordTrustedInteraction, PASSIVE_CAPTURE);

  // A93, A121, A122, A142 & A143: Privacy-safe dirty-form, file-drop & active-work hooks.
  const PASSIVE_BUBBLE = { capture: false, passive: true };
  document.addEventListener('input', handleEditableMutationEvent, PASSIVE_CAPTURE);
  document.addEventListener('change', handleEditableMutationEvent, PASSIVE_CAPTURE);
  document.addEventListener('drop', handleFileDropEvent, PASSIVE_CAPTURE);
  // Observe submit/reset in bubble phase so page handlers calling preventDefault() run first (A142).
  document.addEventListener('submit', handleFormSubmitEvent, PASSIVE_BUBBLE);
  document.addEventListener('reset', handleFormResetEvent, PASSIVE_BUBBLE);

  function handleRouteChange() {
    cancelPendingStructuralEvaluation();
    if (activeMediaElement) {
      cancelPendingVideoFrameSample(activeMediaElement, true);
    }
    rvfcPendingHandles = new WeakMap();
    rvfcFrameCounts = new WeakMap();
    documentGeneration += 1;
    lastRoutePathAndSearch = currentRoutePathAndSearch();
    lastProgressSentAt = 0;
    lastFullScanAt = 0;
    activeMediaSrc = '';
    resetTrustedIntentForRouteChange();
    // A142: NEVER clear per-form/editor dirty state or upload protection on SPA route changes.
    if (pendingSpaTimer !== null && typeof clearTimeout === 'function') {
      clearTimeout(pendingSpaTimer);
    }
    if (typeof setTimeout === 'function') {
      pendingSpaTimer = setTimeout(() => {
        pendingSpaTimer = null;
        evaluateAndPost(null);
      }, 120);
    } else {
      evaluateAndPost(null);
    }
  }

  // A142: Ignore fragment-only popstate / hashchange so same-document #hash changes never bump
  // documentGeneration mid-probe or reset trusted media intent.
  function handlePopState() {
    const nextPathAndSearch = currentRoutePathAndSearch();
    if (nextPathAndSearch === lastRoutePathAndSearch) {
      return;
    }
    lastRoutePathAndSearch = nextPathAndSearch;
    handleRouteChange();
  }

  function initialMediaProbe() {
    if (document.querySelector('video, audio')) {
      evaluateAndPost(null);
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', initialMediaProbe, { passive: true, once: true });
  } else {
    initialMediaProbe();
  }

  document.addEventListener('yt-navigate-finish', handleRouteChange, { passive: true });
  globalThis.addEventListener('popstate', handlePopState, { passive: true });
  globalThis.addEventListener(
    'pagehide',
    () => {
      cancelPendingStructuralEvaluation();
      if (activeMediaElement) {
        cancelPendingVideoFrameSample(activeMediaElement, true);
      }
      clearAllDirtyAndUploadState();
      exitFloatingPresentation({ restoreScroll: false });
      emitClearedIfNeeded();
    },
    { passive: true }
  );
})();
