# Using Stats History

[Overview](../README.md) · [Build guide](BUILDING.md) · [Cooling curve](ARCHITECTURE.md#fan-policies)

[Build the standalone app](../README.md#get-started) to follow this guide. Pick **Default** during first launch for CPU, GPU, memory and Sensors, where supported. To change your choices, open the app again from Finder to show its settings.

## Your first chart

1. In Stats settings, enable **Sensors** and select a sensor to display in the menu bar.
2. Open the Sensors popup. Click a temperature row to expand it.
3. Pick **5m** to see recent changes or **15m** to compare two short tasks. Move the pointer over a recorded point to inspect the value. Click the sensor row again to collapse it.
4. Click a fan row to see its measured RPM. A dash means the latest reading is unavailable. A measured zero appears as 0 RPM. Fanless Macs have no fan rows. On a separate full build with controls enabled, use **… → Show speed history** instead.

The chart records observations while Stats is reading the metric. **Since boot** can only show data recorded during this boot session. A reboot starts a fresh history. Sleep, disabled modules and missing readings can leave gaps. A blank interval does not mean the value fell to zero.

Both Celsius and Fahrenheit use the same underlying Celsius history. A battery and a processor use different color scales. Red indicates the warm end of a component’s display range. macOS reports critical thermal pressure separately.

## Privacy and storage

Stats History keeps its preferences, database and chart cache on this Mac. It skips remote enrollment, the privileged helper, automatic app updates and the integration services described below. External address lookups and connectivity probes start off. If you enable them, the corresponding network service receives the request. A module may request macOS permission for optional readings such as Bluetooth battery levels or the Wi-Fi name. You can leave those modules off.

## Fan controls

**Stats History** (`make app`) displays readings only. The fan row opens a chart. If you see no **Control** button, that is expected.

> **The controls below require a separate installation.** The full source includes the original Automatic and Manual controls plus this project’s Cooler mode and recovery fixes. Running `make local` compiles the components. It does not install the [signed app and matching helper](BUILDING.md#packaging-the-full-developer-variant).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/modes-dark.png">
  <img src="images/modes-light.png" width="390" alt="Sample controls for Automatic, Cooler and Manual, shown with each selection in turn">
</picture>

*Each sample row shows a different selection for the same fan.*

Open **Sensors → Fans**. The **Control** button in the header shows or hides the mode controls. A checkmark identifies the current selection for each fan. A fanless Mac has no physical fan row.

- **Automatic** lets macOS choose fan speed. Choose this to end a fixed target.
- **Cooler** responds to fresh processor readings. Both fans can follow the same temperature while running at different speeds because their supported ranges differ.
- **Manual** exposes a target slider. The number beside the fan is its measured speed in revolutions per minute. **Target** is the requested speed. The two can differ while the fan accelerates or slows down.

Start with Automatic. Avoid leaving a fixed speed unattended. Hiding a single row in popup preferences only changes what you see. Turning **Control** off requests Automatic for the physical fans, including hidden ones.

## When the mode changes

| What you see | What to check |
| --- | --- |
| **Paused** beside Cooler | Stats is waiting for fresh readings, valid fan limits or a working helper. The choice is saved. Check that Sensors is enabled and that the helper matches this build. |
| Manual disappeared when the lid closed | Closing the lid ends fixed settings, including maximum speed. Cooler can continue while the Mac stays awake. Actual sleep suspends the controller. |
| **Voicebox** appeared | Local rendering temporarily requested Cooler. Choosing a mode yourself takes priority. |
| No controls or no **…** menu | In Stats History, click the fan row directly. In the full app, check **Control**, the matching helper and whether the fan reports an adjustable speed range. |
| The latest code is on GitHub but the interface is unchanged | Check which build is running. Updating source and compiling are separate from installing a signed app. |

## Optional integrations

Open the **Sensors** settings to review these preferences. Their defaults apply to a fresh setup. Existing preferences take precedence.

| Setting | Default | Behavior |
| --- | --- | --- |
| **Cooler during Voicebox rendering** | On | Watches local render activity. Without a compatible local producer or backend, there is no render session to follow. Disable this switch to opt out. |
| **End keep-awake during critical heat** | On | After ten continuous seconds of critical thermal pressure, the guard can end an Amphetamine session and pause its triggers so the Mac may sleep. |
| **Email me an alert** | Off | Requires a recipient and a working Mail account. An alert can include up to eight recent sensor temperatures. |

For heat alerts, use **Heat protection → Allow access…** and review the macOS Automation prompts. **Send test email** submits a real message to the configured address. Check the recipient’s inbox to confirm delivery. If an action was denied, review **System Settings → Privacy & Security → Automation**.

The renderer integration observes activity locally. The separate upstream Remote module has its own settings. Leave Remote disabled if you only want local monitoring.

[See the recovery rules and history limits](ARCHITECTURE.md) · [Troubleshoot the build](BUILDING.md#troubleshooting)
