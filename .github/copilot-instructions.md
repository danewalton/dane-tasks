# Project instructions

## iOS validation from Linux

This project has a Mac available over SSH using the host alias `mac`. Use it for
iOS builds and tests. Missing Swift or Xcode on Linux is not a validation blocker.
Check the Mac before reporting that iOS validation is unavailable:

```sh
ssh -o BatchMode=yes -o ConnectTimeout=10 mac 'xcodebuild -version'
```

- Make source changes locally on Linux; build and test on the Mac.
- The Mac clone is under `~/repos` (previously `~/repos/dane-tasks`). Inspect its
  location, revision, and status rather than assuming `~/repos` is the repository.
- A separate validation worktree has been used at `~/build/dane-tasks-validate`.
  Check its status and whether another session is using it before reusing it.
  Otherwise create a separate worktree; leave the original clone's files alone.
- Transfer the exact local source, including relevant uncommitted and untracked
  changes. Verify the source matches before testing. Do not overwrite existing
  work, copy secrets or ignored signing files, or use `rsync --delete` on the
  original clone. Do not commit or push just to run validation.
- Inspect the available Xcode, simulator destinations, and XcodeGen. Generate the
  project from `ios/project.yml` with `cd ios && xcodegen generate`. Run a
  simulator build, then relevant tests using the `DaneTasks` scheme. Use
  `DaneTasksDragTests` for affected UI behavior; follow [the iOS test guide](../ios/README.md#tests)
  for the fixture server and simulator signing requirements.
- Unsigned simulator builds can use `CODE_SIGNING_ALLOWED=NO`; UI tests that use
  the Keychain need simulator ad-hoc signing. Keep logs, DerivedData, and result
  bundles outside tracked source, such as under `~/build/dane-tasks-artifacts`.
- Read failures, fix them locally, sync, and rerun. Report the exact commands,
  results, and source/worktree tested. Simulator checks do not verify physical
  device behavior, APNs delivery, or TestFlight.
- Get approval before changing global Xcode selection, installing software, or
  altering keychains or Apple account settings. Never print credentials or put
  them in source.
- `ios/scripts/testflight-remote.sh` is for requested releases, not routine
  validation: it transfers committed HEAD and invokes the Mac's TestFlight
  script. Do not upload a build unless asked.
