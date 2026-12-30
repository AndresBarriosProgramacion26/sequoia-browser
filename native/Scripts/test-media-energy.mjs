// Offline work-count and Phase 6.2 security/correctness regression test for media-bridge.js.
// Run with: node native/Scripts/test-media-energy.mjs
// Synthetic events count JS work, not device energy, hardware decoding, or displayed frames.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';

const source = readFileSync(new URL('../Resources/Scripts/media-bridge.js', import.meta.url), 'utf8');

function fixture({
  quality = true,
  qualityThrows = false,
  multiple = false,
  hostname = 'example.test',
  pathname = '/watch',
  allowFixtureHooks = false,
  hidden = false,
  muted = false,
  hasMedia = true,
} = {}) {
  let now = 10000;
  let nextCbId = 1;
  const listeners = {};
  const winListeners = {};
  const messages = [];
  const counts = { scans: 0, rects: 0, callbacks: 0, canceledCallbacks: 0, posts: 0 };
  const callbacks = new Map();

  function makeVideo(overrides = {}) {
    return {
      tagName: 'VIDEO',
      isConnected: true,
      paused: false,
      ended: false,
      muted,
      currentSrc: 'blob:synthetic-1',
      src: 'blob:synthetic-1',
      readyState: 4,
      networkState: 1,
      volume: muted ? 0 : 1,
      videoWidth: 1280,
      videoHeight: 720,
      currentTime: 0,
      duration: 30,
      loop: true,
      dataset: {},
      play() {},
      pause() {},
      getAttribute() { return null; },
      closest() { return null; },
      getBoundingClientRect() { counts.rects++; return { width: 640, height: 360, top: 0, left: 0, right: 640, bottom: 360 }; },
      requestVideoFrameCallback(fn) {
        const id = nextCbId++;
        callbacks.set(id, { fn, el: this });
        return id;
      },
      cancelVideoFrameCallback(id) {
        if (callbacks.delete(id)) counts.canceledCallbacks++;
      },
      getVideoPlaybackQuality: qualityThrows
        ? () => { throw new Error('quality unavailable'); }
        : (quality ? () => ({ totalVideoFrames: Math.floor(now / 16.67), droppedVideoFrames: 1 }) : undefined),
      ...overrides,
    };
  }

  const video = makeVideo();
  const preview = makeVideo({ muted: true, volume: 0, videoWidth: 80, videoHeight: 45, currentSrc: 'blob:preview' });
  const elements = hasMedia ? (multiple ? [video, preview] : [video]) : [];
  const fileInputs = [];
  const document = {
    title: 'Synthetic video',
    readyState: 'complete',
    hidden,
    addEventListener(type, fn) {
      if (!listeners[type]) listeners[type] = [];
      listeners[type].push(fn);
    },
    querySelectorAll(selector) {
      if (selector === 'input[type="file"]') return fileInputs;
      counts.scans++;
      return elements;
    },
    getElementsByTagName(tag) {
      if (tag === 'video') return elements;
      if (tag === 'input') return fileInputs;
      if (tag === 'audio') return [];
      return [];
    },
    querySelector(selector) {
      if (selector === 'video, audio') return hasMedia ? video : null;
      return null;
    },
    getElementById() {
      return null;
    },
  };
  const win = {
    document,
    navigator: {},
    location: { hostname, pathname },
    Date: { now: () => now },
    performance: { now: () => now },
    addEventListener(type, fn) {
      if (!winListeners[type]) winListeners[type] = [];
      winListeners[type].push(fn);
    },
    history: { pushState() {}, replaceState() {} },
    webkit: {
      messageHandlers: {
        sequoiaMedia: {
          postMessage(payload) { counts.posts++; messages.push(payload); },
        },
      },
    },
    setTimeout(fn) { fn(); return 1; },
    clearTimeout() {},
  };
  win.window = win;
  win.top = win;
  if (allowFixtureHooks) {
    win.__sequoiaAllowFixtureHooks = true;
  }

  runInNewContext(source, win);

  function emit(type, target = video, extra = {}) {
    const ev = { type, target, defaultPrevented: false, ...extra };
    for (const fn of listeners[type] || []) fn(ev);
    for (const fn of winListeners[type] || []) fn(ev);
  }
  function flushCallbacks(presentedFrames) {
    const entries = Array.from(callbacks.entries());
    callbacks.clear();
    for (const [, entry] of entries) {
      counts.callbacks++;
      entry.fn(now, { presentedFrames });
    }
  }
  function advance(seconds) {
    for (let i = 1; i <= seconds * 60; ++i) {
      now = 10000 + (i * 1000) / 60;
      video.currentTime = (i / 60) % video.duration;
      if (callbacks.size > 0) {
        flushCallbacks(i);
      }
      if (i % 15 === 0) {
        for (const item of elements) emit('timeupdate', item);
      }
    }
  }
  return {
    video,
    preview,
    fileInputs,
    document,
    messages,
    counts,
    callbacks,
    advance,
    emit,
    flushCallbacks,
    bridge: win.__sequoiaMediaBridgeControl,
    getNow: () => now,
    setNow: (v) => { now = v; },
  };
}

