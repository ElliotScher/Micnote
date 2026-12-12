# Testing and coverage

> **In plain terms.** Micnote's rule is that the tests run **every line and every decision** in the source code: 100% coverage, everywhere. This page explains what that means, which code it covers and which it doesn't (and why), how each part of the project is measured, how to run the checks yourself, and the rare cases where a line may be marked as one no test can reach.
>
> **Key ideas on this page:**
> - **Coverage** counts how much of the code the tests actually run. *Line* coverage counts lines; *branch* coverage counts both sides of every decision (the "if" and the "else"); *function* coverage counts functions. Micnote requires 100% of each, in every part of the project.
> - **A gate** is the check in CI that fails a change when coverage drops below 100%, so a gap can't land unnoticed.
> - **Fault injection** makes a call that normally works (a write to flash, a crypto step, a network call) fail on purpose, so the code that handles the failure is tested too.
> - **Exclusions** are allowed only for code no test can reach (hardware the test machines don't have, a library running out of memory), each with a comment saying why.
> - **Real things where possible:** the app's tests use the real core library, the real audio player and a real (scripted) mail server; the C++ tests use real speech and language models; the firmware tests use the real file system and crypto, and a simulated Bluetooth radio.
>
> *Unfamiliar words are explained in the [glossary](glossary.md).*

## The rule

Every source file in the project is covered by a gate that requires **100% of its lines and branches** to run under test (and **100% of functions** for C and C++, where gcov reports them). The gates run in CI on every change to the code they cover:

| Part | What counts | Measured with | Gate | CI job |
|---|---|---|---|---|
| Core (C++) | `core/src`, `core/cli`, `core/include` | gcc `--coverage`, gcovr | [`gcovr.cfg`](../gcovr.cfg), two builds merged | `core.yml` › coverage |
| Firmware (C) | `firmware/app/src` | Zephyr's gcov on native_sim and BabbleSim, gcovr | [`firmware/gcovr.cfg`](../firmware/gcovr.cfg) + `tools/coverage_gate.py` | `firmware.yml` › coverage |
| App (Dart) | `app/lib` | `flutter test --branch-coverage` | `tools/coverage_gate.py` | `app.yml` › check |
| Core bindings (Dart) | `app/packages/micnote_core/lib`, `hook` | `dart test --coverage-path --branch-coverage` | `tools/coverage_gate.py` | `app.yml` › check |
| Tooling (Python) | `proto/`, `tools/` | coverage.py | [`pyproject.toml`](../pyproject.toml) | `proto.yml` › regen |

`tools/coverage_gate.py` reads an lcov report and fails on any line or branch not run, **and on any source file no test loaded**. The Dart tools, and gcovr, only report files a test touched, so without that check a file nobody tests would pass silently.

## What isn't counted, and why

- **Tests themselves**, and the programs that run them (`firmware/bsim/run.py`, `firmware/sim/e2e.py`, the fakes under `firmware/tests/common`, `core/tests`). They are what does the measuring.
- **Generated code:** `proto/gen` (checked by regenerating it in CI and diffing) and `app/packages/micnote_core/lib/src/bindings.dart` (likewise, in the "Bindings match" step).
- **Other people's code:** whisper.cpp, llama.cpp, SQLite, Zephyr, Mbed TLS, Opus and the rest, fetched at pinned versions.
- **`scripts/bootstrap*` and `scripts/doctor*`** (bash and PowerShell): they run before any tooling exists. CI checks them by running them on each operating system (`devenv.yml`), not by counting lines.
- **`app/packages/micnote_core/tool/ffigen.dart`:** a generator setting, every line of which runs each time CI regenerates the bindings. Dart can't measure it (it lives outside `lib/` and imports a development-only package).
- **The hardware design** (`hardware/`): checked by KiCad's own rule checks (`hardware.yml`).

## Exclusions

A line or branch may be excluded only when **no test can reach it**, and only with a comment on or beside the marker saying why. The reasons that qualify:

- it needs **hardware the test machines don't have** (a GPU for speech recognition; the puck's real radio, where BabbleSim can't produce the condition);
- it handles a **library failing internally** in a way valid input can't cause (libcurl or llama.cpp unable to allocate, a chat template a working model always has);
- it is a **defensive check that can't trigger** with the libraries as they are (a `.mnr` path that fits when a longer one did; LittleFS listing names in sorted order);
- it needs **more of something than a test can make** (2³² recordings in one boot);
- it depends on **timing in the Bluetooth controller** that BabbleSim doesn't produce: a parameter update refused mid-procedure, a work item running just after a disconnect, a second connection arriving in the instant before advertising stops (decided 2026-11-30: everything BabbleSim *can* reproduce gets a scenario instead);
- it is a **branch the optimizer invented**: the firmware builds with `-Os`, which folds `c >= '0' && c <= '9'` into one comparison or a choice into a conditional move, and gcov then counts a side no input can take (both real outcomes are tested).

"Hard to set up" is not a reason: that is what fault injection is for.

| Language | Markers |
|---|---|
| C, C++ | `GCOVR_EXCL_LINE`, `GCOVR_EXCL_BR_LINE` (that line's branches), `GCOVR_EXCL_START` … `GCOVR_EXCL_STOP` |
| Dart | `// coverage:ignore-line`, `// coverage:ignore-start` … `// coverage:ignore-end`, `// coverage:ignore-file` |
| Python | `exclude_also` in `pyproject.toml` (only `if __name__ == "__main__":`, which a subprocess test runs) |

## How each part is tested

### Core (C++)

GoogleTest suites under `core/tests`, built twice with gcc `--coverage`:

- **`coverage`**: the optional parts off, as the app ships.
- **`coverage-full`**: speech recognition (whisper.cpp), the local language model (llama.cpp) and HTTPS (libcurl) on. Its tests run against real models: whisper's `tiny.en` and the manifest's Qwen3.5 4B, both pinned by SHA-256 and cached in CI. (A smaller model doesn't plan reliably enough for the planning test.)

gcovr merges the two, so code inside `#if MICNOTE_HAVE_…` is counted from the build that compiles it, and its `#else` from the other. In both, whisper.cpp, llama.cpp and ggml are built optimized (`-O2`, `NDEBUG`) and without instrumentation: they aren't counted, and unoptimized they run about 100 times slower.

Failures are injected through test seams the code already has: `store::Db::FailAfter(n)` fails the database's nth call, fake transports and HTTP clients answer whatever a test needs, and HTTPS is tested against a mock server on 127.0.0.1.

### Firmware (C)

ztest suites under `firmware/tests`, run by twister on **native_sim** (the firmware as a Linux program, with the real LittleFS on simulated flash and the real PSA crypto), and the Bluetooth code end to end in **BabbleSim** (`firmware/bsim`: the puck, a host and a stranger on one simulated radio channel). The two runs are merged.

**Fault injection** (`firmware/tests/common/faults.h`): a test asks for wrapper groups in its `CMakeLists.txt`

```cmake
include(${CMAKE_CURRENT_SOURCE_DIR}/../common/faults.cmake)
micnote_faults(psa fs settings opus)
```

and the linker sends every call to those functions (PSA crypto, the file system, settings, Opus) through a wrapper. A test then arms one fault at a time:

| Call | The nth call to `fn` from now … |
|---|---|
| `mn_fault_status(fn, nth, status)` | returns `status` without doing anything |
| `mn_fault_len(fn, nth, len)` | runs, then reports `len` as its output length, key ID or byte count |
| `mn_fault_skip(fn, nth, status, len)` | does nothing, returns `status`, reports `len` (a provider claiming what Mbed TLS wouldn't) |
| `mn_fault_delay(fn, nth, ms)` | waits `ms`, then runs (a flash that stalls) |

The storage and protocol suites use **fault sweeps**: a scenario (record, recover, list, fetch, pair, …) runs once per call it makes, with that call failing: the 1st `fs_write`, then the 2nd, and so on, until it finishes without the fault firing. After each, with the fault cleared, the store must still recover and list, and a new session must still work. So every single failure is shown to leave the puck usable.

### App and core bindings (Dart)

Widget and unit tests under `app/test` and `app/packages/micnote_core/test`. Most screens run against a fake core (`FakeCore`), but these use the real thing:

- `app_start_test.dart`: the app's real `main()` opens the real core library in a temporary folder;
- `player_test.dart`: plays a WAV through the real media_kit player (libmpv must be installed: CI installs `libmpv-dev`);
- `mail_transport_test.dart`: the real SMTP and IMAP code against a scripted mail server on 127.0.0.1, over TLS with a test-only certificate (`app/test/fixtures`);
- `platform_test.dart`: secure storage, the file dialog and the sign-in browser, each through its plugin's own test double;
- `hook_test.dart` (bindings): the native build hook for every platform it supports, with CMake recorded rather than run (the real Linux build is what every other test uses).

### Tooling (Python)

`unittest` suites beside the scripts (`proto/test_*.py`, `tools/test_*.py`), standard library only, under coverage.py with branch coverage.

## Fuzzing

Coverage shows the tests run every line; *fuzzing* looks for the inputs nobody thought to write a test for. A fuzzer (here libFuzzer, with AddressSanitizer and UndefinedBehaviorSanitizer catching memory mistakes) feeds a piece of code millions of generated inputs, keeps the ones that reach new code, and stops at the first crash. Every parser of data Micnote doesn't control has a target in `core/fuzz/` (stage 7 §4.1):

| Target | What it reads | What must hold besides "no crash" |
|---|---|---|
| `fuzz_frame_decode` | bytes from the link, split across two packets | anything decoded encodes again |
| `fuzz_device_info_decode` | a puck's `DeviceInfo` | the board name stays NUL-terminated |
| `fuzz_recording_reader` | a synced `.mnr` file | a finished recording's marker count matches its trailer |
| `fuzz_ogg_writer` | a decrypted chunk's contents | every page's CRC is right, and the pages carry exactly the input's packets |
| `fuzz_action_json` | an action draft | a draft valid when final is valid as a draft; a valid draft fills only its action's fields |
| `fuzz_grammar_output` | a model's answer, or a connector definition | a model never fills a user-only field (attachments, milestone) or a field outside the schema; any definition the registry takes gets a grammar |
| `fuzz_redact` | text, with terms or names | every `[` in the result begins a real placeholder; with nothing dropped, restoring gives the text back |
| `firmware/tests/fuzz` (the puck) | a stranger's raw bytes on a fresh link, or a paired host's requests, which the harness seals correctly | everything the puck sends parses and answers a request; a stranger never gets a session |

The puck's target runs the real framing and dispatcher on 64-bit native_sim, built with clang's libFuzzer, ASan and UBSan (`ZEPHYR_TOOLCHAIN_VARIANT=host/llvm`; twister's usual `-p native_sim` run skips it). Its seeds are in `firmware/tests/fuzz/corpus/` (`make_corpus.py` there).

Each host-side target starts from the seed inputs in `core/fuzz/corpus/<target>/` (written by `core/fuzz/make_corpus.py`; run it again after changing a connector's schema), and the two that read puck data also from `proto/testvectors/`. `core/fuzz/dict/` holds dictionaries: the words of each format, which the fuzzer splices in.

In CI, `core.yml`'s weekly sanitizers job runs every target for 30 seconds, and `fuzz.yml` runs each (the puck's too) for 30 minutes every night, keeping what it found in the Actions cache for the next night. A crash fails the job and uploads the input as an artifact. **Treat it as a high-severity bug until it's triaged**: reproduce it by running the target on that file, fix it, and add the case to the unit tests (`TermsLeavePlaceholdersAlone` in `redact_test.cpp` came from `fuzz_redact` this way).

## Running it yourself

From the repo root. The tools' versions are in `tools/versions.env` (`GCOVR_VERSION`, `COVERAGE_VERSION`).

```bash
# Core: both builds, then the gate. The full build needs the two models
# (micnote-cli models list says where to get them).
cmake --preset coverage && cmake --build --preset coverage && ctest --preset coverage
cmake --preset coverage-full && cmake --build --preset coverage-full
MICNOTE_TEST_MODEL=/path/ggml-tiny.en.bin MICNOTE_TEST_LLM=/path/Qwen3.5-4B-Q4_K_M.gguf \
  ctest --preset coverage-full
gcovr build/coverage build/coverage-full

# Firmware: native_sim and BabbleSim, then the gate.
west twister -T firmware/tests -p native_sim --enable-coverage -O build/twister-cov
python3 firmware/bsim/run.py --coverage          # needs BSIM_OUT_PATH (firmware/bsim/README.md)
gcovr --config firmware/gcovr.cfg --lcov build/fw.lcov build/twister-cov build/bsim-cov
python3 tools/coverage_gate.py --root firmware/app --src src --ext .c build/fw.lcov

# The app and the bindings.
(cd app && flutter test --branch-coverage)
python3 tools/coverage_gate.py --root app --src lib app/coverage/lcov.info
(cd app/packages/micnote_core && dart test --coverage-path=coverage/lcov.info --branch-coverage)
python3 tools/coverage_gate.py --root app/packages/micnote_core --src lib --src hook \
  --exclude lib/src/bindings.dart app/packages/micnote_core/coverage/lcov.info

# Fuzzing (clang): every target for a minute, from its seeds.
CC=clang CXX=clang++ cmake --preset fuzz && cmake --build --preset fuzz
for t in build/fuzz/core/bin/fuzz_*; do n=$(basename "$t"); mkdir -p "build/found/$n"
  "$t" "build/found/$n" $(ls -d "core/fuzz/corpus/$n" 2>/dev/null) -max_total_time=60; done

# The puck's link (clang 20 or newer: 18 fails to link; 64-bit native_sim).
ZEPHYR_TOOLCHAIN_VARIANT=host/llvm west build --no-sysbuild -b native_sim/native/64 \
  firmware/tests/fuzz -d build/fw-fuzz
mkdir -p build/found/fw && build/fw-fuzz/zephyr/zephyr.exe build/found/fw firmware/tests/fuzz/corpus -max_total_time=60

# Python tooling.
coverage run -m unittest discover -s proto -p "test_*.py"
coverage run -a -m unittest discover -s tools -p "test_*.py"
coverage report
```

The gate prints each file's missed lines and branches (`lib/x.dart: lines not run: 12-14`), which is the quickest way to see what a new test has to reach.

## Status

Every gate at 100% (2026-11-30):

- [x] Python tooling (`proto/`, `tools/`)
- [x] Core (C++), both builds merged: 7,095 lines, 5,532 branches, 768 functions; the optional parts' tests run against real models
- [x] App (Dart): all 38 files, 2,337 lines, 902 branches
- [x] Core bindings (Dart): 232 lines, 83 branches, the native build hook included
- [x] Firmware (C): all 23 files, 2,041 lines, 1,003 branches, 198 functions: 259 native_sim tests (fault sweeps in storage and the protocol; `main.c` run as is, blinking and its error exits) and the BabbleSim run, whose host now also misbehaves (a second channel, bytes on the wrong transport, garbage, a flood)
