#!/bin/bash
# Asserts the shipping shape of a built Turmites.app and every extension inside
# it (release-readiness review): sandboxed, hardened runtime, no entitlement
# the offline design forbids, no get-task-allow, one version across the
# bundles. With --distribution it also requires a Developer ID signature with
# a secure timestamp; with --notarized, a Gatekeeper pass and a stapled ticket.
#
#   Scripts/verify-bundle.sh <path/to/Turmites.app> [--distribution] [--notarized]
#
# CI runs this on a locally signed Release build. The optional flags
# check exported Developer ID builds and stapled releases.
set -euo pipefail

app=${1:?usage: verify-bundle.sh <Turmites.app> [--distribution] [--notarized]}
shift
distribution=0
notarized=0
for flag in "$@"; do
  case "$flag" in
    --distribution) distribution=1 ;;
    --notarized) notarized=1; distribution=1 ;;
    *) echo "verify-bundle: unknown option $flag" >&2; exit 2 ;;
  esac
done
[ -d "$app/Contents" ] || { echo "verify-bundle: $app is not an app bundle" >&2; exit 2; }

fail() { echo "verify-bundle: FAIL — $*" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print $2" "$1/Contents/Info.plist"; }

version=$(plist "$app" CFBundleShortVersionString)
build=$(plist "$app" CFBundleVersion)
echo "verify-bundle: $(basename "$app") $version ($build)"

# The licence travels with the software. The upstream preset notice
# and other credits are visible in Help in every distributed build.
resources="$app/Contents/Resources"
grep -Fq 'A255938' "$resources/THIRD_PARTY_NOTICES.md" || fail "missing third-party notices"
grep -Fq 'MIT License' "$resources/LICENSE" || fail "missing MIT licence"
grep -Fq 'Copyright (c) 2025 gturk1' "$resources/help10.md" || fail "missing Turk notice"
grep -Fq 'CC BY-SA 4.0' "$resources/help10.md" || fail "missing Wikipedia attribution"

bundles=("$app")
for appex in "$app"/Contents/PlugIns/*.appex; do
  [ -d "$appex" ] && bundles+=("$appex")
done
[ "${#bundles[@]}" -ge 3 ] || fail "expected the app and two Quick Look extensions, found ${#bundles[@]} bundle(s)"

for bundle in "${bundles[@]}"; do
  name=$(basename "$bundle")
  entitlements=$(codesign -d --entitlements :- "$bundle" 2>/dev/null || true)
  [ -n "$entitlements" ] || fail "$name: no signature or no entitlements"
  echo "$entitlements" | grep -q 'com.apple.security.app-sandbox' || fail "$name: not sandboxed"
  if echo "$entitlements" | grep -qE 'com\.apple\.security\.(network|get-task-allow|cs\.disable-library-validation|cs\.allow-unsigned-executable-memory|cs\.allow-jit|cs\.allow-dyld-environment-variables|cs\.disable-executable-page-protection|device|personal-information|automation)'; then
    fail "$name: an entitlement the offline, hardened design forbids is present:"$'\n'"$entitlements"
  fi
  signature=$(codesign -dvv "$bundle" 2>&1)
  echo "$signature" | grep -qE 'flags=0x[0-9a-f]+\([^)]*runtime' || fail "$name: hardened runtime not enabled"
  [ "$(plist "$bundle" CFBundleShortVersionString)" = "$version" ] || fail "$name: CFBundleShortVersionString differs from the app's"
  [ "$(plist "$bundle" CFBundleVersion)" = "$build" ] || fail "$name: CFBundleVersion differs from the app's"
  if [ "$distribution" = 1 ]; then
    echo "$signature" | grep -q 'Authority=Developer ID Application' || fail "$name: not signed with a Developer ID Application certificate"
    echo "$signature" | grep -q 'TeamIdentifier=' && ! echo "$signature" | grep -q 'TeamIdentifier=not set' || fail "$name: no Team ID in the signature"
    echo "$signature" | grep -q 'Timestamp=' || fail "$name: no secure timestamp in the signature"
  fi
  echo "verify-bundle: ok $name"
done

if [ "$notarized" = 1 ]; then
  spctl --assess --type execute -vv "$app" 2>&1 | grep -q 'accepted' || fail "Gatekeeper does not accept $app"
  xcrun stapler validate "$app" >/dev/null 2>&1 || fail "no notarization ticket stapled to $app"
  echo "verify-bundle: ok Gatekeeper + stapled ticket"
fi
echo "verify-bundle: PASS"
