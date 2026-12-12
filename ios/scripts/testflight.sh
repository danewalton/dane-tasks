#!/bin/bash
# Test, archive, and upload the iOS app to TestFlight. Run this on a Mac.
# Works with the macOS system bash (3.2).
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ios/scripts/testflight.sh [options]

Runs the unit tests, archives a Release build, and uploads it to App Store
Connect, where it appears in TestFlight after Apple processes it.

Options:
  --build N      Build number to use. Default: current UTC time (YYYYMMDDHHMM),
                 which is always higher than the last upload.
  --skip-tests   Don't run the unit tests first.
  --no-upload    Archive and export an .ipa, but don't upload it.
  --allow-dirty  Build even if ios/ has uncommitted changes.
  -h, --help     Show this help.

Needs Xcode, XcodeGen, and ios/Config/Signing.local.xcconfig with
DEVELOPMENT_TEAM and PRODUCT_BUNDLE_IDENTIFIER. To use manual App Store
profiles at export, set APP_STORE_APP_PROFILE, APP_STORE_SHARE_PROFILE,
and APP_STORE_WIDGET_PROFILE in that file. Output goes to
$DANE_TASKS_BUILD_DIR (default ~/Builds/DaneTasks), outside the repository.

Signing: after ios/scripts/testflight-signing-setup.sh, it runs without a
password prompt, using the settings in $DANE_TASKS_TESTFLIGHT_CONFIG
(default ~/.config/dane-tasks/testflight.conf). Otherwise it uses Xcode's
Apple account and asks for your Mac password if the login keychain is locked.
EOF
}

die() { echo "error: $*" >&2; exit 1; }

build=""
run_tests=1
upload=1
allow_dirty=0
while [ $# -gt 0 ]; do
  case "$1" in
    --build) [ $# -ge 2 ] || die "--build needs a value"; build=$2; shift 2 ;;
    --skip-tests) run_tests=0; shift ;;
    --no-upload) upload=0; shift ;;
    --allow-dirty) allow_dirty=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

[ "$(uname)" = Darwin ] || die "run this on a Mac"
# SSH sessions often lack Homebrew on PATH.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v xcodebuild >/dev/null || die "xcodebuild not found; install Xcode"
command -v xcodegen >/dev/null || die "xcodegen not found; run: brew install xcodegen"

ios_dir=$(cd "$(dirname "$0")/.." && pwd)
cd "$ios_dir"

signing=Config/Signing.local.xcconfig
[ -f "$signing" ] || die "create ios/$signing with DEVELOPMENT_TEAM and PRODUCT_BUNDLE_IDENTIFIER (see ios/README.md)"
setting() {
  sed -n -E "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p" "$signing" | tail -1
}
team=$(setting DEVELOPMENT_TEAM)
bundle_id=$(setting PRODUCT_BUNDLE_IDENTIFIER)
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || die "set DEVELOPMENT_TEAM in ios/$signing to your 10-character Team ID"
[[ "$bundle_id" =~ ^[A-Za-z0-9.-]+$ ]] || die "set PRODUCT_BUNDLE_IDENTIFIER in ios/$signing to a valid bundle ID"

app_profile=$(setting APP_STORE_APP_PROFILE)
share_profile=$(setting APP_STORE_SHARE_PROFILE)
widget_profile=$(setting APP_STORE_WIDGET_PROFILE)
signing_style=automatic
if [ -n "$app_profile$share_profile$widget_profile" ]; then
  [ -n "$app_profile" ] && [ -n "$share_profile" ] && [ -n "$widget_profile" ] ||
    die "set all three APP_STORE_*_PROFILE names in ios/$signing"
  signing_style=manual
fi

if [ "$allow_dirty" -eq 0 ] && [ -n "$(git status --porcelain -- .)" ]; then
  git status --short -- . >&2
  die "ios/ has uncommitted changes; commit them or pass --allow-dirty"
fi

