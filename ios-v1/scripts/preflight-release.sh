#!/usr/bin/env bash
# Pre-flight verification before archiving ios-v1 for TestFlight / App Store release.
#
# Checks:
#   1. Vendor/meshcall-swift dependency link
#   2. Built web-v1/out-mobile embed bundle (and warns if web-v1 sources are newer)
#   3. plutil -lint on the app Info.plist, Afield.entitlements, and PrivacyInfo.xcprivacy manifests
#   4. Version consistency across the single Afield app target
#   5. AfieldClientCore Swift 6 unit tests
#   6. Generated Swift MeshCall contract drift (when meshcall CLI is available)
#   7. LocalSigning.xcconfig / DEVELOPMENT_TEAM readiness
#
# Note: NotificationServiceExtension/ and LiveActivityExtension/ contain dormant
# source/plist assets that are not Xcode targets in this project yet; they are
# not validated or version-checked here.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
repo_root="$(cd "$here/.." && pwd)"
pbxproj="$here/Afield.xcodeproj/project.pbxproj"

pass() { echo "[OK]   $1"; }
warn() { echo "[WARN] $1"; }
fail() { echo "[FAIL] $1" >&2; exit 1; }

echo "=== Afield iOS v1 Release Pre-flight ==="

# 1. MeshCall Swift SDK
if [[ -f "$here/Vendor/meshcall-swift/Package.swift" ]]; then
  pass "Vendor/meshcall-swift linked"
else
  fail "Missing Vendor/meshcall-swift/Package.swift — run ./ios-v1/scripts/bootstrap.sh --clone"
fi

# 2. web-v1 mobile-embed bundle
web_bundle="${AFIELD_WEB_BUNDLE_DIR:-$repo_root/web-v1/out-mobile}"
if [[ -f "$web_bundle/index.html" && -d "$web_bundle/_next" ]]; then
  pass "web-v1 mobile embed bundle found ($web_bundle)"
  newer_count="$(find "$repo_root/web-v1/app" "$repo_root/web-v1/components" -type f -newer "$web_bundle/index.html" 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "$newer_count" != "0" ]]; then
    warn "$newer_count source file(s) in web-v1 are newer than out-mobile/index.html — rebuild with 'cd web-v1 && AFIELD_MOBILE_EMBED=1 corepack yarn mobile:build'"
  fi
else
  fail "Missing web-v1 mobile embed bundle at $web_bundle — run 'cd web-v1 && AFIELD_MOBILE_EMBED=1 corepack yarn mobile:build'"
fi

# 3. Validate the app target's Info.plist, entitlements, and PrivacyInfo.xcprivacy
plist_files=(
  "$here/Info.plist"
  "$here/Afield.entitlements"
  "$here/Afield/Resources/PrivacyInfo.xcprivacy"
  "$here/Packages/AfieldClientCore/Sources/AfieldClientCore/PrivacyInfo.xcprivacy"
)
for f in "${plist_files[@]}"; do
  [[ -f "$f" ]] || fail "Missing required plist/manifest: ${f#"$repo_root/"}"
  plutil -lint -s "$f" || fail "Invalid plist XML: ${f#"$repo_root/"}"
done
pass "All ${#plist_files[@]} plist / entitlements / PrivacyInfo.xcprivacy files valid"

# 3b. Required push entitlement and background mode (APNs direct + background handling)
aps_env="$(/usr/libexec/PlistBuddy -c 'Print :aps-environment' "$here/Afield.entitlements" 2>/dev/null || true)"
if [[ -z "$aps_env" ]]; then
  fail "Afield.entitlements is missing aps-environment (expected development; distribution profiles set production)"
fi
if ! /usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' "$here/Info.plist" 2>/dev/null | grep -q "remote-notification"; then
  fail "Info.plist UIBackgroundModes is missing remote-notification"
fi
pass "Push configuration present: aps-environment=$aps_env, UIBackgroundModes includes remote-notification"

# 3c. JPush iOS (optional channel): empty AppKey means the adapter is a no-op
jpush_key="$(/usr/libexec/PlistBuddy -c 'Print :AFIELDJPushAppKey' "$here/Info.plist" 2>/dev/null || true)"
if [[ -n "$jpush_key" ]]; then
  pass "JPush iOS configured (AFIELDJPushAppKey present; server needs AFIELD_CONTROL_JPUSH_* and ios_route=jpush)"
else
  warn "AFIELDJPushAppKey empty — JPush iOS disabled (no-op); APNs direct + local fallback only"
fi

# 4. Version alignment across the single Afield app target
marketing_versions="$(grep -E 'MARKETING_VERSION = ' "$pbxproj" | sed -E 's/.*= ([^;]+);/\1/' | sort -u)"
build_numbers="$(grep -E 'CURRENT_PROJECT_VERSION = ' "$pbxproj" | sed -E 's/.*= ([^;]+);/\1/' | sort -u)"

if [[ -z "$marketing_versions" || "$(echo "$marketing_versions" | wc -l | tr -d ' ')" != "1" ]]; then
  fail "MARKETING_VERSION mismatch across targets: $marketing_versions"
fi
if [[ -z "$build_numbers" || "$(echo "$build_numbers" | wc -l | tr -d ' ')" != "1" ]]; then
  fail "CURRENT_PROJECT_VERSION mismatch across targets: $build_numbers"
fi
pass "Versions aligned for the Afield app target: MARKETING_VERSION=$marketing_versions, CURRENT_PROJECT_VERSION=$build_numbers"

# 5. AfieldClientCore unit tests
echo "--- Running AfieldClientCore swift test ---"
(cd "$here/Packages/AfieldClientCore" && swift test)
pass "AfieldClientCore swift test passed"
echo "--- Running AfieldData swift test ---"
(cd "$here/Packages/AfieldData" && swift test)
pass "AfieldData swift test passed"

# 6. Contract drift check (best-effort when meshcall CLI is available)
if "$here/scripts/sync-contracts.sh" --check >/dev/null 2>&1; then
  pass "Generated Swift MeshCall clients up to date"
else
  if command -v meshcall >/dev/null 2>&1 || [[ -n "${MESHCALL_BIN:-}" ]]; then
    fail "Generated Swift MeshCall clients are out of date — run ./ios-v1/scripts/sync-contracts.sh"
  else
    warn "meshcall CLI not on PATH; skipped Swift contract drift check (CI enforces this)"
  fi
fi

# 7. Signing readiness
local_cfg="$here/Config/LocalSigning.xcconfig"
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
  pass "DEVELOPMENT_TEAM set in environment ($DEVELOPMENT_TEAM)"
elif [[ -f "$local_cfg" ]] && grep -qE '^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*[A-Z0-9]{10}' "$local_cfg"; then
  pass "DEVELOPMENT_TEAM configured in ios-v1/Config/LocalSigning.xcconfig"
else
  warn "DEVELOPMENT_TEAM not configured yet — copy ios-v1/Config/LocalSigning.xcconfig.example -> LocalSigning.xcconfig or pass DEVELOPMENT_TEAM=<TEAM_ID> to xcodebuild archive"
fi

echo ""
echo "Pre-flight complete. Next step to create a TestFlight/App Store archive:"
echo "  xcodebuild -project ios-v1/Afield.xcodeproj -scheme Afield -configuration Release -destination 'generic/platform=iOS' -archivePath build/Afield.xcarchive -allowProvisioningUpdates archive"
