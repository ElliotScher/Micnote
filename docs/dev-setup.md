# Development setup

> **In plain terms.** This page is for anyone who wants to build Micnote from its source code. It explains how to install the tools by hand if the automatic install script can't be used, how to set up a code editor, and how to fix common problems.
>
> If you've never built software before, start with the README's [Before you start](../README.md#before-you-start-the-basics) section: it explains what a terminal and git are and how to download the project. Then the quickest route is the **bootstrap** script (it installs everything, asking first) and the **doctor** script (it checks everything and says what's missing). The rest of this page is the manual version of what those scripts do.
>
> **Key ideas on this page:**
> - **Four toolchains** (sets of programs that build software): a C++ compiler for the core, Nordic's kit (NCS) for the puck's firmware, Flutter for the app, and optional extras for Android and circuit-board design.
> - **Versions are pinned** in one file, `tools/versions.env`, so every developer and every automatic test uses the same tools.
> - **"On `PATH`"** means a program can be run by typing its name in a terminal; the scripts tell you which lines to add so new tools are found.
> - **Device access:** on Linux, talking to USB development boards needs a small permission file (a *udev rule*); the scripts install it.
>
> *Unfamiliar words are explained in the [glossary](glossary.md).*

Micnote needs four toolchains: a C++23 compiler for the core, the nRF Connect SDK (NCS) for the firmware, Flutter for the app, and optionally Android and KiCad. Every version is pinned in [`tools/versions.env`](../tools/versions.env); this page doesn't repeat the numbers, so they can't drift.

## Quick start

| OS | Command |
|---|---|
| Ubuntu 24.04+, Debian 13+, Fedora, Arch | `scripts/bootstrap.sh` |
| macOS (needs [Homebrew](https://brew.sh)) | `scripts/bootstrap.sh` |
| Windows 10/11 | `powershell -ExecutionPolicy Bypass -File scripts\bootstrap.ps1` |

Bootstrap prints what it's going to install and asks before doing anything. Steps that are already satisfied are skipped, so it's safe to re-run after a pin changes. It ends by running doctor.

| bootstrap.sh | bootstrap.ps1 | Effect |
|---|---|---|
| `--yes` | `-Yes` | Don't ask |
| `--dry-run` | `-DryRun` | Print the plan and exit |
| `--no-firmware` | `-NoFirmware` | Skip nrfutil, the NCS toolchain, J-Link and device access |
| `--android` | `-Android` | Add a JDK and the Android SDK, NDK and build tools |
| `--hardware` | `-Hardware` | Add KiCad and FreeCAD |

Bootstrap never edits your shell profile. On Linux and macOS it prints the lines to add at the end (Flutter and nrfutil on `PATH`, and `CXX` if your default compiler is too old). On Windows it asks before changing your user `PATH`.

### Checking a setup: doctor

```sh
scripts/doctor.sh                 # Linux, macOS
scripts/doctor.sh --no-firmware   # core/app work only
```
```powershell
powershell -ExecutionPolicy Bypass -File scripts\doctor.ps1 [-NoFirmware]
```

Doctor prints each tool's required and found versions and exits non-zero if something required is missing or too old. It installs nothing. Run it whenever a build fails in a way that looks like a toolchain problem.

## Manual setup

Use this on systems bootstrap doesn't support (NixOS, other distros, older releases), or if you'd rather install things yourself. Doctor tells you when you're done.

### C++ compiler

The core is C++23 and uses `<expected>` and `<print>`. Any of these works:

| Compiler | Notes |
|---|---|
| GCC ≥ 14 | Ubuntu 24.04's default `g++` is 13: install `g++-14` and `export CXX=g++-14` |
| Clang ≥ 19 with libstdc++ 14 | Clang 18 can't use libstdc++'s `std::expected` |
| Clang ≥ 18 with libc++ 18 | Needs `-stdlib=libc++` |
| MSVC (VS 2022 17.10 or later) | Install VS Build Tools with the "Desktop development with C++" workload |
| Apple clang | Needs a recent Xcode; CI tests the version on `macos-latest` (Apple clang 21) |

CMake picks `$CXX`, else `c++`, `g++`, `clang++`; doctor checks the same compiler CMake would use. You also need CMake, Ninja, `pkg-config`, the D-Bus development headers (Linux, for BLE), the libsecret development files on Linux (`libsecret-1-dev` / `libsecret-devel`: `micnote-cli` keeps its keys in the OS keychain; configure with `-DMICNOTE_KEYCHAIN=OFF` to build it without, keeping keys in files) and, optionally, the Vulkan headers and loader, `glslc` and SPIRV-Headers for GPU builds of whisper.cpp, and libcurl's development files (`libcurl4-openssl-dev` / `libcurl-devel`; macOS has it) for `-DMICNOTE_HTTPS=ON`, which lets `micnote-cli cloud draft` reach Claude. The `asr` preset uses the graphics chip if it finds what it needs (it prints `speech recognition backend: ...` when configuring); `-DMICNOTE_ASR_GPU=off` forces the CPU.

**Where `micnote-cli` keeps its keys:** in the OS keychain (Keychain Access on macOS, Credential Manager on Windows, GNOME Keyring or KWallet on Linux), under `micnote-cli`. The first time it finds one, it moves any key files from `~/.config/micnote/` into it and says so. On a Linux machine with no keychain running (a server, CI) it keeps them as files there and warns on every command. `--key FILE` always uses files.

### Firmware

Firmware builds use Nordic's NCS toolchain bundle, which contains the Zephyr SDK, `west`, `dtc` and the matching Python packages:

1. Download `nrfutil` for your OS from [Nordic](https://www.nordicsemi.com/Products/Development-tools/nRF-Util) and put it on `PATH`.
2. `nrfutil install toolchain-manager device`
3. `nrfutil toolchain-manager install --ncs-version <NCS_VERSION>`
4. Build inside the toolchain environment: `nrfutil toolchain-manager launch --ncs-version <NCS_VERSION> --shell` (on Windows, `--shell` isn't supported: use `… launch --ncs-version <NCS_VERSION> -- powershell`).

If `toolchain-manager` has no build for your platform, install the Zephyr SDK version from `versions.env` yourself, set `ZEPHYR_SDK_INSTALL_DIR`, and `pip install west` into a Python ≥ `PYTHON_MIN` virtualenv. Doctor checks the SDK version instead of the toolchain bundle when `ZEPHYR_SDK_INSTALL_DIR` is set.

**Building and testing**, from the repo root:

```sh
west init -l firmware && west update   # once: fetches NCS into external/ (several GB)
west build -b nrf5340dk/nrf5340/cpuapp firmware/app -d build/fw-dk
west build -b thingy53/nrf5340/cpuapp firmware/app -d build/fw-thingy53
west build -b nrf5340dk/nrf5340/cpuapp firmware/app -d build/fw-dk-release -- -DEXTRA_CONF_FILE=release.conf
west twister -T firmware/tests -p native_sim   # unit tests, run as a Linux process
```

Every part of the project is held to 100% test coverage; [Testing and coverage](testing.md) has the commands to check each one.

Add `-p` to a `west build` to start from a clean build directory. Each build writes `build/<dir>/app/compile_commands.json` for editors.

**Flashing and USB access:**
- **SEGGER J-Link:** SEGGER's licence forbids redistribution, so download it from [segger.com](https://www.segger.com/downloads/jlink/). [pyOCD](https://pyocd.io/) is an open-source alternative for CMSIS-DAP probes.
- **Linux udev rules:** install Nordic's [nrf-udev](https://github.com/NordicSemiconductor/nrf-udev) rules (`71-nrf.rules` in `/etc/udev/rules.d/`), then `sudo udevadm control --reload`.
- **Linux serial group:** `sudo usermod -aG dialout $USER` (`uucp` on Arch), then log out and back in.

### Flutter

Clone the pinned release and put its `bin/` on `PATH`:

```sh
git clone --depth 1 --branch <FLUTTER_VERSION> https://github.com/flutter/flutter.git ~/.local/share/flutter
```

The Linux desktop build also needs clang, GTK 3, libsecret and liblzma development packages, and libmpv to play recordings (it isn't needed to build, but the app's tests play audio through it; on NixOS the app finds it in your profile). iOS and macOS builds need Xcode and CocoaPods.

**Running and testing the app**, from `app/`:

```sh
flutter run -d linux                         # or macos, windows, an Android device
flutter test --branch-coverage               # widget tests; coverage in coverage/lcov.info
(cd packages/micnote_core && dart test)      # the bindings on their own
(cd packages/micnote_core && dart run tool/ffigen.dart)   # after changing core/include/micnote.h
```

**Connecting Gmail and Outlook** needs the project's OAuth client IDs, given when building (`flutter run` takes the same flags). Without them the app builds and runs, and Settings says those providers aren't set up; IMAP/SMTP accounts need nothing:

```sh
flutter run -d linux \
  --dart-define=MICNOTE_GOOGLE_CLIENT_ID=<id> \
  --dart-define=MICNOTE_GOOGLE_CLIENT_SECRET=<secret> \
  --dart-define=MICNOTE_MICROSOFT_CLIENT_ID=<id>
```

The same Google and Microsoft sign-in is used for **calendar and tasks** (stage 4 PR 6), so each registration has to allow those too:

- **Google Cloud console:** turn on the Gmail, People, Google Calendar and Google Tasks APIs, and list these scopes on the consent screen: `gmail.send`, `contacts.readonly`, `calendar.events`, `calendar.freebusy` and `tasks`.
- **Microsoft Entra (app registration › API permissions):** the delegated Graph permissions `Mail.Send`, `Contacts.Read`, `Calendars.ReadWrite` and `Tasks.ReadWrite`, with `openid`, `email` and `offline_access`.

An account connected before calendar and tasks were added can't use them until it's connected again: Settings › Email accounts shows **Reconnect** beside it.

**Connecting GitHub** needs the project's GitHub OAuth app, with **Enable Device Flow** ticked in its settings (github.com › Settings › Developer settings › OAuth Apps). Only its client ID is given; the device flow needs no secret, and the app's callback URL is never used:

```sh
flutter run -d linux --dart-define=MICNOTE_GITHUB_CLIENT_ID=<id>
```

Google's "secret" for a desktop client isn't confidential (Google says so; PKCE protects the sign-in), but keep it out of the repository anyway. Tests never use real IDs or reach a real service.

Every build runs `packages/micnote_core/hook/build.dart`, which builds `core/` with CMake for the target, so `cmake` and `ninja` must be on `PATH` (Windows gets both from Visual Studio). On Linux the hook compiles with the `clang` Flutter finds on `PATH`, which must handle C++23 (`CLANG_MIN`, with libstdc++ 14).

### Android (optional)

Install a JDK (`JAVA_VERSION`; Fedora 44 no longer packages it, so use Adoptium's Temurin repo: `dnf install adoptium-temurin-java-repository`, then `dnf install --enablerepo=adoptium-temurin-java-repository temurin-21-jdk`), then Google's command-line tools into `~/Android/Sdk/cmdline-tools/latest` (`~/Library/Android/sdk` on macOS, `%LOCALAPPDATA%\Android\Sdk` on Windows), set `ANDROID_HOME`, and run:

```sh
android --no-metrics --sdk="$ANDROID_HOME" sdk install "platform-tools" "platforms;android-<ANDROID_PLATFORM>" \
  "build-tools;<ANDROID_BUILD_TOOLS>" "ndk;<ANDROID_NDK_VERSION>" "cmake;<ANDROID_CMAKE>"
```

`android` is Google's new Android CLI in `cmdline-tools/latest/bin/`; `sdkmanager` is deprecated and now just calls it. The CLI collects usage data unless you pass `--no-metrics`, which `sdkmanager` can't pass on.

### Hardware (optional)

KiCad ≥ `KICAD_MIN` and FreeCAD. Ubuntu's own KiCad is older: use the KiCad project's PPA (`ppa:kicad/kicad-10.0-releases`). Ubuntu 24.04 and Fedora 44 have no FreeCAD package; use the official [AppImage](https://github.com/FreeCAD/FreeCAD/releases) (`FREECAD_VERSION`), which needs FUSE 2 (`libfuse2t64` / `fuse-libs`).

The puck project is in `hardware/puck/`. The checks CI runs, from that directory:

```sh
kicad-cli sch erc --exit-code-violations puck.kicad_sch
kicad-cli pcb drc --exit-code-violations puck.kicad_pcb
```

## Editor setup

**VS Code** extensions:
- nRF Connect for VS Code Extension Pack (`nordic-semiconductor.nrf-connect-extension-pack`): firmware builds, flashing and debugging.
- clangd (`llvm-vs-code-extensions.vscode-clangd`): C/C++. CMake writes `compile_commands.json` when `CMAKE_EXPORT_COMPILE_COMMANDS=1`.
- CMake Tools (`ms-vscode.cmake-tools`) for the core's presets.
- Flutter (`Dart-Code.flutter`).

**CLion** opens `core/` as a CMake project. Set the toolchain's C++ compiler to the one doctor reports.

### Formatting

All C and C++ is formatted by clang-format 16 or newer, and CI fails on any difference. `.clang-format` at the root covers `core/`; `firmware/.clang-format` adds Zephyr style on top (4-space indents, braces on every `if`, function braces on their own line). To fix everything at once:

```sh
git ls-files 'core/*.c' 'core/*.cpp' 'core/*.h' 'core/*.hpp' 'firmware/*.c' 'firmware/*.h' | xargs clang-format -i
```

To format on save:
- **VS Code:** clangd formats with the nearest `.clang-format`. Turn on `editor.formatOnSave`.
- **CLion:** Settings → Editor → Code Style → enable ClangFormat, then Settings → Tools → Actions on Save → Reformat code.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Doctor: `C++23 probe … fails`, with `export CXX=…` in the note | Your default compiler is too old but a newer one is installed. Add that `export` to your shell profile |
| Doctor: `C++23 probe … won't run`, `GLIBCXX_… not found` | Something put an older libstdc++ on `LD_LIBRARY_PATH` (some IDE launchers do). Unset it in the shell you build from |
| Doctor: `flutter … same minor, different patch` | Usually harmless. Re-run bootstrap to move to the pinned patch |
| `.ps1 cannot be loaded because running scripts is disabled` | Run it with `powershell -ExecutionPolicy Bypass -File …` as shown above |
| Windows: `python` opens the Microsoft Store | That's the Store alias. Install Python with bootstrap, or turn the alias off under Settings → Apps → Advanced app settings → App execution aliases |
| Flashing fails with a permissions error on Linux | Missing udev rules or serial group (see Firmware above). Log out and back in after changing groups |
| `nrfutil toolchain-manager install` is slow | It downloads several GB once per NCS version |
| `west twister -p native_sim`: `_FORTIFY_SOURCE requires compiling with optimization` | Your compiler forces `_FORTIFY_SOURCE` even at `-O0`, and the native_sim runner builds at `-O0` with `-Werror`. Nix's cc-wrapper does this; the NixHub shell turns it off with `hardeningDisable`. Elsewhere, remove `-D_FORTIFY_SOURCE` from `CFLAGS` |
| App: `Failed to load dynamic library 'libmicnote.so'` on Linux | The Flutter engine library finds bundled libraries through its RUNPATH `$ORIGIN`. nixpkgs' Flutter replaces it with store paths; the NixHub shell ships an SDK with `$ORIGIN` added back. Check with `readelf -d build/linux/x64/release/bundle/lib/libflutter_linux_gtk.so \| grep RUNPATH` |
| Android build: Gradle tries to install an NDK and fails | The app pins the NDK, platform and build-tools from `versions.env`; install exactly those (bootstrap does). A read-only SDK, such as Nix's, can't download a missing one |