// 1. Work-count checks (single, pair, fallback without getVideoPlaybackQuality, throwing quality API)
const single = fixture();
const pair = fixture({ multiple: true });
const fallback = fixture({ quality: false });
const throwing = fixture({ qualityThrows: true });
for (const [name, run] of Object.entries({ single, pair, fallback, throwing })) {
  run.advance(60);
  console.log(name, run.counts);
}
for (const run of [single, pair, fallback, throwing]) {
  const { video, counts, messages, emit } = run;
  assert.ok(counts.scans <= 61 && counts.posts <= 61 && counts.posts >= 59, `Unexpected steady counts: ${JSON.stringify(counts)}`);
  assert.ok(messages.at(-1).totalVideoFrames > messages[1].totalVideoFrames);
  assert.equal(messages.at(-1).isLooping, true);
  video.paused = true;
  emit('pause');
  assert.equal(messages.at(-1).isPlaying, false);
  video.currentTime = 12;
  emit('seeked');
  assert.equal(messages.at(-1).currentTime, 12);
  video.paused = false;
  emit('playing');
  assert.equal(messages.at(-1).isPlaying, true);
  video.muted = true;
  emit('volumechange');
  assert.equal(messages.at(-1).isMuted, true);
  video.webkitPresentationMode = 'picture-in-picture';
  emit('webkitpresentationmodechanged');
  assert.equal(messages.at(-1).isSystemPiP, true);
}
assert.equal(single.counts.callbacks, 0);
assert.equal(pair.counts.callbacks, 0);
assert.ok(fallback.counts.callbacks > 0 && fallback.counts.callbacks <= 61);
assert.ok(throwing.counts.callbacks > 0 && throwing.counts.callbacks <= 61);
// Phase 6.2 Hotspot #7 fast-path: two-video steady playback should dramatically cut DOM scans & rect calls!
assert.ok(pair.counts.scans <= 20, `Expected fast-path pair scans <= 20, got ${pair.counts.scans}`);
assert.ok(pair.counts.rects <= 80, `Expected fast-path pair rects <= 80, got ${pair.counts.rects}`);

// 2. Hotspot #7: Hidden muted autoplay tab skips steady timeupdate IPC completely!
const hiddenMuted = fixture({ hidden: true, muted: true });
const postsAfterInit = hiddenMuted.counts.posts;
hiddenMuted.advance(30);
console.log('hiddenMuted', hiddenMuted.counts);
assert.equal(hiddenMuted.counts.posts, postsAfterInit, 'Hidden muted video must not spam timeupdate IPC');

// 3. A130: Pending rVFC handle is canceled on emptied/source replacement and never locks or poisons new source!
const rVfcSwap = fixture({ quality: false });
rVfcSwap.emit('play');
assert.equal(rVfcSwap.callbacks.size, 1, 'Expected one pending fallback rVFC callback');
const staleEntry = Array.from(rVfcSwap.callbacks.values())[0];
rVfcSwap.video.currentSrc = 'blob:synthetic-2';
rVfcSwap.video.src = 'blob:synthetic-2';
rVfcSwap.emit('emptied');
assert.ok(rVfcSwap.counts.canceledCallbacks >= 1, 'A130: emptied must cancel pending rVFC handle');
// Simulate a late stale callback firing despite cancel: must NOT poison the new source's frame count!
staleEntry.fn(20000, { presentedFrames: 9999 });
rVfcSwap.emit('playing');
assert.equal(rVfcSwap.messages.at(-1).totalVideoFrames, 0, 'A130: late rVFC callback must not poison replaced source');
assert.equal(rVfcSwap.callbacks.size, 1, 'A130: rVFC must not remain permanently locked after emptied');
rVfcSwap.flushCallbacks(7);
rVfcSwap.setNow(rVfcSwap.getNow() + 1500);
rVfcSwap.emit('timeupdate');
assert.equal(rVfcSwap.messages.at(-1).totalVideoFrames, 7, 'A130: new source must receive fresh rVFC frames');

