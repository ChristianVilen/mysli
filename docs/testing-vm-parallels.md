# How to set up the Parallels test VM

`just test-ui` runs the UI tests in a macOS virtual machine, so that the tests do not take over your mouse, keyboard, and screen. This guide prepares that VM. You do it one time on each Mac.

See [Testing layers in Mysli](testing.md) for what the UI tests prove.

## Prerequisites

- A Mac with Apple silicon, and Xcode in `/Applications/Xcode.app`.
- Parallels Desktop Pro or Business Edition. The Standard Edition blocks `prlctl`.
- 8 GB of free memory while the VM runs, and disk space for macOS and a second copy of Xcode.

The scripts expect these names:

| What | Default | Variable that changes it |
| :--- | :--- | :--- |
| VM name in Parallels, also its Bonjour name (`<name>.local`) | `mysli-test-seed` | `MYSLI_TEST_VM` |
| User in the VM | `mysli` | `MYSLI_TEST_VM_USER` |
| SSH key on this Mac | `~/.ssh/mysli_vm` | `MYSLI_TEST_VM_KEY` |

`scripts/test-ui.sh` keeps the host key of the VM in `~/.ssh/mysli_vm_known_hosts`. Parallels Tools are not needed. The script uses only SSH.

Never write the password of the VM into this repository.

## 1. Create the VM

1. In Parallels Desktop, create a macOS VM with the name `mysli-test-seed` from the newest restore image. Apple signs no macOS 26 images any more, so our VM has macOS 27.3.
2. In the VM window, make the admin user `mysli`. Skip the Apple ID.
3. In the VM, open **System Settings > General > Sharing** and turn on **Remote Login**.
4. If `scutil --get LocalHostName` in the VM does not print `mysli-test-seed`, run `sudo scutil --set LocalHostName mysli-test-seed` there.

You do all other steps from this Mac.

## 2. Set the Parallels options

1. Give the VM 6 processors and 8 GB of memory. Start it without a window, and keep it on when you close its window. The VM must be shut down for the first command:

```bash
prlctl set mysli-test-seed --cpus 6 --memsize 8192
prlctl set mysli-test-seed --startup-view headless --on-window-close keep-running
```

2. Turn off sharing, so that the VM cannot see your files, clipboard, or camera:

```bash
prlctl set mysli-test-seed --shf-host off --shf-host-defined off --shf-guest off
prlctl set mysli-test-seed --shared-profile off
prlctl set mysli-test-seed --smart-mount off
prlctl set mysli-test-seed --sh-app-host-to-guest off --sh-app-guest-to-host off
prlctl set mysli-test-seed --shared-clipboard off --shared-cloud off
prlctl set mysli-test-seed --auto-share-camera off --auto-share-smart-card off
```

3. Check the result with `prlctl list -i mysli-test-seed`.

`prlctl set --help` lists only categories. `prlctl set <category> --help`, for example `prlctl set startup --help`, lists the options.

## 3. Let this Mac sign in with a key

1. Make a key without a passphrase, because the script cannot type one:

```bash
ssh-keygen -t ed25519 -N '' -f ~/.ssh/mysli_vm
```

2. Copy the key to the VM, and type the password of the VM when `ssh-copy-id` asks for it:

```bash
ssh-copy-id -i ~/.ssh/mysli_vm.pub -o UserKnownHostsFile=~/.ssh/mysli_vm_known_hosts mysli@mysli-test-seed.local
```

3. Open a session in the VM. Run step 4 and the commands of the next two sections there, unless a step says "on this Mac".

```bash
ssh -tt -i ~/.ssh/mysli_vm -o IdentitiesOnly=yes -o UserKnownHostsFile=~/.ssh/mysli_vm_known_hosts mysli@mysli-test-seed.local
```

4. Let `mysli` use `sudo` without a password. The script needs this to shut down the VM.

```bash
echo 'mysli ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/mysli
sudo chmod 440 /etc/sudoers.d/mysli
sudo visudo -c
```

## 4. Prepare the desktop in the VM

UI tests need a desktop that is signed in. The commands use `501`, the ID of the first user of a Mac. `id -u` prints the ID.