[ -n "$build" ] || build=$(date -u +%Y%m%d%H%M)
[[ "$build" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || die "build number must be like 42 or 1.2.3"

root=${DANE_TASKS_BUILD_DIR:-$HOME/Builds/DaneTasks}
out=$root/$build
derived=$root/DerivedData
[ ! -e "$out" ] || die "$out already exists; pick another --build"

auth=()
signing_flags=()
config=${DANE_TASKS_TESTFLIGHT_CONFIG:-$HOME/.config/dane-tasks/testflight.conf}
if [ -f "$config" ]; then
  # Unattended: testflight-signing-setup.sh made a separate signing keychain
  # and saved an App Store Connect API key, so no password prompt is needed.
  conf() {
    sed -n -E "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p" "$config" | tail -1
  }
  for name in SIGNING_KEYCHAIN SIGNING_KEYCHAIN_PASSWORD_FILE ASC_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID; do
    [ -n "$(conf "$name")" ] || die "set $name in $config (or run ios/scripts/testflight-signing-setup.sh)"
  done
  keychain=$(conf SIGNING_KEYCHAIN)
  password_file=$(conf SIGNING_KEYCHAIN_PASSWORD_FILE)
  key_path=$(conf ASC_KEY_PATH)
  [ -f "$keychain" ] || die "$keychain not found; run ios/scripts/testflight-signing-setup.sh"
  [ -s "$password_file" ] || die "$password_file not found; run ios/scripts/testflight-signing-setup.sh"
  [ -f "$key_path" ] || die "$key_path not found; run ios/scripts/testflight-signing-setup.sh"
  security list-keychains -d user | grep -Fq "\"$keychain\"" ||
    die "$keychain isn't in the keychain search list; run ios/scripts/testflight-signing-setup.sh"
  if ! security show-keychain-info "$keychain" >/dev/null 2>&1; then
    trap 'security lock-keychain "$keychain" >/dev/null 2>&1 || true' EXIT
  fi
  security unlock-keychain -p "$(cat "$password_file")" "$keychain" ||
    die "could not unlock $keychain"
  auth=(-authenticationKeyPath "$key_path" -authenticationKeyID "$(conf ASC_KEY_ID)"
    -authenticationKeyIssuerID "$(conf ASC_ISSUER_ID)")
  signing_flags=("OTHER_CODE_SIGN_FLAGS=--keychain \"$keychain\"")
  echo "Signing with $keychain and App Store Connect API key $(conf ASC_KEY_ID)."
else
  # Over SSH the login keychain is locked, and code signing fails with
  # errSecInternalComponent. Unlock it now, before the slow steps.
  keychain=$HOME/Library/Keychains/login.keychain-db
  if ! security show-keychain-info "$keychain" >/dev/null 2>&1; then
    [ -t 0 ] || die "the login keychain is locked; run this from a terminal so it can ask for your Mac password, or set up unattended uploads with ios/scripts/testflight-signing-setup.sh"
    echo "Unlock the login keychain for code signing."
    security unlock-keychain "$keychain" || die "could not unlock the login keychain"
  fi
fi

mkdir -p "$out"

# Runs a step quietly, keeping the full log and showing its end on failure.
step() {
  local name=$1; shift
  echo "==> $name (log: $out/$name.log)"
  if ! "$@" >"$out/$name.log" 2>&1; then
    tail -n 40 "$out/$name.log" >&2
    die "$name failed; full log: $out/$name.log"
  fi
}

echo "Team $team, bundle $bundle_id, build $build, commit $(git rev-parse --short HEAD)"
step generate xcodegen generate --quiet

if [ "$run_tests" -eq 1 ]; then
  simulator=$(xcrun simctl list devices available |
    sed -n -E 's/^ +iPhone[^(]*\(([0-9A-F-]{36})\).*/\1/p' | head -n 1)
  [ -n "$simulator" ] || die "no iPhone simulator found; install one in Xcode or pass --skip-tests"
  step test xcodebuild test -project DaneTasks.xcodeproj -scheme DaneTasks \
    -destination "id=$simulator" -derivedDataPath "$derived" \
    -resultBundlePath "$out/Tests.xcresult" CODE_SIGNING_ALLOWED=NO
fi

archive=$out/DaneTasks.xcarchive
step archive xcodebuild archive -project DaneTasks.xcodeproj -scheme DaneTasks \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$archive" -derivedDataPath "$derived" -allowProvisioningUpdates \
  ${auth[@]+"${auth[@]}"} ${signing_flags[@]+"${signing_flags[@]}"} \
  CURRENT_PROJECT_VERSION="$build"

plist() { /usr/libexec/PlistBuddy -c "Print :ApplicationProperties:$1" "$archive/Info.plist"; }
[ "$(plist CFBundleIdentifier)" = "$bundle_id" ] || die "archive has bundle ID $(plist CFBundleIdentifier), expected $bundle_id"
[ "$(plist CFBundleVersion)" = "$build" ] || die "archive has build $(plist CFBundleVersion), expected $build"
version=$(plist CFBundleShortVersionString)

if [ "$upload" -eq 1 ]; then destination=upload; else destination=export; fi
cat >"$out/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$destination</string>
  <key>signingStyle</key><string>$signing_style</string>
  <key>teamID</key><string>$team</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict>
</plist>
EOF
if [ "$signing_style" = manual ]; then
  profile_key=${bundle_id//./\\.}
  options=$out/ExportOptions.plist
  plutil -insert provisioningProfiles -xml '<dict/>' "$options"
  plutil -insert "provisioningProfiles.$profile_key" -string "$app_profile" "$options"
  plutil -insert "provisioningProfiles.$profile_key\\.share" -string "$share_profile" "$options"
  plutil -insert "provisioningProfiles.$profile_key\\.widgets" -string "$widget_profile" "$options"
fi

step export xcodebuild -exportArchive -archivePath "$archive" \
  -exportOptionsPlist "$out/ExportOptions.plist" -exportPath "$out/export" \
  -allowProvisioningUpdates ${auth[@]+"${auth[@]}"}

if [ "$upload" -eq 1 ]; then
  echo "Uploaded DaneTasks $version ($build). It shows in TestFlight after Apple finishes processing, usually 5-15 minutes."
else
  echo "Exported DaneTasks $version ($build) to $out/export without uploading."
fi
