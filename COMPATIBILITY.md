# Website compatibility

## Known limitations

In a manual test on 23 December 2026, a user signed in to Google, used Gmail and opened Gemini. Gmail displayed a browser-version warning ("This browser version is no longer supported. Please upgrade to a supported browser."). Phase 6.1 source and header inspection (`2026-12-25`, macOS `15.6 / 24G84`, system WebKit `20621.3.11.11.3`) established that Sequoia truthfully identifies itself via `applicationNameForUserAgent = "SequoiaBrowser/0.1.0"` without appending a spoofed `Version/X Safari/Y` or `Chrome/Y` token; Gmail's server-side browser allowlist flags non-Safari WebKit user agents even though the underlying macOS 15.6 WebKit engine matches Safari. Per [Security](SECURITY.md), Sequoia preserves its truthful user agent (no browser spoofing), maintains explicit Google/OAuth/Gmail/Gemini/YouTube allowlist coverage in ruleset `v1.1.0`, and provides an explicit **Open Page in Safari** handoff when a site refuses a custom WebKit browser. Session persistence, third-party sign-in and other Google services still require owner verification on the latest signed Release build.

In Phase 6.1 (`2026-12-25`) and Phase 6.2 (`2026-12-30`), root causes behind owner-reported intermittent YouTube black screens (floating player black after tab switch, source tab black/unresponsive on return, black fullscreen video, and loop-seam/recovery edge cases) were diagnosed and corrected via a single persistent `WebViewStageNSView`, `WKWebView.fullscreenState` KVO protection, non-destructive `media-bridge.js` presentation CSS, truthful recovery (`recoverVideoPresentationDetailed`), and moving-pixel frame verification across bright, dark-moving, video-only, muted, unmuted, and negative-control H.264/AAC fixtures (`315/315` automated tests passing twice consecutively + `600 s` qualification soak with `0` black/frozen frames and `0` leaks). Owner-operated verification on live public YouTube remains required before declaring live-site parity.

If you see a warning, report the affected workflow and whether it still works. Do not post account details, mailbox screenshots or sign-in links. See [Support](SUPPORT.md).

## Test matrix

Rows cover complete workflows. A partial observation does not verify the whole row. Record date, macOS build, WebKit version, app commit, observed result and any workaround with each trial. Use pass, partial, failed, blocked or untested. Change one variable at a time and compare the same task in Safari on the same Mac when a site fails. Synthetic loopback verification is recorded separately from live public website verification.

| Workflow | Test | Status (`2026-12-30`, macOS `15.6 / 24G84`, WebKit `20621.3.11.11.3`) |
| --- | --- | --- |
| Local development | Loopback host with port, redirects, back/forward, refresh | Pass (controlled loopback fixtures verified across 315/315 automated tests × 2 consecutive runs) |
| Documentation | Apple Developer and Swift docs, selection, find and zoom | Partial (controlled find/zoom/selection verified; live docs owner check pending) |
| GitHub | This repository, deep links, anchors, new tabs, file navigation | Partial (URL fidelity & ruleset allowlist verified; live session check pending) |
| Public video | YouTube playback, seeking, floating PiP, return, fullscreen, escape and layout change | Partial (controlled moving-pixel H.264/AAC, dark-moving, video-only, muted/unmuted fixtures, 100 float/return, 50 rapid switches, 25/25 PiP, and 600 s soak pass; live YouTube owner visual verification required) |
| Web media | SoundCloud or Bandcamp controls where supported | Partial (isolated `WKContentWorld` media bridge, rVFC cancellation & controls verified on fixtures; live sites untested) |
| Login | User-operated Google and Microsoft login, popup return, cancellation and logout | Partial · Google sign-in, Gmail (with UA banner) and Gemini opening observed 2026-12-23; controlled OAuth popup, 3-process Release HttpOnly cookie/localStorage/IndexedDB persistence, Space isolation & logout fixtures pass; owner re-verification on Phase 6.2 Release pending |
| Web messaging | WhatsApp Web session isolation and logout, if desired | Untested |
| Meetings | Google Meet permission denial, then mic and camera only if deliberately implemented | Partial (Ask-by-default camera/mic UI, per-Space persistence, Private exclusion & stop-capture verified on controlled fixtures; live Meet hardware check pending) |
| Files | Upload and download harmless fixtures, cancel and retry | Pass (controlled download/upload/collision/cancel/private fixtures verified) |
| Passkeys | User-operated test account, cancellation and fallback | Untested |
| Protected video | Only content the owner may access, report restrictions | Untested (no DRM bypass; uses system WebKit) |
| Financial sites | Public navigation only, no credentials or transactions during development | Untested |
| Extensions | No Safari or Chrome extension compatibility promised | Outside initial scope |

## Component compatibility

For every new runtime candidate, pick the affected rows above and compare the same fixtures before and after integration. Record the upstream revision, deployment target, Xcode and Swift versions, sandbox permissions, local signing, optional features disabled and results in the phase report. Verify launch on Apple Silicon with the owner's installed macOS. Confirm no mandatory paid service, private dependency or unrequested system upgrade. Repeat after upstream changes.

A third-party browser's feature list is a research lead. Its screenshots and passing tests cannot establish compatibility in Sequoia Browser. Use [the component shortlist](THIRD_PARTY_NOTICES.md#project-shortlist) to find reusable implementations and test their behavior inside our shell.

First prove navigation, persistence, private isolation and downloads with controlled fixtures. Use real sites as separate evidence. Never ask the owner to supply passwords to the agent. Do not automate sensitive actions, defeat provider restrictions or imply Safari parity. Offer an explicit handoff to an installed browser when a site is unsupported, explaining that its session is separate.
