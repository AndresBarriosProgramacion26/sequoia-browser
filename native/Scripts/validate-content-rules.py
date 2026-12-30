#!/usr/bin/env python3
"""
Offline WebKit WKContentRuleList validator and SHA-256 manifest generator for Sequoia Browser.
Zero network access. Validates rule schema, ASCII regex safety, WebKit rule limits,
Google authentication allowlist preservation, and manifest version/provenance integrity (A129).
"""
from __future__ import annotations
import argparse
import hashlib
import json
import pathlib
import re
import shutil
import sys
import tempfile


ALLOWED_ACTION_TYPES = {
    "block",
    "block-cookies",
    "css-display-none",
    "ignore-previous-rules",
    "make-https",
}
ALLOWED_LOAD_TYPES = {"first-party", "third-party"}
ALLOWED_RESOURCE_TYPES = {
    "document",
    "image",
    "style-sheet",
    "script",
    "font",
    "raw",
    "svg-document",
    "media",
    "popup",
    "ping",
    "fetch",
    "websocket",
    "other",
}
WEBKIT_MAX_RULES = 150_000
SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
REQUIRED_MANIFEST_KEYS = (
    "identifier",
    "version",
    "license",
    "primaryResource",
    "primaryRuleCount",
    "primarySha256",
    "fallbackIdentifier",
    "fallbackResource",
    "fallbackRuleCount",
    "fallbackSha256",
)
REQUIRED_ALLOWLIST_SUBSTRINGS = (
    "accounts.google.com",
    "mail.google.com",
    "gemini.google.com",
    "youtube.com",
)


def parse_semver(version: str) -> tuple[int, int, int]:
    match = SEMVER_RE.match(version or "")
    if not match:
        raise ValueError(f"Invalid semantic version: {version!r} (expected MAJOR.MINOR.PATCH)")
    return (int(match.group(1)), int(match.group(2)), int(match.group(3)))


