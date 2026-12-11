# Stats History & Fan Control

See what your Mac was doing when it got hot, slowed down or spun up its fans. **Stats History** puts live readings in the menu bar and lets you compare temperature, fan speed and GPU activity from the last five minutes back to the last restart.

This project builds on [Stats](https://github.com/exelban/stats). The **standalone app** records fan speed and leaves control to macOS. The **full source** adds [Cooler mode and fan control fixes](#fan-monitoring-and-control) for a separately signed installation.

**[Get started](#get-started)** · [Fan monitoring and control](#fan-monitoring-and-control) · [First chart](docs/USAGE.md#your-first-chart) · [Troubleshooting](docs/BUILDING.md#troubleshooting) · [What changed](CHANGELOG.md)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/temperature-dark.png">
    <img src="docs/images/temperature-light.png" width="528" alt="Fifteen minutes of temperature readings with two peaks and a gap near 13:52">
  </picture>
  <br>
  <em>Sample data in the app’s chart view. The gap near 13:52 marks a pause in readings.</em>
</p>

## Get started

You can start on a Mac with **no previous Stats installation**. This edition builds on your Mac from source. It has no prebuilt installer, subscription or GitHub sign-in. The app is called **Stats History** in Finder.

1. Open **Terminal** using Spotlight. Run the following command to install Apple’s Command Line Tools. If they’re already installed, continue to step 2. Otherwise, let the installer finish first.

   ```sh
   xcode-select --install
   ```

2. Copy this line into Terminal and press Return. It downloads the project to a new folder in your home directory and builds the app. The first build can take several minutes.

   ```sh
   cd "$HOME" && git clone --depth 1 https://github.com/quinndyer1/stats-history-and-fan-control.git stats-history && cd stats-history && make app
   ```

3. When Terminal says **Built and verified**, open the app.

   ```sh
   open "$HOME/stats-history/build/Stats History.app"
   ```

4. Click **Next**, keep **Default** and click **Finish**. Look at the top right of your screen for the menu bar readings. To open the app again, double-click **Stats History** in the `stats-history/build` folder. You can also drag it to Applications after quitting.

Tested with Apple silicon and recent Apple Command Line Tools. You’ll need Python 3.9 or newer and a recent macOS SDK. For a [ZIP download](https://github.com/quinndyer1/stats-history-and-fan-control/archive/refs/heads/main.zip), older developer tools or an existing checkout, see the [build guide](docs/BUILDING.md). Prefer a prebuilt app? [Standard Stats](https://github.com/exelban/stats/releases/latest) is a separate download without these customizations.

## Try it in two minutes

- **Find a spike.** Open a CPU, GPU or memory chart. Select **5m** and move your pointer along the line to inspect individual readings.
- **Compare heat and airflow.** In **Sensors**, click a temperature row. On a Mac with a fan, click the fan row to see measured RPM. Choose **15m** on both charts and compare the peaks.
- **Look back further.** Select **6h**, **24h** or **Since boot**. Recording starts when a module collects data. Sleep and missing readings leave blank spaces. Each GPU keeps its own history.

## What’s included?

| Feature | Stats History from `make app` |
| --- | --- |
| Menu bar monitors and historical charts | Included. Available readings vary by Mac. |
| Temperature colors and fan speed history | Included when the hardware reports those readings. |
| Settings and history | Saved locally, separately from standard Stats. |
| Fan speed changes, privileged helper and automated cooling | Excluded. macOS manages the fans. |
| Remote accounts, desktop widget extension and automatic app updates | Excluded. [Update manually](docs/UPDATING.md). |

## Fan monitoring and control

**Stats History** (`make app`) shows how fast your fans spin. Click a fan in **Sensors** to compare measured RPM with a temperature chart. macOS chooses the speed. There is no Control switch in this app.

**What changed from [Stats 3.1.3](https://github.com/exelban/stats/blob/v3.1.3/README.md#fan-control)?** The original project still includes Automatic and Manual controls and describes fan control as a legacy feature. The full version in this repository adds the following features.

- **Cooler** adjusts each fan within its own speed range using fresh CPU and GPU temperatures.
- **Recovery** requests Automatic if Cooler loses valid readings. The helper also checks for expired Cooler requests if the app stops responding.
- **Turning Control off** cancels pending changes and requests Automatic for hidden fans too.

[See the controls](docs/USAGE.md#fan-controls) · [How Cooler works](docs/ARCHITECTURE.md#fan-policies) · [Review the tests](docs/VALIDATION.md#repeatable-checks)

**For developers** — `make local` compiles the full source. Running the controls requires compatible hardware, a separately signed app and a matching privileged helper. See the [packaging requirements](docs/BUILDING.md#packaging-the-full-developer-variant).

## Project guide

[Usage and privacy](docs/USAGE.md) · [Build and uninstall](docs/BUILDING.md) · [How history works](docs/ARCHITECTURE.md#timestamped-history) · [Test results](docs/VALIDATION.md) · [Report a bug](https://github.com/quinndyer1/stats-history-and-fan-control/issues/new/choose) · [Contribute](CONTRIBUTING.md)

Based on [Stats v3.1.3](https://github.com/exelban/stats/releases/tag/v3.1.3) by [Serhiy Mytrovtsiy](https://github.com/exelban). This is an independent project. See [upstream credits](docs/UPSTREAM.md), the [MIT license](LICENSE), and the bundled [LevelDB](Kit/lldb/LICENSE.txt) and [Snappy](Kit/lldb/Snappy-LICENSE.txt) notices.
