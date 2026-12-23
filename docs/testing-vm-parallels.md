# How to set up the Parallels test VM

`just test-ui` and `just test-app` run UI tests in a macOS virtual machine, so that the tests do not take over your mouse, keyboard, and screen. This guide prepares that VM. You do it one time on each Mac. Only `just test-app` needs section 7.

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

The scripts keep the host key of the VM in `~/.ssh/mysli_vm_known_hosts`. Parallels Tools are not needed. The scripts use only SSH.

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

After you install a new Xcode on this Mac, move the old `Xcode.app` in the VM to the Trash, and then do this section again. If the VM has the snapshot `app-tests-clean`, follow "When to make the snapshot again" for this change. `just test-ui` and `just test-app` print a warning when the two versions are different.

## 6. Run the tests

1. Shut down the VM with `sudo shutdown -h now` in the VM.
2. On this Mac, run the tests:

```bash
just test-ui
```

The script starts the VM, runs the tests, copies the result to `build/vm-tests/Results.xcresult`, and shuts down the VM. If the VM was already on, the script leaves it on.

Only one run at a time uses the VM. A second run waits for the first one. The tests use the isolated `--uitesting` preview, so this command needs no snapshot.

## 7. Prepare the VM for tests of the real app

`just test-app` tests the installed, signed Mysli with real macOS permissions. A person approves the permissions one time, and the snapshot `app-tests-clean` keeps them. The permissions stay valid for each new build that a Developer ID certificate of the same team signs.

You need the Developer ID certificate of the team in the keychain of this Mac. `scripts/developer-id-identity.sh` prints its hash.

### Install the signed app

1. On this Mac, build the app. The certificate goes only on the command line, never into the project file.

```bash
xcodebuild -project Mysli.xcodeproj -scheme MysliUITests -derivedDataPath build/vm-app -destination platform=macOS \
  CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=AYBZ665Q8U CODE_SIGN_IDENTITY="$(scripts/developer-id-identity.sh)" build-for-testing
```

2. Start the VM, and copy the app to its `/Applications` folder:

```bash
tar -C build/vm-app/Build/Products/Debug -cf - Mysli.app | ssh -i ~/.ssh/mysli_vm -o IdentitiesOnly=yes -o UserKnownHostsFile=~/.ssh/mysli_vm_known_hosts mysli@mysli-test-seed.local 'tar -C /Applications -xf -'
```

### Change the macOS settings

1. In the VM, run these commands. They stop macOS from opening apps again after a restart, and they turn off the macOS shortcuts that conflict with Mysli (⇧⌘3, ⇧⌘4, ⇧⌘5, and ⌘Space).

```bash
defaults write com.apple.loginwindow TALLogoutSavesState -bool false
defaults write com.apple.loginwindow LoginwindowLaunchesRelaunchApps -bool false
for k in 28 29 30 31 64 65 184; do
  defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add $k '<dict><key>enabled</key><false/></dict>'
done
```

2. Restart the VM with `sudo shutdown -r now`. The shortcuts change only after a restart.

### Approve the permissions

Do these steps in the VM window. Do not disable System Integrity Protection, and do not edit `TCC.db`.

1. Open Mysli, and do its setup with all tools on. Approve each permission that Mysli asks for: Microphone, Calendar, Notifications, Input Monitoring, and Files and Folders.
2. Open **System Settings > Privacy & Security > System & App Protection Override**. Click **+**, select Mysli, and click **Override System Protections**. On macOS 27.3, this setting gives Mysli Accessibility.
3. Open **Screen & System Audio Recording** in **Privacy & Security**. Click **+**, and select Mysli.
4. Wait until Mysli has downloaded the speech model.
5. Quit Mysli, and open it again. In the newest file in `~/Library/Logs/Mysli/`, the line `Permissions:` must show `granted` for each permission.
6. Quit Mysli.

### Make the snapshot

1. Delete the meetings and the files in `~/Library/Logs/Mysli/` in the VM, so that each run starts without them.
2. Shut down the VM with `sudo shutdown -h now`. The script needs a snapshot of a VM that is shut down.
3. On this Mac, make the snapshot:

```bash
prlctl snapshot mysli-test-seed --name app-tests-clean
```

`scripts/test-app.sh` finds the snapshot by this name, and stops if the VM has no snapshot or more than one with this name.

### Run the tests of the real app

```bash
just test-app
```

Each run goes back to the snapshot, installs the new build, runs the tests, shuts down the VM, and goes back to the snapshot again. If the VM is on, the script shuts it down first. The result is `build/vm-app/Results.xcresult`. When a test fails, the script also copies the logs of Mysli to `build/vm-app/MysliLogs/`.

`scripts/test-app.sh` signs the test runner again without the App Sandbox. With the sandbox, macOS shows a dialog that stops the runner before the first test.

Our snapshot does not contain the approval for "Mysli is requesting to bypass the system private window picker", so macOS shows this dialog at the first capture of a run. The tests pass while it is open.

### When to make the snapshot again

Everything that you change in the VM after the snapshot is lost at the next `just test-app`. Make the snapshot again in these cases:

- You change the VM for good, for example with a new Xcode or a macOS update.
- The signing certificate has a different team. Then approve the permissions again too.
- Mysli needs a new permission, or a new setup step.

1. On this Mac, go back to the snapshot. `prlctl snapshot-list mysli-test-seed --json` shows its ID.

```bash
prlctl snapshot-switch mysli-test-seed --id "<ID>"
```

2. Start the VM, make the change, and shut down the VM.
3. Make the new snapshot as described in "Make the snapshot".
4. Delete the old snapshot by its ID, because the script stops when two snapshots have the same name:

```bash
prlctl snapshot-delete mysli-test-seed --id "<ID>"
```

## Limits

- The VM has virtual audio devices. Test real microphones and Teams calls by hand in Mysli RC (`just install-local`).
- `AppDelegate` gets no test-mode branches. The VM exists so that tests can run the production startup code.