def sha256_file(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def validate_rules_file(path: pathlib.Path, require_google_allowlist: bool = False) -> tuple[int, str]:
    raw = path.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    try:
        rules = json.loads(raw.decode("utf-8"))
    except Exception as exc:
        raise SystemExit(f"ERROR: {path} is not valid UTF-8 JSON: {exc}")

    if not isinstance(rules, list) or not rules:
        raise SystemExit(f"ERROR: {path} must be a non-empty JSON array of WebKit rules")
    if len(rules) > WEBKIT_MAX_RULES:
        raise SystemExit(f"ERROR: {path} has {len(rules)} rules (WebKit max {WEBKIT_MAX_RULES})")

    ignore_filters: list[str] = []
    for idx, rule in enumerate(rules):
        if not isinstance(rule, dict):
            raise SystemExit(f"ERROR: {path}[{idx}] must be an object")
        trigger = rule.get("trigger")
        action = rule.get("action")
        if not isinstance(trigger, dict) or not isinstance(action, dict):
            raise SystemExit(f"ERROR: {path}[{idx}] missing trigger or action object")
        url_filter = trigger.get("url-filter")
        if not isinstance(url_filter, str) or not url_filter:
            raise SystemExit(f"ERROR: {path}[{idx}] missing non-empty trigger.url-filter")
        try:
            url_filter.encode("ascii")
        except UnicodeEncodeError:
            raise SystemExit(f"ERROR: {path}[{idx}] trigger.url-filter must be ASCII-only for WebKit: {url_filter!r}")
        if "load-type" in trigger:
            lt = trigger["load-type"]
            if not isinstance(lt, list) or not set(lt).issubset(ALLOWED_LOAD_TYPES):
                raise SystemExit(f"ERROR: {path}[{idx}] invalid load-type: {lt}")
        if "resource-type" in trigger:
            rt = trigger["resource-type"]
            if not isinstance(rt, list) or not set(rt).issubset(ALLOWED_RESOURCE_TYPES):
                raise SystemExit(f"ERROR: {path}[{idx}] invalid resource-type: {rt}")
        if "if-domain" in trigger and "unless-domain" in trigger:
            raise SystemExit(f"ERROR: {path}[{idx}] cannot specify both if-domain and unless-domain")
        action_type = action.get("type")
        if action_type not in ALLOWED_ACTION_TYPES:
            raise SystemExit(f"ERROR: {path}[{idx}] unsupported action.type: {action_type}")
        if action_type == "css-display-none":
            selector = action.get("selector")
            if not isinstance(selector, str) or not selector.strip():
                raise SystemExit(f"ERROR: {path}[{idx}] css-display-none requires non-empty selector")
        if action_type == "ignore-previous-rules":
            ignore_filters.append(url_filter.lower())
            if_domains = trigger.get("if-domain")
            if isinstance(if_domains, list):
                ignore_filters.extend(str(d).lower() for d in if_domains)

    if require_google_allowlist:
        joined = "\n".join(ignore_filters)
        for token in REQUIRED_ALLOWLIST_SUBSTRINGS:
            escaped = token.replace(".", "\\.")
            if token not in joined and escaped not in joined:
                raise SystemExit(
                    f"ERROR: {path} missing required ignore-previous-rules allowlist coverage for {token}"
                )

    return len(rules), digest


def validate_directory(cb_dir: pathlib.Path, write_manifest: bool = False, requested_version: str | None = None, allow_downgrade: bool = False) -> dict:
    primary = cb_dir / "sequoia-default-rules.json"
    fallback = cb_dir / "sequoia-fallback-rules.json"
    manifest_path = cb_dir / "sequoia-rules-manifest.json"

    primary_count, primary_sha = validate_rules_file(primary, require_google_allowlist=True)
    fallback_count, fallback_sha = validate_rules_file(fallback, require_google_allowlist=False)

    existing_manifest: dict = {}
    if manifest_path.exists():
        try:
            existing_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except Exception as exc:
            raise SystemExit(f"ERROR: Existing manifest {manifest_path} is invalid JSON: {exc}")
        if not isinstance(existing_manifest, dict):
            raise SystemExit(f"ERROR: Existing manifest {manifest_path} must be a JSON object")

    if write_manifest:
        existing_version = existing_manifest.get("version")
        if requested_version is not None:
            try:
                req_tuple = parse_semver(requested_version)
            except ValueError as exc:
                raise SystemExit(f"ERROR: {exc}")
            if existing_version:
                try:
                    cur_tuple = parse_semver(existing_version)
                except ValueError as exc:
                    raise SystemExit(f"ERROR: Existing manifest has invalid version: {exc}")
                if req_tuple < cur_tuple and not allow_downgrade:
                    raise SystemExit(
                        f"ERROR: Refusing silent manifest version downgrade from {existing_version} to {requested_version} "
                        f"(pass --allow-downgrade to override explicitly)"
                    )
            version_to_write = requested_version
        elif existing_version:
            try:
                parse_semver(existing_version)
            except ValueError as exc:
                raise SystemExit(f"ERROR: Existing manifest has invalid version: {exc}")
            version_to_write = existing_version
        else:
            raise SystemExit(
                "ERROR: Cannot generate manifest without authoritative version: "
                "provide --version MAJOR.MINOR.PATCH or keep an existing manifest version"
            )

        manifest = {
            "identifier": existing_manifest.get("identifier", "local.sequoia.browser.content-blocker.default"),
            "version": version_to_write,
            "license": existing_manifest.get("license", "MIT (Independently authored Sequoia Browser ruleset)"),
            "primaryResource": existing_manifest.get("primaryResource", "sequoia-default-rules.json"),
            "primaryRuleCount": primary_count,
            "primarySha256": primary_sha,
            "fallbackIdentifier": existing_manifest.get("fallbackIdentifier", "local.sequoia.browser.content-blocker.fallback"),
            "fallbackResource": existing_manifest.get("fallbackResource", "sequoia-fallback-rules.json"),
            "fallbackRuleCount": fallback_count,
            "fallbackSha256": fallback_sha,
        }
        # Preserve any additional provenance metadata keys rather than silently dropping them.
        for key, value in existing_manifest.items():
            if key not in manifest:
                manifest[key] = value
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        return manifest

    if not manifest_path.exists():
        raise SystemExit(f"ERROR: Missing manifest {manifest_path}")

    for key in REQUIRED_MANIFEST_KEYS:
        if key not in existing_manifest or existing_manifest[key] in (None, ""):
            raise SystemExit(f"ERROR: Manifest {manifest_path} missing required field {key!r}")

    try:
        parse_semver(str(existing_manifest["version"]))
    except ValueError as exc:
        raise SystemExit(f"ERROR: Manifest {manifest_path} {exc}")

    if existing_manifest.get("primaryResource") != "sequoia-default-rules.json":
        raise SystemExit(f"ERROR: Unexpected primaryResource: {existing_manifest.get('primaryResource')!r}")
    if existing_manifest.get("fallbackResource") != "sequoia-fallback-rules.json":
        raise SystemExit(f"ERROR: Unexpected fallbackResource: {existing_manifest.get('fallbackResource')!r}")
    if existing_manifest.get("primarySha256") != primary_sha:
        raise SystemExit(f"ERROR: primarySha256 mismatch: manifest={existing_manifest.get('primarySha256')} actual={primary_sha}")
    if existing_manifest.get("fallbackSha256") != fallback_sha:
        raise SystemExit(f"ERROR: fallbackSha256 mismatch: manifest={existing_manifest.get('fallbackSha256')} actual={fallback_sha}")
    if existing_manifest.get("primaryRuleCount") != primary_count:
        raise SystemExit(f"ERROR: primaryRuleCount mismatch: manifest={existing_manifest.get('primaryRuleCount')} actual={primary_count}")
    if existing_manifest.get("fallbackRuleCount") != fallback_count:
        raise SystemExit(f"ERROR: fallbackRuleCount mismatch: manifest={existing_manifest.get('fallbackRuleCount')} actual={fallback_count}")

    return existing_manifest


def run_self_test(source_cb_dir: pathlib.Path) -> None:
    """Isolated temp-copy tests for A129: idempotency, version preservation, downgrade rejection, tamper rejection."""
    with tempfile.TemporaryDirectory(prefix="sequoia-rules-selftest-") as tmp:
        work = pathlib.Path(tmp) / "ContentBlockers"
        shutil.copytree(source_cb_dir, work)
        manifest_file = work / "sequoia-rules-manifest.json"
        original_manifest = json.loads(manifest_file.read_text(encoding="utf-8"))

        # 1. Valid read-only check passes and preserves exact version.
        checked = validate_directory(work, write_manifest=False)
        assert checked["version"] == original_manifest["version"], "version mismatch"

        # 2. --write-manifest without --version is idempotent and preserves version (never downgrades to 1.0.0!).
        rewritten = validate_directory(work, write_manifest=True)
        assert rewritten["version"] == original_manifest["version"], f"Expected version {original_manifest['version']}, got {rewritten['version']}"
        assert rewritten["license"] == original_manifest["license"]
        assert validate_directory(work, write_manifest=False) == rewritten

        # 3. Silent version downgrade MUST fail unless --allow-downgrade is passed.
        downgrade_blocked = False
        try:
            validate_directory(work, write_manifest=True, requested_version="1.0.0")
        except SystemExit as exc:
            downgrade_blocked = "downgrade" in str(exc).lower()
        assert downgrade_blocked, "Expected downgrade from 1.1.0 to 1.0.0 to fail"

        # 4. Tampered SHA-256 MUST fail validation.
        bad_manifest = dict(rewritten)
        bad_manifest["primarySha256"] = "0" * 64
        manifest_file.write_text(json.dumps(bad_manifest, indent=2) + "\n", encoding="utf-8")
        sha_rejected = False
        try:
            validate_directory(work, write_manifest=False)
        except SystemExit as exc:
            sha_rejected = "primarySha256 mismatch" in str(exc)
        assert sha_rejected, "Expected tampered SHA-256 to fail"

        # 5. Tampered rule count MUST fail validation.
        bad_count = dict(rewritten)
        bad_count["primaryRuleCount"] = 999
        manifest_file.write_text(json.dumps(bad_count, indent=2) + "\n", encoding="utf-8")
        count_rejected = False
        try:
            validate_directory(work, write_manifest=False)
        except SystemExit as exc:
            count_rejected = "primaryRuleCount mismatch" in str(exc)
        assert count_rejected, "Expected tampered rule count to fail"

        # 6. Non-ASCII url-filter MUST fail validation.
        manifest_file.write_text(json.dumps(rewritten, indent=2) + "\n", encoding="utf-8")
        primary_file = work / "sequoia-default-rules.json"
        rules = json.loads(primary_file.read_text(encoding="utf-8"))
        rules.append({"trigger": {"url-filter": "https://café\\.example"}, "action": {"type": "block"}})
        primary_file.write_text(json.dumps(rules), encoding="utf-8")
        ascii_rejected = False
        try:
            validate_directory(work, write_manifest=False)
        except SystemExit as exc:
            ascii_rejected = "ASCII-only" in str(exc)
        assert ascii_rejected, "Expected non-ASCII url-filter to fail"

    print("SELF_TEST_CONTENT_RULES=PASS (6/6 assertions verified in isolated temp directory)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Offline Sequoia Browser WKContentRuleList validator.")
    parser.add_argument("--write-manifest", action="store_true", help="Regenerate manifest preserving authoritative version/provenance.")
    parser.add_argument("--version", default=None, help="Explicit semver MAJOR.MINOR.PATCH when writing manifest.")
    parser.add_argument("--allow-downgrade", action="store_true", help="Explicitly allow downgrading manifest version.")
    parser.add_argument("--dir", default=None, help="Override ContentBlockers directory (for isolated testing).")
    parser.add_argument("--self-test", action="store_true", help="Run isolated temp-directory idempotency & negative-case tests.")
    args = parser.parse_args()

    repo_root = pathlib.Path(__file__).resolve().parents[2]
    cb_dir = pathlib.Path(args.dir) if args.dir else (repo_root / "native" / "Resources" / "ContentBlockers")

    if args.self_test:
        run_self_test(cb_dir)
        return 0

    manifest = validate_directory(
        cb_dir,
        write_manifest=args.write_manifest,
        requested_version=args.version,
        allow_downgrade=args.allow_downgrade,
    )
    verb = "WROTE_MANIFEST" if args.write_manifest else "VALID_CONTENT_RULES"
    print(
        f"{verb} version={manifest['version']} "
        f"primary_rules={manifest['primaryRuleCount']} primary_sha256={manifest['primarySha256']} "
        f"fallback_rules={manifest['fallbackRuleCount']} fallback_sha256={manifest['fallbackSha256']}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
