## 1.0.0 (unreleased)

- Add `macos-offload setup`: find the SSD, show the space each folder uses, choose optional tools, delete old caches, edit `~/.zshrc` and install, in one command.
- Remember the SSD. Commands no longer need `--root` or `MACOS_OFFLOAD_ROOT` after the first install.
- Add `tools clean` to delete the old caches of tools that now use the SSD.
- Try again when macOS keeps a disk image busy for a moment. One refusal could undo a whole restore.
- Try again when macOS 15 is busy for a moment while an image is created. One refusal ended the whole install.
- Save pending data in the images to the SSD every second, so that an unplug loses less.
- Mount the images again when the SSD returns under another name before macOS let go of the old ones.
- Move Rust, Python and Node toolchains, the pnpm store, the Android SDK and virtual devices, Playwright browsers, Hugging Face and Ollama models, Colima and JetBrains caches as disk images at their normal paths. They work from every terminal, editor and the Dock.
- Show an unplugged SSD as `OFFLINE` with exit code 69 in `mounts status` and `doctor`, and notify once when it disconnects.
- Eject the SSD from Finder or Disk Utility. The agent saves and closes the images first, or says which program is in the way.
- Restart Apple's simulator service after a runtime import and when the SSD returns, because it does not see the runtime otherwise. Wait while a simulator or a build runs.
- Let macOS prepare a runtime right after `xcodes runtime-import`, and wait for it. The first start of a simulator is then much faster. The runtimes of Xcode 27 come prepared.
- Wait up to two minutes when macOS keeps a folder on the SSD open after a simulator or a build, and say what it is doing or which simulators to shut down.
- End Apple's simulator service before `eject`, `uninstall`, `restore` or `compact --detach` closes the simulator runtimes, because it keeps them open. Not while a simulator or a build runs.
- Wait in `eject` while macOS prepares a simulator runtime on the SSD, and say so. It takes minutes after the first start and after a reconnect.
- Eject also in the first seconds after a quick unplug and replug. Folders of the old connection stopped it with "cannot be saved".
- Say which last changes may be lost also when the SSD returns within a minute after the agent started or the Mac woke up.
- Mount the images again when Ctrl-C stops an `eject`.
- Do not report another disk when macOS only takes too long to name the SSD.
- Release the runtime folder of a pulled SSD also while a simulator still runs from it on macOS 26.
- Name the programs that keep the SSD in use before `eject` stops anything.
- Let `eject` go on while Docker or OrbStack run with their data on the Mac.
- Answer `mounts status` in about 2 seconds with every component installed. It took 5 or more.
- Keep components on the Mac with `setup --except`, and remember it.
- Show a plan with sizes before data moves, progress during copies, and the free space before and after.
- Shut down simulators that macOS 26 keeps running after their disk was pulled. Their apps lost what they saved after the reconnect.
- Make the `xcrun`, `simctl` and `xcodebuild` wrappers links to the tool. They start in about 60 ms with a healthy SSD.
- Respect the DerivedData folder of Xcode and your own `TMPDIR` in the wrappers.
- Warn when the agent is turned off, old, blocked by privacy settings or not running, and after a macOS update.
- Take over installs and agents from before the rename to `macos-offload`.
- Use the SSD also when a program starts Homebrew by its full path. The agent sets the cache while the SSD is ready and takes the setting away when it goes.
- Add `mounts compact --detach`. Compact now makes an image small for a moment, which gives the space of deleted files back, and restores its size also after a crash.
- Check an image with your own files once for damage after an unplug without eject, a crash or a restart of the Mac. A damaged one stays locked and the others are mounted. Compact leaves an image alone until that check passed.
- Stop and name the attached images when the saved list `mounts.json` is lost, instead of forgetting them. The agent still saves them every second.
- Release the folders of a pulled SSD also while programs still use them, and keep trying until they are gone. They could stay in the way, even after the SSD was back.
- Release the folders of a pulled SSD also when another disk or a leftover folder is at its path.
- Say why a folder of a pulled SSD stays, and write each try to the log.
- Close images together before sleep, uninstall and compact, so that one busy image does not use up the time of the others.
- Leave new images with rebuildable data out of Time Machine.
- Download runtimes for iOS 18 and later with Apple's own command, by version or build number. Take the build of the normal runtime from Apple's public list, because some iPhones have one of their own with the same version.
- Stop a restore that would leave files of optional tools on the SSD, unless you add `--leave-on-ssd`.
- Print help for `--help` after any command and never run it.
- Start `simctl` and builds at once while the agent writes to a slow or busy disk. They could be refused after a minute.
- Keep `DYLD_*` variables for programs that start through a launcher.
- Warn instead of failing in `doctor` when no simulator runtime is installed. Say in one line when nothing is set up yet.
- Let `mounts uninstall` remove the user install without `--scope user`.
- Verify image ownership before formatting or detaching. Preserve unrelated shims and reject linked storage and lifecycle paths.
- Protect user data and existing agents during verification. Keep scratch storage when cleanup cannot be verified.
- Track the SSD by UUID, lock bare mount folders, flush images, reserve free space and recover on wake or reconnect. Report encrypted volumes that need unlocking.
- Save component profiles, preserve existing selections on upgrade and support verified migration, restore, recovery and safe eject.
- Pass through Apple tool queries and streams. Respect project build paths and explicit overrides.
- Add optional Xcode, runtime and developer tool stores, including Homebrew and npm launchers. Request backup and Spotlight exclusions only for new rebuildable tool caches.
- Check installed components in doctor, report macOS requirements and compact detached sparsebundles. Verify user mounts on a disposable APFS image in CI.
- Restore the replaced agent file when an install or repair fails, and start the agent again if it ran before. Wait for the old agent to stop before loading the new one. Forget the selection of a failed first install.
- Mount images even when a tool store or the installer directory is missing, then report the missing folder.
- Update shims and launchers after a storage root change. Run the real tools when shims outlive an uninstall and the disk is absent.
- Give cargo, uv, Go, pip, SwiftPM, Bun and Gradle launchers that use the SSD and fall back to the normal folders without it. Add `tools env` for programs that launchers cannot reach.
- Delete the old local copy after a migration even if it contains read-only folders or locked files. Report a leftover copy in `mounts status` and remove it with `mounts repair`.
- Let an interrupted migration run again. Replace its unfinished copy in the image if the local folder has all of it.
- Skip sockets and pipes in copies and list them. Remove the time limit from compaction.
- Ignore the mount agent of another home during install, uninstall and verification.
- Never eject a reconnected SSD that got the disk number of an image left behind by its unplug.
- Keep retrying a failed image attach while the SSD is connected.
- Mount and eject while macOS shows a password window for another disk image. `diskutil` answers nobody until that window is closed.
- Count Xcode, `devicectl` and `ios-deploy` as users of the watchOS, tvOS, visionOS and macOS device files too, before an eject and before sleep.
- Save the images that stay mounted every second also while `mounts compact`, an install or a restore works on another one.
- Never make macOS ask for an admin password: stop with a message when a folder to mount on is owned by another user or is on a disk that ignores ownership.
- Move folders without write permission during migration, restore and recovery. macOS 15 refused this.
- Let `xcodes` ask for input and receive Ctrl-C. Remove failed Xcode and runtime copies, or name what could not be removed.
- Warn when `xcodes` would download through the internal disk because aria2 is missing, and stop when that disk is too full.
- Hold Ctrl-C while a repair replaces the running agent. Show in `mounts status` when the agent does not run.
- Replace shims written by 0.3.3 after the tool has moved. Skip a launcher that cannot be written in a default install and say so.
- Check Xcodes.app and the managed `.zshrc` block before an uninstall or restore detaches anything.
- Protect the `testing` and `previews` device sets of simctl when their folders are managed.
- Create replacement simulators and complete requested checks before deleting the original by UDID.

