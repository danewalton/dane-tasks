#!/bin/bash
# One-time Mac setup so ios/scripts/testflight.sh can sign and upload without
# the login keychain or Xcode's saved Apple account. Run it on the Mac, in a
# terminal. Works with the macOS system bash (3.2).
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ios/scripts/testflight-signing-setup.sh [options]

Creates a separate keychain for signing DaneTasks, imports your signing
certificates into it, and saves an App Store Connect API key. Afterwards
testflight.sh (and testflight-remote.sh, so also an AI agent) can upload
without your Mac password.

Options:
  --p12 FILE        Certificate and private key exported from Keychain Access.
                    Repeat for more than one file. It asks for each password.
  --api-key FILE    App Store Connect API key (AuthKey_XXXXXXXXXX.p8).
  --key-id ID       The key's Key ID (10 characters).
  --issuer-id ID    The Issuer ID shown above the keys in App Store Connect.
  -h, --help        Show this help.

The first run needs --p12 and all three API key options. Run it again later to
add certificates or replace the key. Everything is saved under
~/.config/dane-tasks and ~/Library/Keychains/dane-tasks-signing.keychain-db.
EOF
}

die() { echo "error: $*" >&2; exit 1; }

p12s=()
key=""
key_id=""
issuer_id=""
while [ $# -gt 0 ]; do
  case "$1" in
    --p12) [ $# -ge 2 ] || die "--p12 needs a file"; p12s+=("$2"); shift 2 ;;
    --api-key) [ $# -ge 2 ] || die "--api-key needs a file"; key=$2; shift 2 ;;
    --key-id) [ $# -ge 2 ] || die "--key-id needs a value"; key_id=$2; shift 2 ;;
    --issuer-id) [ $# -ge 2 ] || die "--issuer-id needs a value"; issuer_id=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

[ "$(uname)" = Darwin ] || die "run this on the Mac"

dir=$HOME/.config/dane-tasks
config=$dir/testflight.conf
password_file=$dir/signing-keychain-password
keychain=$HOME/Library/Keychains/dane-tasks-signing.keychain-db

if [ -n "$key$key_id$issuer_id" ]; then
  [ -n "$key" ] && [ -n "$key_id" ] && [ -n "$issuer_id" ] || die "pass --api-key, --key-id, and --issuer-id together"
  [ -f "$key" ] || die "$key not found"
  [[ "$key_id" =~ ^[A-Z0-9]{10}$ ]] || die "the Key ID should be 10 letters and numbers"
  [[ "$issuer_id" =~ ^[0-9a-fA-F-]{36}$ ]] || die "the Issuer ID should look like 01234567-89ab-cdef-0123-456789abcdef"
elif [ ! -f "$config" ]; then
  die "the first run needs --api-key, --key-id, and --issuer-id"
fi
[ ${#p12s[@]} -gt 0 ] || [ -f "$keychain" ] || die "the first run needs --p12"
for p12 in ${p12s[@]+"${p12s[@]}"}; do
  [ -f "$p12" ] || die "$p12 not found"
done
[ ${#p12s[@]} -eq 0 ] || [ -t 0 ] || die "run this in a terminal so it can ask for the .p12 password"

umask 077
mkdir -p "$dir"
chmod 700 "$dir"

# The keychain gets its own random password, not your Mac password. The build
# reads it from a file that only your user can read.
if [ -f "$keychain" ]; then
  [ -s "$password_file" ] || die "$password_file is missing; remove the old keychain with: security delete-keychain $keychain"
else
  openssl rand -base64 32 >"$password_file"
  security create-keychain -p "$(cat "$password_file")" "$keychain"
  echo "Created $keychain"
fi
chmod 600 "$password_file"
password=$(cat "$password_file")
# Lock it again after an hour of no use and when the Mac sleeps.
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"

for p12 in ${p12s[@]+"${p12s[@]}"}; do
  read -rsp "Password for $(basename "$p12"): " p12_password
  echo
  security import "$p12" -k "$keychain" -f pkcs12 -P "$p12_password" \
    -T /usr/bin/codesign -T /usr/bin/security
  p12_password=""
done
# Let Apple's signing tools use the keys without showing a prompt.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null

# Signing only finds keychains in the search list. Put this one first and keep
# the others.
list=("$keychain")
while IFS= read -r line; do
  line=$(sed -E 's/^[[:space:]]*"(.*)"[[:space:]]*$/\1/' <<<"$line")
  [ -z "$line" ] || [ "$line" = "$keychain" ] || list+=("$line")
done < <(security list-keychains -d user)
security list-keychains -d user -s "${list[@]}"

if [ -n "$key" ]; then
  saved_key=$dir/AuthKey_$key_id.p8
  [ "$key" -ef "$saved_key" ] || cp "$key" "$saved_key"
  chmod 600 "$saved_key"
  cat >"$config" <<EOF
# Written by ios/scripts/testflight-signing-setup.sh and read by testflight.sh.
SIGNING_KEYCHAIN = $keychain
SIGNING_KEYCHAIN_PASSWORD_FILE = $password_file
ASC_KEY_PATH = $saved_key
ASC_KEY_ID = $key_id
ASC_ISSUER_ID = $issuer_id
EOF
  echo "Saved the API key and settings in $dir"
fi

identities=$(security find-identity -v -p codesigning "$keychain")
security lock-keychain "$keychain"
echo "Signing certificates in the new keychain:"
echo "$identities"
grep -q '"Apple Development' <<<"$identities" ||
  echo "warning: no Apple Development certificate; archiving needs one" >&2
grep -q '"Apple Distribution' <<<"$identities" ||
  echo "warning: no Apple Distribution certificate; the upload then needs Apple's cloud signing, which needs an Admin API key" >&2
echo "Done. Try: ios/scripts/testflight.sh --no-upload"
