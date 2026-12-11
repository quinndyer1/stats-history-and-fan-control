# Stats History & Fan Control changes

## 1.0 beta 2 · December 11, 2026

### Monitoring and charts

- Preserve gaps when a network reader starts, reconnects, changes interface or reports a counter reset. A measured idle interval still records zero.
- Clear a frozen chart and its old labels when switching devices.
- Show a dash for missing or stale fan readings in the monitoring app’s sensor rows. A measured zero still displays as 0 RPM. Validate reported fan counts and modes.

### Full controller only

- Skip laptop lid checks on recognized desktop Macs. This change applies to the full controller’s recovery logic.

## First public edition

- Build a standalone menu bar monitor from source with `make app`. No earlier installation, helper or remote account is required.
- Start with a layout showing CPU, GPU, memory and Sensors on supported Macs. Expand a fan row directly to see its recorded speed.
- Keep settings and recording files in a separate domain. External address and connectivity checks start off.
- Skip vendor update downloads, remote enrollment, login management and automated fan control in the monitoring app. The developer sources and isolated tests for cooling remain available below.

## December 11, 2026 · Stats 3.1.3 base

This source update brings in the [3.1.3 release](https://github.com/exelban/stats/releases/tag/v3.1.3), including redesigned popups, fixes for clipped sensor readings and overlapping disk reads, and a fix for Remote connecting when its features are disabled.

### Fan controls in the full developer variant

- Turning off fan control requests Automatic for hidden and visible fans. A missing helper alone keeps a saved Cooler selection.
- A global reset checks for active leases and verifies physical fan modes. The helper retries when it cannot confirm a safe reset.
- Temporary rendering restores a fixed speed only if the saved target still matches the current policy and fan limits. It no longer infers an off setting from a zero reading.
- Invalid RPM and fan limits no longer cause numeric conversion failures in fan labels.

### Charts and readings

- The time picker receives clicks again. Short windows prefer finer history after a relaunch and skip unrelated archive buckets.
- GPU usage and memory have separate histories for each reported device. Missing counters and disconnected devices no longer repeat the previous reading.
- Reopening Stats shows cached CPU, RAM, GPU and Network values without inserting new samples for them.

### Setup

- Plain `make` prints help. `make doctor`, `make previews`, `make test` and `make local` separate setup checks, previews, tests and compilation.
- Localization checks run offline. Fourteen custom labels now have English fallback strings in all 41 language files.
- Named builds include required frameworks. Test failures identify the command for a focused rerun.
- The [first-use guide](docs/USAGE.md) covers chart gaps, fan modes, helper availability and optional integrations.

See [validation](docs/VALIDATION.md) for the test environment and outstanding hardware checks.