## [0.3.3](https://github.com/rudironsoni/macos-offload/compare/v0.3.2...v0.3.3) (2026-07-26)


### Features

* rename the project and executable to macos-offload ([55fe767](https://github.com/rudironsoni/macos-offload/commit/55fe767743a4fa5bd5f2ee3129639ad3f3c3c9f4))


## [0.3.2](https://github.com/rudironsoni/macos-offload/compare/v0.3.1...v0.3.2) (2026-07-25)


### Bug Fixes

* enforce simulator command timeouts ([f86af09](https://github.com/rudironsoni/macos-offload/commit/f86af09625f2c068ae0f586c1dbc27249bb009a6))
* make simulator mounts self-reconciling ([97ec2c0](https://github.com/rudironsoni/macos-offload/commit/97ec2c064c52d026b7aa2713dc540c36e71c2dee))
* make subprocess output capture portable ([39191e4](https://github.com/rudironsoni/macos-offload/commit/39191e42a460bb1ad2626a196220bdf1938ae960))
* prevent subprocess pipe inheritance ([30959ac](https://github.com/rudironsoni/macos-offload/commit/30959acf6434ef776298373d4f161f523c580cac))
* route derived data through mounted apple path ([6e2c5ab](https://github.com/rudironsoni/macos-offload/commit/6e2c5ab401756d9e588b65420dddc07442e2d5d1))

## [0.3.1](https://github.com/rudironsoni/macos-offload/compare/v0.3.0...v0.3.1) (2026-07-05)


### Bug Fixes

* keep source release builds clean ([63fdb41](https://github.com/rudironsoni/macos-offload/commit/63fdb41f605da640a445058856f2e907de5f4971))

## [0.3.0](https://github.com/rudironsoni/macos-offload/compare/v0.2.0...v0.3.0) (2026-07-05)


### Features

* add xcodes compatibility profile ([b57c225](https://github.com/rudironsoni/macos-offload/commit/b57c225d54f05226cca34641605a1f1b6d608c23))


### Bug Fixes

* **cli:** show simulator command help ([878c98e](https://github.com/rudironsoni/macos-offload/commit/878c98e0f13a2c4fc1ded31d7ef3647ebba641dc))
* make mount logs readable ([c79f828](https://github.com/rudironsoni/macos-offload/commit/c79f828d572805003b2f2836a9a522f8b94a4cfb))
* verify simulator usability on external storage ([d919a15](https://github.com/rudironsoni/macos-offload/commit/d919a158adb76de68ea103b48f451db18741d608))

## [0.2.0](https://github.com/rudironsoni/macos-offload/compare/v0.1.0...v0.2.0) (2026-07-03)


### Features

* add native certification command ([61d332d](https://github.com/rudironsoni/macos-offload/commit/61d332d9b56c393e6ebdb11d3d70a6d5bac5e444))
* add native transparent storage mode ([7f6c857](https://github.com/rudironsoni/macos-offload/commit/7f6c8571423c0f09d2790df62bdb0bf8f3ac7db9))


### Bug Fixes

* harden CoreSimulator mount management ([2dde021](https://github.com/rudironsoni/macos-offload/commit/2dde021669d8fe05e48b9d98251ead0f54c74b36))
* harden native storage verification ([5ca1b2b](https://github.com/rudironsoni/macos-offload/commit/5ca1b2bf9f91727cde257227bde37008b7111443))
* make native dry-runs fail closed ([cdf44e2](https://github.com/rudironsoni/macos-offload/commit/cdf44e2347c6b7bd322d14c7414abbd9840d30cd))
* make simulator open idempotent ([bc3090c](https://github.com/rudironsoni/macos-offload/commit/bc3090c090bbe611e0f30b1019fa072cc54c92d8))
* normalize cli smoke temp paths ([e35c87e](https://github.com/rudironsoni/macos-offload/commit/e35c87e2a142ad284aa490b81708f010c86cc5b5))
* reject native wrong-backend mounts ([56f3656](https://github.com/rudironsoni/macos-offload/commit/56f365600c644fa1633a4936511d6175ad2c16c5))

## 0.1.0 (2026-07-02)


### Features

* add launchd and daemon install aliases ([71c984f](https://github.com/rudironsoni/macos-offload/commit/71c984f47fae75defa7948f3e4a26444c664a4df))
* scaffold xcode offload cli ([978cc84](https://github.com/rudironsoni/macos-offload/commit/978cc84f9a38b67cd2f97ba3441b99a85bff5e4f))


### Bug Fixes

* add launchd hooks without machine defaults ([5fffcd4](https://github.com/rudironsoni/macos-offload/commit/5fffcd40f2398b33c7de740ae2cd4ca31b4b3557))
* add strict doctor and repair checks ([b70d207](https://github.com/rudironsoni/macos-offload/commit/b70d2070093d859fd0bcfab47ab274f877f69707))
* create privileged launchd target directories ([c9f5ffd](https://github.com/rudironsoni/macos-offload/commit/c9f5ffdbc0c41d7f60d2bde66ed25a5a3eac2bed))
* scope repair and preflight system launchd ([dc8fe95](https://github.com/rudironsoni/macos-offload/commit/dc8fe9538b71b5a2baed632ad314b21663803d54))
* use project release tag for build metadata ([7b2902a](https://github.com/rudironsoni/macos-offload/commit/7b2902ad1e6a2e3f0fa9d6762fbb2214f1237d3f))
* verify release checksums from artifact directory ([c1c1f1c](https://github.com/rudironsoni/macos-offload/commit/c1c1f1c482160e3f812fd8a0cf6c77fa7a2578d9))
* write portable release checksums ([84261ae](https://github.com/rudironsoni/macos-offload/commit/84261aef35d306242dbed181883898f3a19dc4f9))

## Unreleased

- Add CI, release automation, changelog generation, and build metadata plumbing.
- Add strict doctor checks for sparsebundle readability, APFS filesystems, cache
  provenance, plist linting, and launchd last exit status.
- Add repair command to compose init, mount, launchd, and optional shim actions.
- Add repair scope and privilege preflight so non-root repair can target user
  launchd assets without partially attempting system launchd installation.
