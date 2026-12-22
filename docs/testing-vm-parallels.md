# How to set up a Parallels macOS VM for Mysli tests

This guide explains how to prepare a reusable macOS virtual machine in Parallels Desktop so you can run Mysli UI and end-to-end tests against the real `AppDelegate` without touching your main desktop, preferences, Keychain, or `~/mysli-meetings`.

See [docs/testing.md](testing.md) for how this fits with the faster test layers.

## Prerequisites

- An Apple Silicon Mac with macOS 26 or later.
- Parallels Desktop Pro or Business Edition. Standard Edition blocks `prlctl` command-line automation.
- A fixed Apple signing certificate in your host Keychain (for example, your Apple Development or Developer ID Application identity). Ad-hoc signing changes the app signature on every build, which causes macOS to drop Accessibility, Screen Recording, and Microphone grants.
- Enough free disk space for one stopped seed VM and one temporary clone (about 40 to 60 GB). Apple's macOS license permits up to two extra macOS VM copies per Mac.

## 1. Create the seed VM

1. In Parallels Desktop, create a new macOS VM named `mysli-test-seed` running the same macOS version as your target SDK (macOS 26 or later).
2. During VM setup, skip Apple ID sign-in and iCloud.
3. Create one local admin account (for example, `testuser`).
4. In the VM's Parallels configuration, disable **Share Mac folders** and **Shared Profile** so the VM cannot see your host home directory or `~/mysli-meetings`.

## 2. Prepare the guest macOS environment

Run these steps once inside `mysli-test-seed`:

1. Install Xcode inside the VM (required to run `xcodebuild test-without-building`). Run `sudo xcodebuild -license accept` once in Terminal.
2. Open **System Settings -> Users & Groups** and turn on **Automatically log in as** `testuser` so the desktop unlocks at boot.
3. Open **System Settings -> Lock Screen** and set the display and screen saver to never turn off or require a password.
4. Open **System Settings -> General -> Sharing** and turn on **Remote Login** (SSH) for `testuser`.
5. From your host Mac, copy your SSH public key into the VM so scripts connect without a password:

```bash
ssh-copy-id testuser@<vm-ip>
```

6. Allow UI automation without an interactive password prompt inside the VM:

```bash
ssh testuser@<vm-ip> 'sudo automationmodetool enable-automationmode-without-authentication'
```

## 3. Approve macOS permissions once for the signed build

Never add a team ID, signing identity, or Hardened Runtime to `Mysli.xcodeproj/project.pbxproj` (see `AGENTS.md`). Pass signing overrides only on the command line when building for the VM.

1. On your host Mac, build `Mysli` and `MysliUITests` for testing into a separate folder using your fixed signing identity:

```bash
xcodebuild \
  -project Mysli.xcodeproj \
  -scheme MysliUITests \
  -derivedDataPath build/vm-tests \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="<YOUR_TEAM_ID>" \
  CODE_SIGN_IDENTITY="<YOUR_SIGNING_IDENTITY>" \
  build-for-testing
```

2. Copy `build/vm-tests/Build/Products/Debug/Mysli.app` into the VM's `/Applications` folder (or a fixed test folder such as `/Users/testuser/MysliTest/Mysli.app`).
3. Inside the VM, open that copy of `Mysli.app` once so macOS registers it.
4. Open **System Settings -> Privacy & Security** inside the VM and grant the permissions you want to test:
   - **Accessibility**
   - **Screen Recording**
   - **Microphone** (grant when prompted during a one-time test start)
   - **Input Monitoring** (only if testing Fn dictation)
5. Quit `Mysli.app` and remove any test preferences or sample folders created during setup so the seed starts clean.

Do not disable SIP or edit `TCC.db` directly. Approve each permission through System Settings once, then preserve it in the stopped seed VM.

## 4. Save the clean seed state

1. Shut down `mysli-test-seed` cleanly from inside macOS (do not suspend it).
2. Verify it shows `stopped` on the host:

```bash
prlctl list -a
```

3. Choose one reset strategy:
   - **Snapshot (if supported by your Parallels version for `.macvm`):**

```bash
prlctl snapshot mysli-test-seed --name clean-seed
```

   - **Stopped template clone (works on all Apple Silicon `.macvm` bundles):** leave `mysli-test-seed` stopped and untouched, and clone it before each run with `prlctl clone`.

## 5. Run tests against a fresh VM copy

Each test run follows the same loop from your host Mac:

1. Reset or clone the seed:
   - With snapshots: `prlctl snapshot-switch mysli-test-seed --id <snapshot-id>`
   - With clones: `prlctl clone mysli-test-seed --name mysli-test-run`
2. Start the VM and wait for SSH:

```bash
prlctl start mysli-test-run
```

3. Build for testing on the host with the same signing identity used in step 3, then copy `build/vm-tests/Build/Products` into the VM with `rsync` over SSH.
4. Run `xcodebuild test-without-building` over SSH in the logged-in `testuser` session:

```bash
ssh testuser@<vm-ip> 'xcodebuild test-without-building \
  -xctestrun ~/MysliTest/Products/MysliUITests_macosx*.xctestrun \
  -destination "platform=macOS" \
  -resultBundlePath ~/MysliTest/Results.xcresult'
```

5. Copy `~/MysliTest/Results.xcresult` back to the host if you need failure screenshots or logs.
6. Stop the VM (`prlctl stop mysli-test-run`) and delete the temporary clone (`prlctl delete mysli-test-run`), or revert the snapshot before the next run.

## Limits to keep in mind

- **Hardware audio and real calls.** The VM has virtual audio devices, not your physical microphones or a live Microsoft Teams call. Keep testing real microphones and Teams speaker names manually in Mysli RC (`just install-local`).
- **Signing identity rotation.** If your signing certificate changes, repeat step 3 once and update the clean seed snapshot or template VM.
- **Keep `AppDelegate` free of test branches.** The VM exists so tests can run against the real `AppDelegate` without adding test-mode flags to production startup code.
