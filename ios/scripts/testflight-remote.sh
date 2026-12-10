#!/bin/bash
# Build and upload to TestFlight from a non-Mac machine: sends the committed
# HEAD to a Mac over SSH, checks it out in a dedicated worktree there, and runs
# ios/scripts/testflight.sh with the same options.
#
#   DANE_TASKS_MAC_HOST      SSH host of the Mac (default: mac)
#   DANE_TASKS_MAC_WORKTREE  checkout on the Mac, relative to its home folder
#                            (default: build/dane-tasks-validate). It needs its
#                            own ios/Config/Signing.local.xcconfig.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

host=${DANE_TASKS_MAC_HOST:-mac}
worktree=${DANE_TASKS_MAC_WORKTREE:-build/dane-tasks-validate}

cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  git status --short --untracked-files=no >&2
  die "commit your changes first; the Mac builds the committed HEAD"
fi
commit=$(git rev-parse HEAD)

bundle=$(mktemp)
trap 'rm -f "$bundle"' EXIT
git bundle create "$bundle" HEAD 2>/dev/null
remote_bundle=$(ssh -o BatchMode=yes "$host" 'mktemp -t dane-tasks-bundle')
scp -q -o BatchMode=yes "$bundle" "$host:$remote_bundle"

echo "Building $(git log -1 --format='%h %s') on $host:~/$worktree"
# A terminal lets the Mac script ask for the keychain password.
args=""
[ $# -eq 0 ] || args=$(printf '%q ' "$@")
tty=-T
[ -t 0 ] && [ -t 1 ] && tty=-t
ssh -o BatchMode=yes "$tty" "$host" "set -euo pipefail
cd ~/$(printf '%q' "$worktree")
bundle=$(printf '%q' "$remote_bundle")
trap 'rm -f \"\$bundle\"' EXIT
if ! git diff --quiet || ! git diff --cached --quiet; then
  echo 'error: the Mac checkout has local changes' >&2
  exit 1
fi
git fetch -q \"\$bundle\" HEAD
git switch -q --detach $commit
rm -f \"\$bundle\"
ios/scripts/testflight.sh $args"
