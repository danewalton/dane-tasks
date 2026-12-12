---
name: testflight-upload
description: Build the DaneTasks iOS app and upload it to TestFlight. Use when asked to ship, release, archive, or push the iOS app to TestFlight or App Store Connect, or to bump the iOS build number.
---

# Upload the iOS app to TestFlight

The repository has two scripts:

- `ios/scripts/testflight.sh` runs on a Mac. It runs the unit tests, archives a Release build, and uploads it.
- `ios/scripts/testflight-remote.sh` runs on Linux. It sends the committed `HEAD` to the Mac over SSH and runs `testflight.sh` there with the same options.

## Steps

1. Confirm the user wants to upload. An upload is visible to testers and can't be undone; offer `--no-upload` for a dry run.
2. Make sure the changes to ship are committed. Both scripts refuse uncommitted changes, because the build must match a commit.
3. Run the build from the repository root:
   - On Linux: `ios/scripts/testflight-remote.sh`
   - On the Mac: `ios/scripts/testflight.sh`

   It takes several minutes. Run it in the background with a long timeout and wait for it to finish.
4. Report the version, build number, and commit from the output. The build appears in TestFlight after Apple processes it, usually 5–15 minutes later.

Options (both scripts): `--build N` sets the build number (the default is the UTC time `YYYYMMDDHHMM`, which always increases), `--skip-tests`, `--no-upload`, and `--allow-dirty` (Mac script only).

## Defaults and setup

- SSH host `mac`, checkout `~/build/dane-tasks-validate` on the Mac. Override with `DANE_TASKS_MAC_HOST` and `DANE_TASKS_MAC_WORKTREE`. Never build in the Mac's original clone (`~/repos/dane-tasks`).
- The Mac checkout needs `ios/Config/Signing.local.xcconfig` (git-ignored) with `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER`. The bundle ID must match the app in App Store Connect.
- Signing: if the Mac has `~/.config/dane-tasks/testflight.conf` (made once by the user with `ios/scripts/testflight-signing-setup.sh`), the script uses a separate signing keychain and an App Store Connect API key and never asks for a password. The output then says `Signing with … API key …`. Without it, Xcode on the Mac must be signed in to the Apple account (Xcode → Settings → Accounts), and the login keychain must be unlocked.
- Output and logs go to `~/Builds/DaneTasks/<build>/` on the Mac (`DANE_TASKS_BUILD_DIR` overrides it), never into the repository.

## When it fails

The script prints the end of the failing step's log and the full log path. Read the log on the Mac with `ssh mac 'tail -n 100 ~/Builds/DaneTasks/<build>/<step>.log'` and fix the cause.

- `the login keychain is locked`: unattended uploads aren't set up. Ask the user to do the one-time setup in [Unattended uploads](../../../ios/README.md#unattended-uploads), or to run `ios/scripts/testflight-remote.sh` in their own terminal and type the password. Agents can't run the setup: it needs the user's certificate export and API key. Never ask for a password or pass one on the command line.
- `errSecInternalComponent` or "no signing certificate" in unattended mode: the signing keychain is missing a certificate. Ask the user to run the setup again with a `.p12` holding both the Apple Development and Apple Distribution certificates.
- "Provisioning profile doesn't include signing certificate" during export: use the installed App Store Connect profiles that include the imported Apple Distribution certificate. Set all three names in the build checkout's `Signing.local.xcconfig` as shown in [Use your own App Store profiles](../../../ios/README.md#use-your-own-app-store-profiles).
- Account or provisioning errors: ask the user to check the App ID exists in App Store Connect, and that the API key has the App Manager or Admin role (or, without unattended setup, that Xcode is signed in).
- "bundle version must be higher": pass a higher `--build`.