// 4. A121 & A122: probeDirtyFormState reports dirty form + active file selection + live RTC tracks with ZERO layout/media scans!
const form = fixture();
const beforeProbe = { ...form.counts };
const initialProbe = await form.bridge.execute('probeDirtyFormState');
assert.equal(initialProbe.status, 'success');
assert.equal(initialProbe.hasUnsavedChanges, false);
assert.equal(initialProbe.hasBeforeUnloadHandler, false);
assert.equal(initialProbe.hasActiveUploadOrFileSelection, false);
assert.equal(initialProbe.hasActiveRealtimeCaptureOrRTC, false);
assert.deepEqual(form.counts, beforeProbe);
form.emit('input', { tagName: 'DIV', isContentEditable: true });
form.fileInputs.push({ type: 'file', files: [{ name: 'redacted-never-read.pdf' }] });
form.video.srcObject = { getTracks: () => [{ readyState: 'live' }] };
const activeProbe = await form.bridge.execute('probeDirtyFormState');
assert.equal(activeProbe.hasUnsavedChanges, true);
assert.equal(activeProbe.hasActiveUploadOrFileSelection, true);
assert.equal(activeProbe.hasActiveRealtimeCaptureOrRTC, true);
assert.equal(form.counts.rects, beforeProbe.rects, 'probeDirtyFormState must never measure video layout');

// 5. A131: Release fixture-hook isolation — even 127.0.0.1/phase61/youtube-realistic MUST reject data-sequoia-test-play when allowFixtureHooks is false!
for (const [hostname, pathname, allowFixtureHooks, trusted] of [
  ['example.test', '/phase61/youtube-realistic', false, false],
  ['example.test', '/phase61/youtube-realistic', true, false],
  ['localhost', '/watch', true, false],
  ['127.0.0.1', '/phase61/youtube-realistic', false, false],
  ['localhost', '/phase61/youtube-realistic', false, false],
  ['127.0.0.1', '/phase61/youtube-realistic', true, true],
]) {
  const run = fixture({ hostname, pathname, allowFixtureHooks });
  run.video.dataset.sequoiaTestPlay = '1';
  run.emit('play');
  assert.equal(
    run.messages.at(-1).hasTrustedMediaIntent,
    trusted,
    `A131 mismatch for host=${hostname} path=${pathname} allowFixtureHooks=${allowFixtureHooks}`
  );
}
// 6. A135: visibilitychange reconciliation has ZERO cost when hidden or on non-media pages,
//    and immediately posts fresh playback state with ZERO DOM scans when returning to visible with active media.
const noMediaVis = fixture({ hasMedia: false, hidden: true });
const noMediaBefore = { ...noMediaVis.counts };
noMediaVis.document.hidden = false;
noMediaVis.emit('visibilitychange', noMediaVis.document);
assert.deepEqual(noMediaVis.counts, noMediaBefore, 'A135: non-media document must incur zero scans/posts on visibilitychange');

const activeVis = fixture({ hidden: false });
activeVis.video.paused = true;
activeVis.emit('pause');
assert.equal(activeVis.messages.at(-1).isPlaying, false);
activeVis.document.hidden = true;
const hiddenBefore = { ...activeVis.counts };
activeVis.emit('visibilitychange', activeVis.document);
assert.deepEqual(activeVis.counts, hiddenBefore, 'A135: transitioning to hidden must incur zero scans/posts');
activeVis.video.paused = false;
activeVis.document.hidden = false;
activeVis.emit('visibilitychange', activeVis.document);
assert.equal(activeVis.counts.scans, hiddenBefore.scans, 'A135: visible return with connected activeMedia must use O(1) direct measure without querySelectorAll');
assert.equal(activeVis.counts.posts, hiddenBefore.posts + 1, 'A135: visible return must immediately reconcile active media state');
assert.equal(activeVis.messages.at(-1).isPlaying, true, 'A135: reconciled payload must reflect live playing state');

// 7. A142: Per-form / per-editor dirty tracking, bubble-phase defaultPrevented, and hashchange/popstate preservation!
const multiForm = fixture();
const formA = { tagName: 'FORM', isConnected: true, enctype: 'application/x-www-form-urlencoded' };
const formB = { tagName: 'FORM', isConnected: true, enctype: 'application/x-www-form-urlencoded' };
const textareaA = { tagName: 'TEXTAREA', isConnected: true, form: formA, closest: (s) => (s === 'form' ? formA : null) };
const inputB = { tagName: 'INPUT', type: 'text', isConnected: true, form: formB, closest: (s) => (s === 'form' ? formB : null) };
const standaloneEd = { tagName: 'DIV', isConnected: true, isContentEditable: true, closest: () => null };

