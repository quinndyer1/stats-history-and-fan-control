# Cooling, history and integration behavior

The standalone **Stats History** app uses the [history engine](#timestamped-history) and [temperature colors](#temperature-colors). Its build flag, `STATS_HISTORY_ONLY`, excludes control of the fans, helper setup and automated cooling.

The following cooling sections describe the separate full source variant. Its interface records a fan mode. The controller checks whether fresh readings justify an override. Only the privileged helper performs the operation. Opening a chart or changing its time range never sets fan speed.

## Fan policies

**Automatic** releases the custom override to Apple’s hardware control. **Manual** requests a fixed target within the fan’s reported range. The RPM readout shows measured rotation. The Manual slider shows the requested target, so the numbers may differ while the fan settles.

**Cooler** is a temperature-driven override. It uses the hottest fresh physical CPU/GPU temperature available to the controller. Both fans can follow the same temperature input while retaining independent selection, curve state and hardware limits.

The controller interpolates between the following values.

| Temperature | Fraction of the fan’s supported range |
| --- | ---: |
| 45°C | 0% |
| 55°C | 35% |
| 65°C | 65% |
| 75°C | 100% |

The fraction is applied as `minimum RPM + fraction × (maximum RPM − minimum RPM)`. Zero percent means the fan’s minimum supported target, which can be above zero RPM. The curve engages at 45°C and releases its override at 40°C or below. This hysteresis avoids repeatedly switching around one boundary.

Rising temperatures below 70°C pass through a four-second filter. Readings at 70°C or above bypass that filter. Output can rise to the requested fraction immediately and decreases by at most two percentage points of the supported range per second. The curve describes a control preference. Thermal protection remains with macOS.

### Failure and recovery

The saved Cooler choice is separate from the current hardware mode. A missing essential sensor group, invalid fan range, delayed observation or unavailable helper pauses the curve and requests Apple Automatic. The interface can show **Paused** while retaining Cooler. Recovery requires fresh valid data and an acknowledged release of the earlier override before another forced target is submitted.

Helper requests are bounded and stale completions cannot replace a newer user policy. The helper’s lease watchdog remains an independent backstop if the app stops renewing a curve. Quitting requests Automatic. A retained Cooler choice can restart from fresh observations on the next launch.

Disabling fan control explicitly cancels queued changes and asks the controller to release overrides for visible and hidden fans. Before a global reset on Apple silicon, the helper checks for active leases and verifies the modes of all physical fans. Unreadable modes keep the check pending. An intentional Manual setting on a different fan blocks a global reset.

A lid closure ends fixed Manual/Off/Maximum policies. It does not discard Cooler merely because the lid is closed. The curve can run only while the process is awake and sampling. Actual sleep suspends it. Reopening the display does not replay an old fixed target.

[`coolerController.swift`](../Modules/Sensors/coolerController.swift) owns the curve, recovery and lid policy. [`main.swift`](../Modules/Sensors/main.swift) wires the Sensors lifecycle. The interface is in [`popup.swift`](../Modules/Sensors/popup.swift), with client transport in [`helpers.swift`](../Kit/helpers.swift) and privileged operations in [`SMC`](../SMC/).

## Temporary rendering policy

The optional Voicebox monitor observes local render activity. It does not receive the narration text or audio. Activity can come from short-lived render leases and the recognized local Voicebox backend. The monitor reuses the controller’s tick. A filesystem notification and bounded backend requests avoid a separate idle polling service.

A render interval can temporarily select Cooler for eligible fans. It records the previous policy together with ownership information. An explicit mode selection made during rendering wins over that temporary policy. Synced speed adjustments skip fans currently in Cooler, including temporary Cooler. Completion restores an eligible previous policy only when its ownership, fan range, lid state and thermal state still permit it. An interrupted render, lost backend or unsafe restoration requests Automatic.

The monitor looks for local render leases or an active Voicebox backend on the loopback interface. It restores a fixed target only when the saved speed still matches an explicit selection and the fan’s current limits. It never infers a target from a measured RPM of zero.

See [the local render monitor](../Modules/Sensors/voiceboxCooling.swift).

## Thermal guard and delivery

The optional thermal guard listens to macOS thermal-pressure changes and checks for a continuously observed **critical** state for ten seconds. It can end Amphetamine’s keep-awake session and pause its triggers so normal sleep is permitted. It can also create a local notification and, when explicitly configured, submit an alert through Mail with up to eight of the hottest recently observed hardware temperatures. A reading is recent for three Sensors update intervals or 15 seconds, whichever is longer.

The guard does not implement a custom shutdown threshold, replace macOS thermal protection or keep a curve running through sleep. A latched episode prevents repeated alerts. Rearming requires two minutes in nominal or fair thermal pressure. A sampling interruption resets the dwell rather than treating suspended time as continuous evidence.

The recipient is a local preference. Automation access to Amphetamine and Mail, notification permission and a working Mail account are separate prerequisites. “Accepted by Mail” confirms submission. Check the recipient’s inbox separately. Interrupted or uncertain submissions are not blindly resent.

See [`thermalGuard.swift`](../Modules/Sensors/thermalGuard.swift) and [`settings.swift`](../Modules/Sensors/settings.swift).

## Timestamped history

Each series retains acquisition timestamps and continuity identifiers. A real missing-reading interval changes the continuity identifier. First/last/minimum/maximum compaction preserves that identifier so a gap cannot turn all observations in a broad bucket into disconnected dots.

CPU, RAM, GPU and Network popups can display cached values during startup. Only live callbacks add points. GPU memory and usage have distinct keys for each reported device.

The chart uses three levels of detail.

| Tier | Bound | Purpose |
| --- | --- | --- |
| Raw observations | At most 7,200 per series | Recent detail and the current sensor baseline |
| Rolling detail | At most 721 two-minute buckets per series | Useful six-hour and 24-hour views after long uptime |
| All-boot archive | At most 512 adaptive buckets per series | Bounded longer history since the Mac restarted |

Queries prioritize raw data, then use the finer archive for each remaining span and retain observed extrema when reducing to the display width. Connected history uses monotone cubic interpolation to bound the curve between adjacent plotted points and leave missing periods blank. Fan graphs lightly average an interior plotted point with its immediate neighbors when both RPM differences are within 150 RPM. The history and tooltip values use the original readings.

Older cache formats did not retain exact gap positions. Their uncertain observations remain narrow value columns. A newer renderer cannot recover the samples or continuity metadata an older archive discarded.

The store has a 256-series cap and a 64 MiB decoded checkpoint bound. Checkpoints use the existing one-minute utility queue schedule and normal-quit flush. Encoding reuses each series’ JSON rather than encoding the whole cache twice. If the persistence allowance is exhausted, a checkpoint copy of the rolling tier is compacted. Live raw data, the all-boot archive and fan decisions are unchanged. History belongs to the current boot session and is not a permanent database of the computer’s activity.

See [`Charts.swift`](../Kit/plugins/Charts.swift).

## Temperature colors

Color uses canonical Celsius values even when the interface displays Fahrenheit. Each type of sensor uses a fixed display range.

| Component | Blue-to-red display range |
| --- | --- |
| CPU/GPU | 30–90°C |
| Battery | 20–45°C |
| Storage | 25–70°C |
| Ambient | 15–40°C |
| Other internal components | 25–75°C |

These ranges make the same value keep the same historical meaning across chart windows. The current readout can adjust its shade slightly using a recent per-sensor baseline. That adjustment cannot change the absolute Cool/Warm/Hot band. The baseline uses time-weighted uninterrupted raw observations, after enough recorded coverage, to avoid bias from archived extrema.

Linear temperature charts default to a 15°C floor for battery and ambient sensors and a 20°C floor for other components. They expand downward as needed and show at least a 10°C span. The plotted temperatures and the gradient use the same Celsius-to-height transform for the line and fill. Temperature gradients are drawn only for visible graphs, with no additional sensor reads. Non-temperature charts retain their existing single-color setting.
