# Build and troubleshoot

[Overview](../README.md) · [First-use guide](USAGE.md) · [Test coverage](VALIDATION.md)

## What you can run

| Goal | Command | Result |
| --- | --- | --- |
| Build the standalone monitoring app | `make app` | A local app at `build/Stats History.app` |
| Check this Mac and project | `make doctor` | Source checks and a 15-target build plan |
| See the interface without hardware | `make previews` | Four PNGs in `build/previews/` |
| Run the regression suite | `make test` | A pass summary or the first failed suite and a command to repeat it |
| Compile the full developer variant | `make local` | Frameworks, executables and build logs in `build/local/` |

Plain `make` prints help. None of these commands installs anything or contacts the running fan helper. Use `make app` for charts, menu bar readings and fan speed history. It compiles on this Mac and applies a local ad hoc signature to the app and its frameworks. Verification checks the integrity of that bundle. The app is built for the local architecture and has no Developer ID signature or notarization. Share the project link so each person can build their own copy.

The standalone app excludes the privileged helper, fan control, remote accounts, Mac login integration and desktop widgets. It never needs a second Stats installation.

## Prepare a Mac

Use a recent macOS SDK, Apple’s Command Line Tools or full Xcode, and Python 3.9 or newer. The Python scripts use the standard library. macOS 12 is the app’s deployment target. The compiler can require a newer system.

1. Open **Terminal**. Run `xcode-select -p`. If it reports no developer tools, run `xcode-select --install`, complete the Apple installer and reopen Terminal.
2. Check the available versions.

   ```sh
   xcrun swiftc --version
   xcrun --sdk macosx --show-sdk-version
   python3 --version
   ```

3. [Download the ZIP](https://github.com/quinndyer1/stats-history-and-fan-control/archive/refs/heads/main.zip), extract it with Finder, type `cd ` in Terminal including the space, drag the extracted folder into the window and press Return. To get a checkout you can update instead, use Git.

   ```sh
   cd "$HOME" && git clone --depth 1 https://github.com/quinndyer1/stats-history-and-fan-control.git stats-history && cd stats-history
   ```

4. From either folder, run the following commands. Wait for each one to finish successfully.

   ```sh
   make doctor
   make app
   open "build/Stats History.app"
   ```

5. Select a menu bar layout. **Default** includes Sensors when available. Open a temperature row to see the chart. Watch a short workload, then change from **5m** to **15m**.

## Reopen, update or remove

If you used Git, press **Shift–Command–G** in Finder, enter `~/stats-history/build` and double-click **Stats History**. After quitting you can drag the app to Applications. If you used the ZIP, the build folder is inside the extracted folder. [Updates](UPDATING.md) are manual.

To uninstall, quit Stats History and move its app to the Trash. Keep the source folder if you plan to rebuild. If you also want to erase saved history, review only these app-specific directories in Finder before removing them.

- `~/Library/Application Support/com.quinndyer.stats-history/`
- `~/Library/Caches/com.quinndyer.stats-history/`

Use **Reset settings** in the app to restore its preferences. Leave any folders for original Stats alone.

## Troubleshooting

| Symptom | Next step |
| --- | --- |
| Git says the destination already exists | For an existing installation, [update it](UPDATING.md). If the folder belongs to another project, choose a new folder or use the ZIP. |
| Git asks for a login | The repository is public. Check the URL or use the ZIP link. |
| You see a security warning | Stop and check that you built the source on your own Mac. Avoid running a copy someone sent you. |
| You can’t see menu bar items | Reopen Stats History in Finder to see settings. Enable a module and choose a widget. Check for crowded menu bar space. |
| `make` cannot find a target | Run `pwd` and `ls`. The current folder should contain `Makefile`, `Stats.xcodeproj` and `tools`. |
| SDK or compiler missing | Check `xcode-select -p`. If you have multiple Xcode installations, select one just for this shell with `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`. |
| A test fails | Run `python3 tools/run-checks.py --list`, then repeat only the named suite, for example `python3 tools/run-checks.py history-controls`. |
| A target fails to compile | Read its log, for example `build/local/Sensors.log`. Fix the first error, then run the full build again. |
| A build folder has stale files | Use a new output path, for example `STATS_BUILD_DIR="$PWD/build/retry" make local`. |
| No app appears in Applications | `make app` leaves the app in the project’s build folder. `make local` only produces compiler outputs. |

## Build options

These commands are for development. `make local` compiles 15 targets, including the separate full fan-control code, without assembling an app or installing any services. `make app` always selects the monitoring-only configuration. Run `make test` to exercise the isolated suites. Use `make previews` to generate sample images under `build/previews/`.

```sh
# Check the project and SDK without writing build outputs
python3 tools/local-build/build.py --plan

# Compile Sensors and its required framework dependencies
python3 tools/local-build/build.py Sensors

# Exercise the upstream helper path in a separate output folder
STATS_LOCAL_ADMIN_HELPER=0 STATS_BUILD_DIR="$PWD/build/standard" make local
```

The default is `STATS_LOCAL_ADMIN_HELPER=1`. `STATS_SOURCE` can point to a separate checkout. Keep a single source revision and helper configuration per build. Use a full build to validate all dependants.

## Packaging the full developer variant

For development in full Xcode, open `Stats.xcodeproj` and select the **Stats** scheme. Review signing teams, identifiers, entitlements, helper authorization and matching resources before packaging. The upstream release targets, including `make build`, assume a distribution identity and notarization credentials. They also clean output and change version information. Keep them separate from local compilation.

The local administrator-installed variant has a different trust model. The app, helper and SMC tool must have a matching signing certificate. The app and protected files must be root-controlled and protected against user modification. The helper checks the client’s audit token and certificate chain, and validates the tool it launches.

| Component | Expected location |
| --- | --- |
| App | `/Applications/Stats.app` |
| Helper | `/Library/PrivilegedHelperTools/eu.exelban.Stats.SMC.Helper` |
| SMC tool | `/Library/PrivilegedHelperTools/eu.exelban.Stats.SMC.Tool` |
| Launch daemon | Matching service plist under `/Library/LaunchDaemons/` |

Use resources from the matching release. Keep a verified rollback package for the existing installation. Return fans to Automatic before any separately authorized replacement. Deploy the signed components together, then verify the signatures, file ownership, service configuration and helper version. A mismatched bundle, copied executable or ad hoc signature does not meet these requirements.

See the [release checklist](VALIDATION.md#before-deploying-a-full-build-with-fan-control) for tests on a physical Mac.