multiForm.emit('input', textareaA);
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: editing Form A must mark dirty');
// Submitting or resetting Form B must NEVER clear Form A!
multiForm.emit('submit', formB, { defaultPrevented: false });
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: submitting Form B must not clear Form A');
multiForm.emit('reset', formB, { defaultPrevented: false });
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: resetting Form B must not clear Form A');
// hashchange and popstate must NEVER clear dirty forms!
multiForm.emit('hashchange', multiForm.document);
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: hashchange must not clear dirty Form A');
multiForm.emit('popstate', multiForm.document);
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: popstate must not clear dirty Form A');
// Prevented submit or prevented reset on Form A must NOT clear Form A!
multiForm.emit('submit', formA, { defaultPrevented: true });
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: defaultPrevented submit on Form A must keep Form A dirty');
multiForm.emit('reset', formA, { defaultPrevented: true });
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: defaultPrevented reset on Form A must keep Form A dirty');
// Standalone editor stays dirty even when Form A is validly reset!
multiForm.emit('input', standaloneEd);
multiForm.emit('input', inputB);
multiForm.emit('reset', formA, { defaultPrevented: false });
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: resetting Form A must preserve Form B & standalone editor');
multiForm.emit('reset', formB, { defaultPrevented: false });
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, true, 'A142: resetting Form B must still preserve standalone editor');
multiForm.emit('pagehide', multiForm.document);
assert.equal((await multiForm.bridge.execute('probeDirtyFormState')).hasUnsavedChanges, false, 'A142: pagehide teardown clears old document dirty state');

// 8. A143: Positive, complete, conservative activity evidence (throwing DOM API, cleared file input, drag/drop, bounded window)!
const errProbeFx = fixture();
const cleanProbe = await errProbeFx.bridge.execute('probeDirtyFormState');
assert.equal(cleanProbe.isActivityProbeComplete, true, 'A143: clean probe must report isActivityProbeComplete=true');
assert.equal(cleanProbe.hasUncertainActivity, false, 'A143: clean probe must report hasUncertainActivity=false');
// Make getElementsByTagName throw -> MUST fail conservatively!
errProbeFx.document.getElementsByTagName = () => { throw new Error('DOM read denied'); };
const throwingProbe = await errProbeFx.bridge.execute('probeDirtyFormState');
assert.equal(throwingProbe.isActivityProbeComplete, false, 'A143: throwing getElementsByTagName must set isActivityProbeComplete=false');
assert.equal(throwingProbe.hasUncertainActivity, true, 'A143: throwing getElementsByTagName must set hasUncertainActivity=true');

// File input selected then programmatically cleared after fetch starts -> stays protected within bounded window, then releases!
const uploadFx = fixture();
const fileInput = { tagName: 'INPUT', type: 'file', isConnected: true, files: [{ size: 1024 }], form: null };
uploadFx.fileInputs.push(fileInput);
uploadFx.emit('change', fileInput);
assert.equal((await uploadFx.bridge.execute('probeDirtyFormState')).hasActiveUploadOrFileSelection, true);
fileInput.files = [];
uploadFx.emit('change', fileInput);
const clearedProbe = await uploadFx.bridge.execute('probeDirtyFormState');
assert.equal(clearedProbe.hasActiveUploadOrFileSelection, true, 'A143: recently cleared file input must stay conservatively protected');
assert.equal(clearedProbe.hasUncertainActivity, true, 'A143: recently cleared file input must mark uncertain upload window');
// Advance past bounded upload window (125s) -> must NOT stay permanently pinned!
uploadFx.setNow(uploadFx.getNow() + 125000);
const expiredProbe = await uploadFx.bridge.execute('probeDirtyFormState');
assert.equal(expiredProbe.hasActiveUploadOrFileSelection, false, 'A143: completed upload window must expire cleanly without permanent pin');
assert.equal(expiredProbe.hasUncertainActivity, false, 'A143: expired upload window must clear uncertainty');

// Drag-and-drop file upload without <input type="file"> -> protected conservatively!
const dropFx = fixture();
dropFx.emit('drop', dropFx.document, { dataTransfer: { files: [{ size: 2048 }] } });
const dropProbe = await dropFx.bridge.execute('probeDirtyFormState');
assert.equal(dropProbe.hasActiveUploadOrFileSelection, true, 'A143: drag-and-drop file delivery must protect tab conservatively');
assert.equal(dropProbe.hasUncertainActivity, true, 'A143: drag-and-drop file delivery must mark uncertain upload activity');

console.log('TEST_MEDIA_ENERGY_ALL_ASSERTIONS=PASS');
