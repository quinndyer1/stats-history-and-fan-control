# Validation

[Build guide](BUILDING.md) · [What changed](../CHANGELOG.md) · [Architecture](ARCHITECTURE.md)

## Repeatable checks

Run `make doctor` to check common credential patterns, local-only files, documentation links, localization keys, release metadata and build inputs. This is a focused check. Review the staged diff for sensitive material as well.

Run `make test` for the complete isolated suite. It compiles selected production code with controlled clocks, AppKit views, synthetic readings and substitutes for hardware or external services. You can list or repeat smaller groups.

```sh
python3 tools/run-checks.py --list
python3 tools/run-checks.py fan-speed fan-failure early-cooling-controller
python3 tools/run-checks.py history history-controls popup-history gpu-reader
```

| Area | Examples of what the suite checks |
| --- | --- |
| Fan requests | Cancelling queued writes, helper failures, hidden fans, lease expiry and all-Automatic verification |
| Recovery | Lid and sleep transitions, fresh sensor coverage, manual restoration limits and disabled controls |
| History | Time windows, extrema, real gaps, archive migration, relaunch, missing GPU counters and memory bounds |
| AppKit | Selected button geometry and accessibility, click routing, chart gradients and blank intervals in both appearances |
| Integrations | Local render activity, thermal-pressure timing, Mail submission states and the custom updater guard |

For visual regression checks, run `make previews`. Compare `build/previews/` with the [README images](images/). Layout and font rendering can vary by macOS version. The previews use synthetic readings and never need a fan helper.

## Standalone edition · December 11, 2026

- `make app` compiled the monitoring app on Apple silicon. All 12 binaries passed the linkage checks and the complete bundle passed local signature verification. A separate AppKit probe resolved 19 images, 10 module configuration files and 41 localizations.
- The bundle contains no login item, fan helper, desktop widget extension or privileged executable declaration. The compiled Sensors code excluded the fan write and reset methods. A synthetic fan row displayed the measured RPM and opened and closed its own history.
- All 19 isolated suites passed, including the new checks for separate preferences and disabled network defaults. The full `make local` build also compiled all 15 targets.
- The application was not installed or launched. Local signing is an integrity check, not Developer ID notarization. Interactive first launch, Intel hardware, sensor availability and live behavior on another Mac remain unverified.

## Full source review · December 11, 2026

The reviewed base was **Stats 3.1.3**. The host was an Apple silicon Mac running macOS 26.6.2 with Swift 6.3.3 in Swift 5 language mode, macOS SDK 26.5 and Python 3.9.6.

| Check | Scope |
| --- | --- |
| Local and upstream helper configurations | Clean compilation of all 15 targets in each configuration. Desktop widget extension excluded. |
| Portable regression runner | 18 isolated suites before the standalone changes, including the AppKit, startup replay and GPU fixtures. |
| SMC source tests | 77 Intel-path and 91 Apple-silicon-path cases passed using a temporary assertion adapter with mocked hardware on the same Mac. |
| Localization | All 41 language files passed syntax and key checks. Fourteen new custom labels use English fallbacks until translated. |

Full Xcode was unavailable. The SMC adapter exercised the original test methods outside native XCTest. To run the native suite on a Mac with full Xcode selected, use `python3 Kit/scripts/run-smc-tests.py`. Both simulated paths run on the host Mac. A physical Intel test remains separate.

The full developer build was compiled without signing, installation or launch. The checks did not write to fans, change permissions, invoke a real keep-awake session or deliver email.

## Before deploying a full build with fan control

1. Record the source revision, upstream tag, compiler configuration and package hash. Preserve a verified matching rollback package.
2. Build from a clean checkout. Run the source checks and review the selected helper path and resource version.
3. Verify the whole signed bundle, nested code, helper, tool, launch daemon and file ownership. Check the client authorization requirements before replacing any components.
4. Once installation has been separately authorized, confirm the actual running version and loaded service. Inspect the controls in light and dark appearances, including measured RPM, target and Automatic recovery.
5. On supported hardware, check lid behavior and sleep separately. Record the Mac model and OS version. Only test Mail delivery with an approved recipient. Use simulated thermal states for critical-pressure tests.

Fan availability and reported sensor names vary by model. Historic archives cannot recover details discarded by earlier versions. A successful compile or simulated test does not establish hardware compatibility.
