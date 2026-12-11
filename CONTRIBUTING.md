# Contributing to Stats History

Use the [issue tracker](https://github.com/quinndyer1/stats-history-and-fan-control/issues) for Stats History. Reports and attachments are public. The original Stats maintainers support the original project. Share a problem upstream only when it reproduces there and you have permission to share it.

## Report a problem

Record the macOS version, Mac model or chip, Stats version and branch. Describe what you expected, what happened and the smallest sequence that reproduces it. Include the selected time window for a chart or the visible mode, target and measured RPM for a fan. Never create a high-temperature condition to reproduce a report.

Remove account details, network identifiers, home paths and notification contents from screenshots or logs. Include whether you used the monitoring app or a separate developer build.

## Submit a change

1. Start from a clean `main` branch. Use a focused branch for one fix. Follow [Updating](docs/UPDATING.md) for a new upstream release.
2. Reproduce the failure with synthetic data or mocked hardware. Add a regression check alongside the fix.
3. Run `make doctor`, `make test` `make app` and `make local`. Include the affected source paths and any untested behavior in your review.
4. Inspect `git diff --cached` before pushing. Keep credentials, live caches, local settings, signing material and generated binaries out of commits. Preserve license notices.

Keep helper authorization, request timeouts, lease expiry and Automatic recovery intact. Source changes and deployments are separate. See [Validation](docs/VALIDATION.md) before planning a hardware test.
