# macos-offload

`macos-offload` moves user-owned Xcode and CoreSimulator storage to an external volume without changing the paths Apple tools expect. CoreSimulator system paths stay on the internal volume so simulator startup does not depend on a root daemon accessing removable storage.

The tool mounts APFS sparsebundles at normal Apple paths. It does not use symlinks for managed paths.

Docs: https://rudironsoni.github.io/macos-offload/

## Install

The CLI requires macOS 13 or later. Run `macos-offload components --json` to see each component's `minimumMacOS` and whether this Mac meets it (`supported`). Xcode and individual tools can have additional requirements.

```sh
brew install rudironsoni/tap/macos-offload
```

The formula builds from the tagged source release. If you prefer to tap first:

```sh
brew tap rudironsoni/tap
brew install macos-offload
```

## What It Manages

- `~/Library/Developer/CoreSimulator/Devices`
- `~/Library/Developer/Xcode/DerivedData`
- `~/Library/Developer/Xcode/Archives`
- `~/Library/Developer/Xcode/iOS DeviceSupport`
- `~/Library/Developer/Xcode/UserData/Previews`
- `~/Library/Developer/XCTestDevices`
- Xcode applications in the external Xcode folder or a user-owned app image
- Runtime installer downloads and optional external simulator runtimes
- optional `xcrun`, `simctl`, and `xcodebuild` shims that check the external disk before a command runs
- Package caches of Homebrew, Cargo, uv, Go, pip, SwiftPM, Bun and Gradle
- On request: Rust, Node and Python toolchains, Android SDK, Playwright browsers, AI models and more. See [Tool storage](#tool-storage)

## Quick Start

You need an external SSD formatted as APFS. Quit Xcode, Simulator and running builds, then run:

```sh
macos-offload setup
```

It finds the SSD and asks before it uses it. It shows how much space each folder uses now and what you can choose:

- **Always moved:** simulators, Xcode build data, archives, device support files and previews. New downloads and caches of Homebrew, Cargo, uv, Go, pip, SwiftPM, Bun and Gradle also go to the SSD.
- **You can keep any of these on the Mac:** name them when setup asks, or use `--except archives`. The tool remembers your choice.
- **You choose:** larger tools that use 50 MB or more on this Mac, such as Rust, Python and Node toolchains, the Android SDK, Playwright browsers, AI models and JetBrains caches. Setup shows their sizes. These tools stop working while the SSD is unplugged. The npm cache is not copied. It starts empty on the SSD.
- **You choose:** delete the old caches on your Mac. The tools download or build them again.
- **You choose:** add a marked block to `~/.zshrc`, or to the `.zshrc` in your `ZDOTDIR`, so that new terminals use the SSD.
- **You do it yourself:** OrbStack and Docker Desktop move their own data. Setup shows how much they use, where that setting is and the command that checks the result.
- **You do it yourself:** an Xcode in `/Applications` stays there. Setup shows its size and the commands to move it. An Xcode on the SSD cannot run while the SSD is unplugged.

Before it changes anything, setup shows a plan with sizes. During the copies it says what it is doing, and at the end it shows the free space on the Mac before and after. Every file is copied, compared and also kept as a backup on the SSD. A large simulator folder can take a long time. Preview everything with `macos-offload setup --dry-run`. Nothing is changed until you confirm. If you already have an older or smaller install, setup names what is not on the SSD yet and offers to add it.

**Keep a second backup.** Archives and simulator data cannot be made again. After setup the data and its backup are both on the one SSD, and a backup of only this Mac no longer covers them. Include the SSD in your backups.

The tool remembers the SSD, so later commands need no path:

```sh
macos-offload mounts status   # is everything on the SSD?
macos-offload doctor          # check the whole setup
macos-offload eject           # before you unplug the SSD
macos-offload mounts repair --load      # after an update of macos-offload
macos-offload mounts restore --unload   # move everything back and stop using the SSD
```

For scripts, name every choice: `macos-offload setup --root /Volumes/YourExternalVolume --yes --add rustup --clean-caches --shell`. Without `--add`, `--clean-caches` or `--shell`, `--yes` leaves that part out. Use `--except archives,previews` to keep folders on the Mac. Setup never picks an SSD without your answer. The other commands take the same `--root`, or read `MACOS_OFFLOAD_ROOT`. The examples below use it:

```sh
export MACOS_OFFLOAD_ROOT="/Volumes/YourExternalVolume"
```

## APFS Mount Mode

Use `mounts` when you want Apple tools to see their normal paths backed by APFS sparsebundles:

```sh
macos-offload mounts install --migrate \
  --root "$MACOS_OFFLOAD_ROOT" \
  --home "$HOME" \
  --scope user \
  --load

macos-offload mounts status \
  --root "$MACOS_OFFLOAD_ROOT" \
  --home "$HOME" \
  --scope all
```

Default command output is concise. It shows the human-readable steps and status that matter during normal use. Add `--verbose` when you need raw commands or the full mount-check list.

### Existing local files

Close Xcode and Simulator, shut down all simulators and stop builds before moving data. Use an APFS volume. If any selected local folder contains files, install and repair require an explicit choice, including in unattended scripts and dry runs.

- `--migrate` makes a verified backup and copies its contents into an empty image. Allow room for both copies and extra space for image creation. An occupied image causes migration to stop without merging.
- `--backup-only` makes the same backup and mounts the image without adding the local files to it. Your old local files will only be in the backup.

Both choices retain the backup under `$MACOS_OFFLOAD_ROOT/Xcode/UserBackups/mounts/<operation-uuid>/<component>`. The command prints a plan with sizes first, then one line per copy. Verification checks names, file types, permissions, symlink targets and file contents. The tool rejects symlinked mount paths and refuses to detach another backend. Keep an independent backup as well. The images and these backups share a disk.

### Restore, recover and eject

To bring back the current **mounted image contents**, preview a restore. Check the space estimate, then repeat without `--dry-run`. Use `--only archives` for one component. Omit `--unload` for a partial restore.

```sh
macos-offload mounts restore --root "$MACOS_OFFLOAD_ROOT" --home "$HOME" --only archives --dry-run
macos-offload mounts restore --root "$MACOS_OFFLOAD_ROOT" --home "$HOME" --unload --dry-run
```

Restore verifies a staged copy on the internal disk and refuses to replace an occupied folder. A full restore removes the user installation. Images and backups stay on the SSD. If files of an optional tool would stay on the SSD, the restore stops and says how to move them back. Add `--leave-on-ssd` to leave them there on purpose. Package caches are not copied back. The tools download them again. Restore does not import files saved separately by `--backup-only`.

Sockets and pipes that a stopped program left behind hold no data. Migration, backup, restore and tool transfers skip them and list the skipped paths.

If a migration or restore fails, the tool tries to undo the changes, including the agent file it replaced. An agent that ran before starts again. If that fails, the error says so. Then run `mounts repair --load`. An interrupted operation or failed user uninstall can leave a journal at `~/Library/Application Support/macos-offload/mount-operation.json`. Close busy tools, reconnect the same disk and preview recovery with the original home and configured root. Recovery checks the saved UUID even if macOS assigned another mount point. An interrupted install can also be undone without the SSD. If a folder was filled again in the meantime, recovery keeps the new files beside it as `<folder>.new-<uuid>`.

```sh
macos-offload mounts recover --root "$MACOS_OFFLOAD_ROOT" --home "$HOME" --dry-run
```

Repeat without `--dry-run` to undo the unfinished operation. Keep the journal and any `.offload-<uuid>` folders until recovery finishes. After recovery, run the same `--migrate` command again. If the image already holds files and your local folder has all of them, the tool replaces them with a new copy. This also covers a migration after a restore. If the image holds anything else, migration stops. Use `--backup-only` to mount such an image as it is and keep your local files in `UserBackups`. Each attempt keeps its own backup, so check your folders and delete backups you no longer need.

After a successful migration the tool deletes the old local copy. If it cannot, it prints a warning, and `mounts status` shows the path until the copy is gone. `mounts repair` tries again. It only deletes a copy whose files are all in the backup.

Save your work before running `macos-offload eject --root "$MACOS_OFFLOAD_ROOT" --home "$HOME"`. Preview with `--dry-run`. Eject first looks for programs that use the SSD. If it finds one, it stops nothing and says what to do, for example `cd out of it or close it: zsh (PID 123)` or `run gradle --stop: Gradle daemon (PID 456)`. Then it shuts down simulators in managed device sets, waits for shutdown and sends SIGTERM to your processes whose executables are on the external volume, including tools outside the storage root. It lists what it stopped. It flushes and detaches the images before ejecting the disk. After a simulator ran from a runtime on the SSD, macOS can keep that runtime open for a while, and an Xcode on the SSD after a build. Eject ends Apple's simulator service and its helper `SimLaunchHost`, if no simulator or build runs, because they keep the runtimes open. macOS starts them again when needed. It waits up to two minutes while only macOS uses them. While macOS prepares a runtime, after its first start or a reconnect, eject says so and waits for up to 20 minutes. Ctrl-C stops it and mounts everything again. If eject fails, leave the disk connected.

You can also use the eject button in Finder, or Disk Utility. The agent saves and closes the images first, then lets macOS eject the SSD. It stops nothing:

- If a program, a build or a simulator still uses the SSD, macOS keeps the disk and a notification says what to close. Shut down the simulators yourself, or use `macos-offload eject`, which does it for you. A simulator that keeps everything on the Mac is not in the way.
- If closing the images takes longer than 7.5 seconds, Finder first says that the disk is in use. The agent goes on, ejects the disk itself and tells you when you can unplug it.
- If a notification says "Do not unplug it yet", the images are closed but macOS did not let go of the disk. Eject it in Disk Utility.
- A forced eject cannot be refused. The agent saves the data first if that takes less than 7.5 seconds.

This needs the running agent. `mounts status` says whether it runs.

### Components and profiles

Each managed folder is a component. `macos-offload components` lists them, says which are installed, and says what happens to each while the disk is unplugged.

| Component | Folder |
| --- | --- |
| `devices` | `~/Library/Developer/CoreSimulator/Devices` |
| `derived-data` | `~/Library/Developer/Xcode/DerivedData` |
| `archives` | `~/Library/Developer/Xcode/Archives` |
| `device-support` | `~/Library/Developer/Xcode/iOS DeviceSupport` |
| `previews` | `~/Library/Developer/Xcode/UserData/Previews` |
| `test-devices` | `~/Library/Developer/XCTestDevices` |
| `runtime-installers` | `$MACOS_OFFLOAD_ROOT/Xcode/RuntimeInstallers` (plain files) |
| `xcode-apps` (yolo) | `~/Library/Developer/Offload/Xcodes` |
| `runtimes` (yolo) | `~/Library/Developer/CoreSimulator/Profiles/Runtimes` |
| `runtime-image` (explicit yolo choice) | `~/Library/Developer/Offload/RuntimeImage` |
| `rustup` (yolo) | `~/.rustup` |
| `jetbrains` (yolo) | `~/Library/Caches/JetBrains` |
| `uv-python` (yolo) | `~/.local/share/uv/python` |
| `mise` (yolo) | `~/.local/share/mise` |
| `nvm` (yolo) | `~/.nvm` |
| `pnpm` (yolo) | `~/Library/pnpm/store` |
| `android-sdk` (yolo) | `~/Library/Android/sdk` |
| `android-avd` (yolo) | `~/.android/avd` |
| `playwright` (yolo) | `~/Library/Caches/ms-playwright` |
| `huggingface` (yolo) | `~/.cache/huggingface/hub` |
| `ollama` (yolo) | `~/.ollama/models` |
| `colima` (yolo) | `~/.colima` |

`macos-offload components` also says whether the data of a component can be built again, downloaded again, or cannot be made again, and on which macOS versions it was tested with a real disk. `runtimes` and `runtime-image` are experimental. `runtime-image` is not tested with a real Apple runtime.

If one of the optional folders is a link that you made yourself, the `yolo` profile leaves it as it is. If you name the component, the install is refused and says why.

A first `mounts install` selects the six standard mounts, the installer directory and the default tool stores. To start with fewer folders, use `--only devices,derived-data` or exclude folders with `--except archives`. The `yolo` profile also allows components that can break running tools when unplugged. An explicit `mounts install --profile yolo` adds any missing standard components, the Xcode image, the writable runtime image and YOLO tool stores. If you already chose the read-only runtime it keeps that variant. A plain repeat install keeps the saved selection. Existing local data still requires a migration choice.

The agent, status, flush, doctor and shims read the selection from `mounts.json`. An install from 0.3.3 keeps its three mounts (`devices`, `derived-data`, `archives`). Install or repair upgrades the file to schema version 2, which 0.3.3 refuses to read.

- **Add folders** with `mounts install --only previews` or select a profile with `mounts repair --profile default --except previews`. Both commands keep existing components. On an existing install, `--except` alone adds nothing. A component that you exclude, remove or restore stays on the Mac until you name it again with `--only` or `setup --add`.
- **Remove folders** with `mounts uninstall --only archives`. To keep just the named components and remove the rest, use `mounts uninstall --except devices,archives`. The data stays in the images. Removal unlocks the empty folders on the Mac. Removing or restoring `xcode-apps` also restores the Xcodes settings managed by this tool, even if other components remain installed.
- **Remove the whole user install** with `mounts uninstall --unload`. This removes the agent and saved selection after all the mounts detach. It also removes the block that setup added to `~/.zshrc`.

If adding components fails, the tool tries to detach the additions and restore the original folders and previous selection. If a mount stays busy, close the tool using it. Follow the recovery instructions when a journal remains.

If a first install fails, the tool detaches what it mounted and forgets the selection. Images it created stay on the SSD. Fix the reported problem and run the same command again. This also works after a failed `--migrate`. If a mount stays busy, close the tool using it. Run `mounts recover` when a journal remains. Without one, the whole selection stays recorded. Run `mounts repair` to finish or `mounts uninstall --scope user` to remove it.

### Tool storage

The default tools keep their usual command names. The tool installs launchers in `~/.local/bin` for `brew`, `cargo`, `uv`, `uvx`, `go`, `pip`, `pip3`, `swift`, `bun`, `bunx` and `gradle`. Selecting `npm` adds `npm` and `npx`. A launcher finds the next program of that name on PATH, checks the SSD identity and starts the program with its storage on the SSD. It leaves the Homebrew prefix and shell startup files alone.

Put `~/.local/bin` first on PATH. A launcher is only made for a program that is already installed. Run `mounts repair` after you install another one.

Some programs do not go through a launcher, such as `pip` in a virtual environment, `python3 -m pip`, `./gradlew` and a `uv` that is installed in `~/.local/bin`. To cover them in your terminal, let setup edit `~/.zshrc`, or add this line yourself:

```sh
eval "$(macos-offload tools env)"
```

It sets the storage of uv, Go, pip, Bun and Gradle for that shell. If the SSD is absent, it warns and sets nothing. With the line alone, run it again after you unplug or reconnect the SSD.

- Your own setting wins if you already set a variable such as `GOCACHE`, `CARGO_HOME`, `HOMEBREW_CACHE` or `npm_config_cache`.
- Homebrew also uses the SSD when a program starts it by its full path. For that the running agent keeps a marked `HOMEBREW_CACHE` line in `~/.homebrew/brew.env` while the SSD is ready. It takes the line away when the SSD goes and when the agent stops, so Homebrew always has a cache that works. It adds nothing if you set `HOMEBREW_CACHE` in your shell or in a Homebrew settings file, or if that file is a link.
- `brew doctor` warns that another `brew` shadows Homebrew. That is the launcher, and it is harmless. Do not follow its advice about PATH. To avoid the warning, leave `homebrew` out with `--except homebrew`.
- Cargo keeps sign-ins, `config.toml` and installed programs in `~/.cargo`. Gradle keeps `gradle.properties` and its init scripts in `~/.gradle`. The SSD holds links to them.
- If `~/.cargo/config.toml` contains relative paths, Cargo uses `~/.cargo` for projects outside your home, so that the paths keep their meaning.
- With the block from setup, open terminals follow the SSD. The settings go away when it is unplugged and return when it is back.
- `swift` uses the SSD for `build`, `test`, `run` and `package`. Everything else runs exactly as typed.
- Applications such as Xcode and Android Studio do not use the launchers.

**Free the old caches.** Existing caches stay on the Mac until you delete them. The tools download or build them again. Setup offers this, and you can do it later:

```sh
macos-offload tools clean --dry-run
macos-offload tools clean
```

It only deletes the usual cache folders in your home, and only for tools whose storage on the SSD is in use. It leaves folders behind links, on other volumes or in a place you chose yourself. It also keeps a cache that a running program or one of your own settings, such as `GOMODCACHE`, still uses, and says why.

- Check `command -v brew`, `brew --cache` and `go env GOCACHE`. Absolute executable paths and applications with a separate PATH bypass the launchers. Homebrew is the exception. Homebrew settings files can override the cache location.
- When their storage is unavailable, the launchers of default tools warn and use the normal folders on the Mac. This covers an absent SSD, an unfinished operation and a damaged configuration. They say `SSD offline` when it is absent, or the real reason. The npm and npx launchers stop in all these cases, with exit code 69 when the SSD is absent. So do rustup, Cargo from rustup, Colima, and the pnpm commands that need the store. Set `MACOS_OFFLOAD_SHIM_BYPASS=1` to skip the check for one command. A running server started through npx may still need files in that cache. Stop it before ejecting.
- Installation never overwrites an unrelated launcher. If `~/.local/bin` is a symlink or already holds your own program, the install warns, skips that launcher and sets up the rest. Setup does the same for the `xcrun`, `simctl` and `xcodebuild` wrappers. Naming `homebrew` with `--only`, or installing `npm`, reports an error instead. Uninstall removes only unchanged launchers. If the offload binary is missing, the launchers pass through to the underlying programs.

If a tool store or the installer directory is missing, the images still mount. `mounts status` names the missing folder and `mounts repair` checks it again. Repair recreates missing caches, but not folders that you adopted.

There are three kinds of tool storage:

- **Package caches** are ordinary directories under `$MACOS_OFFLOAD_ROOT/Tools`. The launchers point the tools at them.
- **Toolchains, SDKs, browsers and models** are disk images at their usual folder, such as `~/.nvm`. They work from every terminal, editor and script with no special command. While the SSD is away the folder is empty and locked, so the tool stops with an error and does not download everything again to the Mac. Some errors are unclear. nvm, for example, only says that a command is not found.
- **Docker Desktop and OrbStack** move their data with their own setting. The tool checks that the setting points to the SSD, and names a wrong path when the SSD came back under another name.

For the package caches, npm, Docker and OrbStack you can also use `tools run` to apply the settings to one command and its children. The command stops before starting the child if a selected store is unavailable.

New Homebrew, Go, pip, uv, SwiftPM and Bun cache folders use `ID.noindex` as a Spotlight hint. The tool asks macOS to exclude these folders from backups and warns if it cannot verify the flag. Existing and adopted folders keep their names and settings. The tool leaves Spotlight privacy settings, the volume itself, Archives, devices, models, VM disks and `UserBackups` alone. Check your backup coverage separately before trusting the SSD with irreplaceable files.

| Tier | IDs | Scope | While the SSD is away |
| --- | --- | --- | --- |
| Default | `homebrew`, `uv`, `pip`, `bun`, `go`, `swiftpm` | Downloads, package and build caches | Works with the normal cache on the Mac |
| Default | `cargo`, `gradle` | Cargo registry and Gradle user home | Works with the normal folder on the Mac |
| YOLO | `npm` | npm and npx cache | Stops |
| YOLO | `rustup`, `uv-python`, `mise`, `nvm`, `pnpm` | Toolchains and the pnpm store | Stops |
| YOLO | `android-sdk`, `android-avd`, `playwright`, `jetbrains` | SDK, virtual devices, browsers and editor caches | Stops |
| YOLO | `ollama`, `huggingface` | Models. Sign-ins and keys stay on the Mac | Stops |
| YOLO | `orbstack`, `docker`, `colima` | Virtual disks | Stops |

pnpm links projects to its store. Projects that stay on the Mac get full copies instead, so moving only the store can use more space on the Mac. Setup does not offer it.

When its folder is not reachable, Gradle can fail with a message that does not mention the disk. Reconnect the SSD, or run `gradle --stop` and start the build again.

```sh
macos-offload mounts install --profile yolo --only homebrew,npm,android-sdk,playwright --dry-run
macos-offload tools run go -- go env GOCACHE GOMODCACHE
macos-offload tools adopt gradle "$MACOS_OFFLOAD_ROOT/ExistingGradle" --dry-run
macos-offload tools run gradle -- ./gradlew tasks
macos-offload tools import go /path/to/cache-tree --dry-run
macos-offload tools export go "$HOME/RecoveredGoCaches" --dry-run
```

Set `MACOS_OFFLOAD_ROOT` or pass `--root PATH` before the command separator. Apply a previewed install before using its stores. Close the affected tools before transferring data. `tools adopt` records an existing directory under the storage root by relative path. `tools import` copies into a fresh directory, verifies the copy and saves its location. Neither replaces a populated store. `tools export` copies to an unused path whose parent exists. The original stays in place. Export before removing a tool selection if you want a local copy. Restore and uninstall stop redirection and leave these directories on the SSD.

Review whole tool homes before copying. Cargo and Gradle homes may contain credentials, settings and executable scripts. Use only a trusted disk.

Use the product's storage controls to relocate virtual disks. Stop the product before adopting its existing directory. Docker Desktop and OrbStack require their configured directory and a nonempty `Docker.raw` or `data.img.raw` there before a managed command starts. Docker Desktop and OrbStack stores support adoption only. To move the data back, choose the original folder in the product, start it once to check your containers, then run `macos-offload mounts uninstall --only docker` or `--only orbstack`. The eject command asks you to quit them only while their disk is on the SSD. Launching a GUI directly bypasses the command checks.

### When the external disk is unplugged

The tool is built for a disk that can disappear at any time. The Mac, git, the shell and the Command Line Tools keep working. What needs the SSD stops with a message:

- `mounts status` and `doctor` print one line, `OFFLINE`, and exit with code 69. This is not a fault. A locked disk is named as locked.
- You get one notification, `SSD disconnected`. There is none after an eject, with the command or in Finder, or during sleep.

- While no image is mounted, each empty managed folder is read-only (mode 0555). A build or simulator that runs without the disk fails with "Permission denied" instead of quietly writing to the internal disk. `mounts uninstall` makes the folders writable again. A folder containing local data stays untouched until you choose a data policy.
- The agent writes pending data in every mounted image to the disk every second. Data written in the last second or so before an unplug can still be lost, and up to about 6 seconds while big files are written without a break. `macos-offload mounts flush` does one flush now.
- A quick reconnect can leave a dead attachment listed at the correct path. The agent, `mounts status` and `doctor --strict` check whether the mounted image still responds. The probe sets the root directory's existing timestamps and requests a full sync. The mount engine only forces a detach after confirming a device error on a managed image.
- Before releasing a dead simulator image, the tool tries to shut down lingering devices in that set and waits for shutdown. If CoreSimulator cannot read the set, the agent logs the failure and continues recovery. It never requests a global shutdown or deletes a device. macOS 26 keeps a running simulator alive after its disk was pulled. Its apps would then save to a disk that is gone, so the agent shuts such a simulator down when the SSD is back. Start it again as usual.
- The disk is found by its volume UUID, so it may come back under another name or mount path. The saved root does not change.
- If the mount table or the list of attached images cannot be read, commands stop with an error. They never treat "unknown" as "not mounted".

In simulated pulls of a disk image during writes, three busy folders lost the last 0.3 to 0.7 seconds, and up to 5.5 seconds while big files were written without a break. A file that was being created at that moment can come back empty. In 24 such pulls every image opened again without errors. A plain external APFS disk lost up to 13 seconds in the same test. A real cable was not tested. A program that overwrites part of a file and forces it to the disk is safer on a plain disk: an image can lose the last moment of that too. To try it with your own cable, `scripts/try-unplug.sh` in the source uses throwaway files. Use a spare disk, because a pull can damage what other programs write to that disk.

After an unplug without eject, a crash or a restart of the Mac, the agent checks an image that holds your own files, such as Archives, once with `fsck_apfs` before it mounts it again. That took about 0.6 seconds for 100,000 files. Images with files that tools can make again are not checked. If macOS finds damage, that image stays locked and the agent tells you to run First Aid in Disk Utility. The other images are mounted as usual. Then run `macos-offload mounts repair`.

If `mounts.json` is lost while images are still attached, commands stop, name those images and print the repair command. They forget nothing.

Eject before disconnecting, with `macos-offload eject` or in Finder. An unplug without eject loses the last seconds of writes, and space freed inside an image shortly before the unplug may not return to the disk.

### Xcodes and Xcode applications

Xcodes owns installation, listing, selection and removal. To keep applications in a sparsebundle, install `xcode-apps` before setting up the profile. Otherwise Xcodes uses the external Xcode folder directly. Unplugging a running Xcode image can hang a compiler or crash a build. Close Xcode and eject first.

```sh
macos-offload mounts install --profile yolo --only xcode-apps --dry-run
macos-offload xcodes install-profile --shell --app --dry-run
macos-offload xcodes doctor
macos-offload xcodes install 27.0 --dry-run
macos-offload xcodes adopt "/Applications/Xcode.app" --dry-run
macos-offload xcodes run Xcode.app -- xcodebuild -version
```

Remove `--dry-run` to apply a previewed command. The profile installs the user mount agent and sets `XCODES_DIRECTORY`. A running agent refreshes it at login. The optional `--shell` flag manages a marked block in a regular, user-owned `~/.zshrc`. The optional `--app` flag sets Xcodes.app's `installPath` and `localPath` preferences. Quit Xcodes.app first. Use `xcodes uninstall-profile` to restore prior settings independently of mounts. Full user uninstall does this too. It checks first that Xcodes.app is closed and your managed `.zshrc` block is unchanged, before it detaches anything. If you change application storage or the SSD mount path, remove and reapply the settings to update fixed shell and app paths.

The install command runs `xcodes download` followed by `xcodes install --path`. It sets the child process home to `Xcode/XcodesCLI` on the SSD so Xcodes can stage its archive and configuration there. It also sets a temporary directory on the SSD for extraction. Install aria2 with `brew install aria2` so that downloads go straight to the SSD. Without aria2, Xcodes keeps a running download on the internal disk, whatever the temporary directory says. The tool then warns you and stops if less than 16 GiB is free there. If such a download is interrupted, the error names the file that may remain. Xcodes may prompt for sign-in again. Leave at least 40 GiB free for Xcode or 16 GiB for a runtime download. These are preflight estimates. Actual requirements vary.

Adoption copies an existing Xcode, verifies the Apple signature and version and refuses to overwrite a destination. It keeps the original unless you confirm moving it to Trash in a terminal. A failed copy is removed. If that is impossible, for example because the SSD disconnected, the error names it. The next run lists copies left by an interrupted one. It keeps the selected Xcode in place. Use the actual installed app name with `xcodes run` to set `DEVELOPER_DIR` for one command. If the selected external Xcode disappears, reconnect the disk or switch back to installed Command Line Tools yourself with `sudo xcode-select -s /Library/Developer/CommandLineTools`. The agent never runs that command. `doctor` fails when the selected Xcode is not there and prints this line.

You can run `xcodes adopt` again to finish an adoption. It checks the copy that is there and offers to move the original to the Trash. Empty the Trash to free the space.

### External simulator runtimes

These modes are experimental. The writable runtimes are tested with Apple's runtimes for Xcode 26 and 27, on test Macs and not with a cable that is really pulled. In one of 14 tests with Xcode 27 the folder of the runtimes stayed after the disk was gone, and the cause is not known. The read-only runtime is not tested with a real Apple runtime. Apple's system runtimes and `/Library/Developer/CoreSimulator` stay internal. Use `macos-offload xcodes runtime-download "iOS 26.2"` to download an installer to the SSD. For iOS and tvOS 18, watchOS 11, visionOS 2 and later it uses Apple's own `xcodebuild -downloadPlatform`. Older versions need the Xcodes CLI. A build number works too, for example `"iOS 24B8117"`. Some iPhones have a runtime of their own with the same version as the normal one. The tool finds the normal one in Apple's public list of runtimes and asks for exactly that build. This alone does not install a runtime. The command prints the line that installs it on the internal disk. Use trusted Apple files. Choose one of these two modes.

**Writable runtimes** use an APFS sparsebundle in the folder where macOS itself looks for runtimes, so Xcode, `xcodebuild` and `simctl` can all find them. Point the import to Apple's installer. It opens the installer read-only, copies and compares the runtimes in it, and closes it again. It needs no administrator password. It can take 20 minutes or more. You can stop it with Ctrl-C and run it again.

```sh
macos-offload mounts install --profile yolo --only runtimes --dry-run
macos-offload xcodes runtime-import "/path/to/Runtime.dmg" --dry-run
```

A runtime needs more space unpacked than its installer: iOS 26.5 needs about 22 GB. When the runtime works, you can delete the installer. If the same runtime is also installed on the internal disk, delete that one: the import prints the commands.

With Xcode 27 or later you can choose the simulators of these runtimes as usual. Xcode 26 shows no simulator and does not build for one unless the runtime of its own iOS version is also installed on the internal disk. `simctl` works with both.

Apple's simulator service reads the runtimes only when it starts. macos-offload restarts it after an import and when the SSD returns, but not while a simulator or a build runs. Then it waits until they end.

After the copy, the import asks macOS to make its library cache for the runtime and waits for it, which takes minutes. The runtimes of Xcode 27 come with this cache, so the import skips this step for them. Without this cache the first start of a simulator takes much longer. macOS keeps the cache on the internal disk, about 3 GB for iOS 26.5. If macOS cannot make it, the import says so and the runtime still works.

An unpacked `.simruntime` folder works too, if you can read all of it. The folders that macOS shows for its own runtimes have protected parts, so use the installer for those. Existing user runtime folders require an explicit migration choice.

**Read-only runtime** uses one Apple DMG containing `Library/Developer/CoreSimulator/Profiles/Runtimes`. It needs less space, but Xcode and `xcodebuild` do not see it. Without the writable runtimes, the import keeps the DMG as it is. Import it first, then attach it. The import copies the file to `Xcode/RuntimeInstallers/Runtime.dmg` and verifies the copy. Existing files are never replaced.

```sh
macos-offload xcodes runtime-import "/path/to/Runtime.dmg" --dry-run
macos-offload mounts install --profile yolo --only runtime-image --dry-run
```

Apply each step before previewing the next. The simulator commands and managed simctl shims supply the image's `--profiles` path. Explicit profiles take precedence. Other applications, including Xcode and its command line tools, do not get this path. To change variants, shut down simulators and uninstall the current runtime component first. The images and downloads stay on the SSD. Restore detaches a read-only image and leaves the installer on the SSD.

### Sleep, wake and recovery notifications

For ordinary sleep the agent has a ten-second preparation budget. It flushes managed images and the SSD, tries to detach idle images without force, checks that their attachments disappeared and flushes the SSD again. The agent flushes the SSD even when only tool stores or installer downloads are selected. Active sessions and busy images can stay mounted. If a sync stalls, the Mac can sleep before it completes. **Sleep alone never means the SSD is safe to unplug.**

When you intend to disconnect, save your work and close Xcode. Preview with `macos-offload eject --sleep --root "$MACOS_OFFLOAD_ROOT" --home "$HOME" --dry-run`. Remove `--dry-run` to perform the eject and request sleep. This uses the simulator shutdown and tool termination behavior described above. Detected active Xcode sessions, builds, tests and device operations block the request. The tool requests sleep only after checking that the external APFS volume and backing devices have disappeared. If a step fails, check `mounts status` before retrying. Some tools may already have stopped or the disk may already be ejected.

After macOS signals that wake is complete, the agent waits half a second and looks up the SSD by its saved UUID. It checks surviving mounts, reattaches missing images and verifies the APFS mounts and their backing images before reporting ready. For a delayed SSD or a failed attach it retries after 1, 2, 4, 8, 15 and 30 seconds. While the SSD is connected it then tries again every 30 seconds, unless the problem needs your action. Disk events can restart recovery. Reconnect an ejected SSD or unlock an encrypted one in macOS. The agent does not unlock disks or relaunch apps or simulators. A different volume at the same path blocks recovery.

Run `macos-offload mounts status` for current readiness and the last sleep and wake results. An incomplete result means the agent could not confirm a step before the deadline or an interruption. The JSON report includes `lifecycle.lastSleep`.

The agent checks for local files when reconciliation fails and every 30 seconds while a mount is absent. If a folder contains files, the agent leaves them alone and sends a macOS notification with a repair command. Reconnect the SSD, close Xcode and Simulator, shut down simulators and review the plan first.

```sh
macos-offload mounts repair --root "$MACOS_OFFLOAD_ROOT" --home "$HOME" --scope user --backup-only --dry-run
```

Remove `--dry-run` to preserve the local files in a separate verified backup and reconnect the existing image. Nothing is merged. If a notification is hidden, the same command is in the agent log.

For a mounted simulator device set, the agent watches runtime availability. If a previously available runtime disappears and returns, the agent attempts a normal remount of the device image once the set is idle. It skips busy sets and retries later. The agent attaches runtime storage before device sets, and preserves it when a dependent simulator is busy.

### What the shims do

The shims are links to `macos-offload` in `~/.local/bin`. Installation replaces scripts from earlier versions and preserves unrelated files and edited wrappers. A full uninstall removes the links. If a conflict is reported, inspect the named path and choose another `--shim-dir` or move your script yourself.

The shims decide first what a command needs, then run the real tool in place of themselves, so input, signals, live output and exit codes are the tool's own.

- Commands that never touch the managed folders run exactly as typed and never look at the disk: `xcodebuild -version`, `-license`, `-runFirstLaunch`, `-downloadPlatform`, `-create-xcframework`, `xcrun --find`, `simctl help`, `simctl list runtimes`, and others. The optional runtime images require the SSD for runtime queries through the shims. Unrelated tools pass through `xcrun`, such as `xcrun clang` or `xcrun swift`.
- Queries and exports such as `xcodebuild -list`, `-showBuildSettings` or `-exportArchive` use the disk when it is there. Without it they still run, after one warning line on stderr.
- Builds and simulator commands that need a selected folder require the disk. When it is absent, the shim prints the reason and exits with code 69. A build with its own `-derivedDataPath` on the Mac, or a DerivedData folder on the Mac in the settings of Xcode, still runs, unless it uses a simulator. An archive also needs its own `-archivePath`.
- When the disk is connected but its storage cannot be made ready, the shim says so, points to `macos-offload mounts status`, and exits with the code of that error.
- Your arguments are never replaced or dropped. For an `xcodebuild` command that loads a project and does not name its own `-clonedSourcePackagesDirPath`, the shim adds one on the disk. It sets `TMPDIR` to the disk unless you chose a folder yourself, and `NSUnbufferedIO=YES` for `xcodebuild` unless you set that variable yourself.
- After a full uninstall, shims you left in place run the real tools untouched while the disk is absent. An unfinished operation still blocks them until you run `mounts recover`.
- `MACOS_OFFLOAD_SHIM_BYPASS=1` runs the real tool untouched. If the `macos-offload` binary is removed, the shims run the real tools with no checks, and `macos-offload doctor --require-shims` reports that as a failure.

### When the external disk fills up

When the disk has no room left, macOS ejects the image that is being written and unflushed data is lost. The agent mounts the image again when it can.

`mounts install` puts a 2 GB reserve file at `$MACOS_OFFLOAD_ROOT/Xcode/.macos-offload-reserve` when the disk has at least 4 GB free. `mounts status` warns below 5 GB free and fails below 1 GB. To recover from a full disk:

```sh
macos-offload mounts reserve --root "$MACOS_OFFLOAD_ROOT" --release
macos-offload mounts repair --root "$MACOS_OFFLOAD_ROOT" --home "$HOME" --scope user
# delete what you do not need, then put the reserve back
macos-offload mounts reserve --root "$MACOS_OFFLOAD_ROOT" --restore
```

An existing reserve keeps its size. For another size, release it and run `--restore --size-mb N`.

The tool uses `diskutil image` when `create blank` supports `--fs`. On systems such as macOS 15 that lack this option, it uses `hdiutil` for image creation and attachment. Before formatting a new image, the tool checks its device against the attachment inventory. If cleanup cannot be confirmed after a failure, keep the reported image and inspect it in Disk Utility before retrying.

### Get space back on the SSD

Files that you delete inside an image do not always free space on the SSD. Quit the tools that use the image, then preview:

```sh
macos-offload mounts compact --detach --only device-support --dry-run
```

Omit `--dry-run` to run it. The command detaches the image, makes it as small as its files allow for a moment, compacts it, gives it its old size back and mounts it again. It says how much was freed. Without `--only`, it takes every installed writable image. Without `--detach`, it refuses to start if a selected image is attached. It never forces a detach, and it refuses a missing or linked image or one on a different volume.

Compaction has no time limit, and a large image can take hours. The images that stay mounted are still saved every second. The old sizes are written to a journal first. After Ctrl-C the command puts the sizes back before it stops. After a crash or an unplug, connect the SSD and run `macos-offload mounts recover`, or `macos-offload mounts repair`. If the command was ended with `kill -9`, a helper of macOS can keep the image open. Recovery then names it and prints the command that ends it. An almost empty image can keep up to about 440 MB.

### The agent, updates and privacy

- **After an update of `macos-offload`** the old agent keeps running. `mounts status` says so. Run `macos-offload mounts repair --load`.
- **After a macOS update** you get a notification. Run `macos-offload doctor`. It writes, reads and deletes one small file in each mounted image.
- **If the agent is turned off** in System Settings > General > Login Items & Extensions, `mounts status` says so. Turn it on there.
- **If macOS blocks access to the SSD**, allow `macos-offload` in System Settings > Privacy & Security under Files & Folders or Full Disk Access. Then run `macos-offload mounts repair --load`.
- **From `xcode-offload` or `xcode-storage`**, the names before 0.3.3: install and repair take over the saved SSD and remove the old agent of your user. For old system files they print the command to run.

### Encrypted volumes

If the saved SSD is locked, unlock it in Finder or Disk Utility. The agent waits for the volume and checks its UUID again. The CLI never requests or stores a passphrase.

## Verification

For a saved installation, `doctor` checks the selected storage even if you never ran `init`. Add `--strict` to check launchd and legacy system jobs. CI runs user verification on a disposable APFS image, including `doctor --skip-simctl`, then verifies cleanup and detaches the image.

`mounts verify --mode user` runs the mount flow inside a scratch folder, with its own temporary home. It does not touch your real home:

```sh
macos-offload mounts verify \
  --scratch-root "/Volumes/YourExternalVolume/macos-offload-verify" \
  --mode user
```

`--mode e2e` is different. It is not disposable: it installs into your real home, loads the LaunchAgent, and uninstalls again. Only the disk images live in the scratch folder. Run it only on a machine with no install, such as a CI runner. It needs `--allow-sim-delete`, and it refuses to start, without changing anything, when:

- a folder of any component in your home contains anything, or is a symbolic link
- a `macos-offload` LaunchAgent is installed or loaded, or `mounts.json` or `mount-state.json` already exists
- a managed path is mounted or linked, the mount table is unreadable, or launchd cannot confirm that both agents are absent
- an operation journal, saved Xcodes settings or an existing launcher in `~/.local/bin` is present

In both modes the scratch folder is kept, its path is printed, and the command exits non-zero when uninstall fails, when `Xcode/UserBackups` exists (even if empty), when the scratch directory changes identity, or when a mount or attachment remains. In `e2e` mode the same happens when the LaunchAgent is still loaded after uninstall. Remove it yourself after you have looked inside.

## Retire Legacy System Mounts

Older releases installed root LaunchDaemons for CoreSimulator system paths. Retire both historical jobs without detaching an active runtime parent:

```sh
sudo macos-offload mounts uninstall \
  --root "$MACOS_OFFLOAD_ROOT" \
  --home "$HOME" \
  --scope system \
  --unload \
  --on-reboot
```

Restart once, then run `doctor --strict`. The legacy sparsebundles remain untouched on the external volume for recovery, but they are no longer mounted.

## Simulator Recovery

CoreSimulator should see the normal Apple device path:

```text
~/Library/Developer/CoreSimulator/Devices
```

That path should be backed by the managed `DeviceSet.sparsebundle`, not by a symlink and not by a raw physical external APFS volume mounted directly at the device path. Raw external APFS can look correct in `mount`, but CoreSimulator can still fail to create or update simulator state there.

Use the tool to repair the mount and recreate the simulator inside the managed device store:

```sh
macos-offload mounts repair \
  --root "$MACOS_OFFLOAD_ROOT" \
  --home "$HOME" \
  --scope user \
  --load

macos-offload sim reset \
  --name Orlix-iPhone-15-Pro-Max \
  --device-type com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro-Max \
  --runtime com.apple.CoreSimulator.SimRuntime.iOS-26-5 \
  --verify \
  --screenshot /tmp/orlix-verify.png
```

Both `sim recreate` and `sim reset` replace a simulator by exact name. Multiple matches stop the command. The new device gets a fresh UDID before the original is removed. With `sim reset --verify`, the replacement must boot, return a response and complete a screenshot command first. If a check fails, the original stays and the replacement can remain too. Inspect both UDIDs with `sim devices --all` before retrying. A successful reset deletes the original device and its data.

## Command Groups

```text
macos-offload setup
macos-offload doctor
macos-offload repair
macos-offload init
macos-offload mount devices
macos-offload unmount devices
macos-offload install-shims
macos-offload mounts install|repair|status|verify|uninstall|restore|recover|eject|compact|flush|reserve
macos-offload tools run|env|clean|adopt|import|export
macos-offload components
macos-offload xcodes install-profile|uninstall-profile|doctor|env|install|adopt|run|runtime-download|runtime-import
macos-offload sim runtimes|devices|recreate|reset|verify|open
```

Add `--help` to any command to see its options. It never runs the command.

The docs site has the command reference, runbooks, and troubleshooting notes.