1. Turn on automatic login, and turn off the screen lock. For automatic login, the `launchctl asuser` part is necessary, because plain `sudo` fails with error 22. The `read` line keeps the password out of the shell history.

```bash
read -rs vm_password
sudo launchctl asuser 501 sysadminctl -autologin set -userName mysli -password "$vm_password"
sysadminctl -screenLock off -password "$vm_password"
unset vm_password
```

2. Turn off sleep, the screen saver, and automatic updates. Each of them can stop a test run.

```bash
sudo pmset -a sleep 0 displaysleep 0 disksleep 0
defaults -currentHost write com.apple.screensaver idleTime -int 0
for key in AutomaticCheckEnabled AutomaticDownload AutomaticallyInstallMacOSUpdates CriticalUpdateInstall ConfigDataInstall; do
  sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate "$key" -bool false
done
```

3. Allow UI automation without a password prompt. `automationmodetool` must run as the normal user in the desktop session, and it fails as root. It asks for a user name and a password, so it needs the terminal that `ssh -tt` gives.

```bash
sudo launchctl asuser 501 sudo -u mysli automationmodetool enable-automationmode-without-authentication
```

4. Restart the VM with `sudo shutdown -r now`, and make sure that it signs in without a password.

## 5. Install Xcode in the VM

1. On this Mac, copy your Xcode to the VM:

```bash
tar -C /Applications -cf - Xcode.app | ssh -i ~/.ssh/mysli_vm -o IdentitiesOnly=yes -o UserKnownHostsFile=~/.ssh/mysli_vm_known_hosts mysli@mysli-test-seed.local 'sudo tar -C /Applications -xf -'
```

2. In the VM, prepare Xcode for tests:

```bash
sudo xcode-select -s /Applications/Xcode.app
sudo xcodebuild -license accept
sudo xcodebuild -runFirstLaunch
sudo DevToolsSecurity -enable
sudo dseditgroup -o edit -a mysli -t user _developer
```

After you install a new Xcode on this Mac, move the old `Xcode.app` in the VM to the Trash, and then do this section again. `just test-ui` prints a warning when the two versions are different.

## 6. Run the tests

1. Shut down the VM with `sudo shutdown -h now` in the VM.
2. On this Mac, run the tests:

```bash
just test-ui
```

The script starts the VM, runs the tests, copies the result to `build/vm-tests/Results.xcresult`, and shuts down the VM. If the VM was already on, the script leaves it on.

Only one run at a time uses the VM. A second run waits for the first one. The tests use the isolated `--uitesting` preview, so the VM needs no snapshot and no clone.

## Later: tests with the real `AppDelegate`

Nobody has done this part, and no script supports it. The steps below are a plan.

The `--uitesting` preview needs no macOS permission, so the normal ad-hoc signing is enough for it. The real `AppDelegate` needs Accessibility, Screen Recording, and Microphone. macOS connects these permissions to the signature of the app, and an ad-hoc signature changes with every build. These tests need a fixed signing identity.

1. Build with the identity on the command line. Never add a team ID, a signing identity, or Hardened Runtime to `Mysli.xcodeproj/project.pbxproj`.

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

2. Copy `Mysli.app` to a fixed folder in the VM, and open it there one time.
3. In the VM, open **System Settings > Privacy & Security** and approve the permissions that the tests need: Accessibility, Screen Recording, Microphone, and Input Monitoring for Fn dictation. Do not disable System Integrity Protection, and do not edit `TCC.db`.
4. Quit Mysli, remove its test preferences and sample folders, and shut down the VM.
5. Start each test run from this clean state. Use `prlctl snapshot` and `prlctl snapshot-switch` if Parallels supports them for a macOS VM. Otherwise, use `prlctl clone` and delete the clone after the run. Apple's macOS license permits up to two extra macOS copies on each Mac.

If the signing certificate changes, approve the permissions again.

These limits stay:

- The VM has virtual audio devices. Test real microphones and Teams calls by hand in Mysli RC (`just install-local`).
- `AppDelegate` gets no test-mode branches. The VM exists so that tests can run the production startup code.
