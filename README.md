# LinkPulse 1.2.7 · Wi-Fi and USB failover for macOS

This fork of [LinkPulse](https://github.com/KaKyHaC/linkpulse) monitors a primary Wi-Fi network. It tries backups in order when download or upload speed stays below the threshold for the selected number of tests. The list can contain any combination of saved Wi-Fi networks, nearby iPhone hotspots and network devices. Two networks sharing one internet provider cannot protect against the same upstream outage.

| Active connection | No usable backup | Settings |
|---|---|---|
| ![Current Wi-Fi and speed](docs/screenshots/dashboard-ru.png) | ![Warning on the dashboard](docs/screenshots/warning-ru.png) | ![Primary, backup and speed limits](docs/screenshots/settings-ru.png) |

These previews use simulated measurements. See the [English dashboard](docs/screenshots/dashboard.png), [English settings](docs/screenshots/settings.png), [USB readiness](docs/screenshots/usb-ru.png) and [charts](docs/screenshots/history-ru.png).

## Set up the Mac

1. Run `./scripts/test.sh`, then `./scripts/build.sh` with the macOS command line tools. Copy `build/LinkPulse.app` to Applications. This local build is ad-hoc signed. Launch LinkPulse from Applications. It lives in the menu bar and opens Settings on first launch.
2. In **Primary Wi-Fi**, choose a saved network, type its exact name or click **Use current Wi-Fi** while connected to it. Allow Location access so macOS can identify the network. A fresh install has no preset primary name. Keep **Prefer primary Wi-Fi** under Advanced.
3. Under **Backups**, click **+** to add a device or choose **Wi-Fi network…** and select or type a saved name. Names are matched exactly, including case and spaces. The primary network cannot also be a backup. Use the arrows to put the preferred backup first. Remove entries with the minus button. An empty list turns off backup selection for the named primary. Upgrading keeps your choices.
4. In **Switch on low speed**, adjust the lower and return limits in Mbps. Click **Apply** after editing. Set a lower limit to zero to ignore that direction.
5. Set the intervals and number of failed checks in **Checks & switching**. Changes are saved automatically.
6. Turn on **Automatic switching** on the dashboard. Turn it off for monitoring only. This choice survives a restart. **More → Lock connection** also blocks manual switches. Settings are available in English and Russian.

An orange triangle marks an unavailable backup. The menu bar shows the current connection name alongside the warning when space permits. Red indicates an outage. Open the dashboard for the reason. A visible Wi-Fi name only confirms radio coverage. A failed association or internet check stays flagged until a verified join or a configuration change. LinkPulse sends one reminder per incident if the primary connection fails and no backup works.

### Checks & switching

| Setting | Default | Options |
|---|---|---|
| Check connection | 5 s | 3, 5, 10 or 15 s |
| Test speed | 30 s | 15 or 30 s, 1, 2 or 5 min, or manual only |
| Switch to backup | 2 failures | 1–5 consecutive failed checks of the same kind |
| Pause between switches | 45 s | 15, 30 or 45 s, 1, 2, 5 or 10 min |
| Recheck primary Wi-Fi while on backup Wi-Fi | 5 min | 1–60 min |

Health checks, missing routes and low transfer measurements are counted separately. A healthy sample interrupts its own failure streak. Confirmations run sooner than routine checks. A low transfer on the primary becomes eligible for confirmation after 10 seconds, on the next health cycle. Transfers can take longer and scheduled tests respect traffic limits. When leaving after one bad check, LinkPulse checks the other devices on every cycle to avoid using stale results.

The pause applies to normal automatic changes, including returns, and retries of a failed destination. A different working backup can still be tried immediately. An outage uses a 15-second guard. Manual actions do not wait for the pause. With separate adapters the primary can be checked in parallel. With a single Wi-Fi radio a recheck interrupts the backup briefly, so it waits for both the recheck interval and the pause to expire.

### Menu bar

If the label would overlap the camera cutout or macOS hides the item, LinkPulse first reduces it to a square icon. Hover for the connection name, speeds and backup status. When even that icon stays hidden, a small clickable button can appear below the menu bar. It disappears when the native icon returns. Disable the extra button under **Advanced**. Reopening LinkPulse from Spotlight or Applications also opens the dashboard. macOS controls the space available for native status items.

### Switching and recovery

A missing route can also trigger a switch after the selected number of failed checks. If the SSID disappears, LinkPulse requires a recent observation of the configured network, Wi-Fi name access and no other active route. Selecting a different Wi-Fi yourself cancels an automatic return. If USB loses internet for the configured number of checks, a verified working primary network can restore service even below the usual return speed. If a backup is missing, a route change fails or the new Wi-Fi has no internet, LinkPulse tries the next entry. A failed transfer to a device temporarily blocks that device alone. No automatic attempt uses an unlisted network. If the active backup loses internet, another listed backup can take over. When the primary passes the recovery checks it takes priority over all backups.

| Trigger | Initial values |
|---|---|
| Leave home | Below 10 Mbps down or 3 Mbps up in two distinct paired tests |
| Return over USB | Healthy home link with at least 15 Mbps down and 5 Mbps up twice |
| Return from a wireless hotspot | A successful home HTTPS check and one qualifying transfer pair during a recheck |
| Schedule | Every 30 s, with a shorter confirmation interval after an initial low result |
| Connection failure | Two bad health checks with independent handling of outages and severe packet loss |

**USB** offers simultaneous monitoring. Turn on Personal Hotspot, plug in the iPhone, trust your Mac and turn off *Disable unless needed* for iPhone USB. LinkPulse uses macOS interface metadata to identify Wi-Fi and the phone. It reads the complete service order from SystemConfiguration and matches a unique enabled service to the probed interface. It keeps disabled services in the order without enabling them. This route uses the original LinkPulse account-wide administrator rule explained below. It is not installed during the build. With thresholds enabled and home selected, scheduled mobile tests are off by default. You can enable them and set a daily test budget for that link.

Health probes measure internet access on the USB adapter even while Wi-Fi carries normal traffic. A switch is confirmed only when three consecutive checks show the requested adapter as the system's default IPv4 route. The app can retry a rejected service name with its macOS display name. If macOS rejects the number of services, LinkPulse checks the system utility's list, including disabled entries, and retries only if it can match the entries and the configuration has stayed unchanged.

On returning to the original connection, LinkPulse restores the previous order of the services it still controls. macOS can omit unplugged adapters from its priority list while keeping them configured. In that case LinkPulse restores the relative order of the remaining entries. Check the priority of a previously unplugged adapter when reconnecting it.

**Saved Wi-Fi** accepts the exact name of a WPA2 or WPA3 Personal network, including a phone hotspot. Join it once in macOS, save it and return to your main Wi-Fi. LinkPulse first relies on the saved macOS profile unless you opt into Keychain access. It checks visibility about once a minute and when you click **Check**. Visibility alone does not establish internet access. The **ⓘ** button on a saved Wi-Fi entry opens its options. **Test switch** connects to the selected network, checks HTTPS, then tries to reconnect to the primary network. This test can interrupt calls and use mobile data. If it fails, LinkPulse distinguishes joining Wi-Fi, obtaining an IPv4 route and reaching the internet. A slow DHCP response leaves all three HTTPS attempts available. If macOS cannot join, first reconnect from the Mac Wi-Fi menu and check the saved password.

**Use Keychain** is off by default. If macOS cannot join a saved protected network by name, enable this option for the displayed pair and run a test. macOS may ask you to allow access separately for each network. LinkPulse uses CoreWLAN to retrieve the exact network's saved password locally during association and pass it to the Wi-Fi interface. It does not write passwords to settings, command arguments, or logs. Changing either network name clears this selection. The periodic visibility check never looks up a password. A denied request stays blocked across restarts. Click **Check** to allow a later retry, then choose **Test switch** when ready.

**Instant Hotspot** is an additional method in the Wi-Fi picker. Use the same Apple Account, enable Wi-Fi and Bluetooth on both devices, and turn off Maximize Compatibility on iPhone. Select the phone on the Mac. No extra iOS app, administrator rule or saved hotspot password is needed. The home network must already be saved in macOS and protected with WPA2 or WPA3. The iPhone must support WPA3. The optional Apple Sharing interface is private and can change with macOS updates. If discovery is unavailable, use USB.

One Wi-Fi radio cannot test home and phone simultaneously. By default the Mac tries the saved home network every five minutes during a wireless session it started. If the home check fails, the app attempts to reconnect to the selected backup. The backup must still be nearby and discoverable. Changing networks can interrupt calls, VPN or SSH. Trying another network manually cancels automatic return. Avoid automatic rechecks during critical sessions by turning off **Automatic switching**.

**Data use.** Every paired test downloads 512 KiB and sends up to 256 KiB of newly generated random data to Cloudflare by default. At 30-second intervals that is about 90 MiB per active hour per tested interface, plus protocol overhead and extra confirmations. Use the per-connection cap or a longer interval to reduce traffic. Manual tests override caps. A short transfer is an estimate, including server response time. Missing or invalid measurements never count as a successful recovery. In Auto, the primary connection still gets speed checks in Low Power Mode while threshold switching is enabled. Disabled tests or exhausted budgets can delay decisions. IPv6-only networks are not supported.

The tests cover simulated wireless switching and recovery, transfer accounting, routing decisions and callback handling. They do not prove compatibility with every combination of phone, carrier, VPN and macOS version. See [NOTICE.md](NOTICE.md) for attribution.

---

## Why LinkPulse?

A single Wi-Fi chip on a MacBook cannot test another Wi-Fi network without disconnecting you for 10–15 seconds. However, when you plug in a smartphone over USB alongside Wi-Fi (or two smartphones simultaneously), macOS creates **independent network interfaces** (`en0`, `en5`, `feth0`).

LinkPulse checks each available IPv4 connection independently. It sends ICMP probes to the configured host and binds HTTPS checks to the selected interface using Network.framework or curl. It tries Cloudflare first and confirms failures through Google Public DNS. Switching between physical adapters requires permission to change the macOS service order or the default IPv4 route.

Changing networks can change your public IP. Calls, SSH sessions and VPNs may reconnect. Detection time depends on the polling interval, timeouts and the availability of a working backup. IPv6-only networks are outside the current scope.

## Original policies with transfer limits disabled

| Policy | Behaviour |
|---|---|
| Prefer home Wi-Fi (default) | Keep a qualifying home connection. With speed thresholds enabled, use the recovery limits above. Without thresholds, return after three fresh healthy checks and the configured pause. Scheduled speed tests then require at least 3 Mbps. |
| Best quality | Compare all eligible connections without giving a home network special treatment. |
| Failover only | Switch automatically only after a confirmed problem. Use Select to return manually. |

Emergency switching requires the selected number of failed checks and a fresh HTTPS-confirmed alternative. Confirmation checks poll all available connections. Emergency changes have a 15-second cooldown. Quality upgrades require current speed results on both links and four fresh superior health checks and respect a separate cooldown (45 seconds by default). When several emergency backups qualify, higher priority wins, then higher score.

- **Check** refreshes backup availability. **Measure** runs a speed test on the current connection. **More → Test all connections** tests every channel.
- **Charts and history** shows the individual connections, their metrics and recent switches. LinkPulse checks the resulting default IPv4 interface before recording a confirmed switch.
- **Quit & Restore Network** attempts to restore settings changed by LinkPulse. The app retries pending recovery on startup and respects external reordering. Legacy snapshots without an ownership marker are discarded.

Settings also offer six menu bar layouts and an optional login item on macOS 13 and later. The telemetry chart shows Score, Ping, Speed, Loss and Jitter. The loss chart shows individual probes, while the summary uses recent measurements.

## Monitoring and data use

Health checks average recent packet loss over up to ten prior measurements within 45 seconds. Complete loss is evaluated immediately. When HTTPS works without ping replies, the dashboard marks ICMP unavailable and uses HTTPS timing. Backup checks slow down up to fourfold while the primary is healthy.

Under Prefer primary Wi-Fi, the arrows in Backups define priority. Use Advanced settings to adjust automatic selection, scheduled downloads and the per-connection daily transfer budget. Manual mode suppresses all scheduled speed tests, including startup and reconnection. Explicit manual tests override the budget. Counters record measured download and upload payloads in MiB, excluding TLS, DNS, health checks and application traffic. They reset at local midnight on the next cycle.

Low Power Mode reduces the ping count. In Auto, the primary connection with speed limits keeps its schedule, including recovery checks. For other connections, Low Power Mode permits one initial test on the active connection and then pauses scheduled tests. Automatic tests still respect the connection settings, daily budget and traffic deferrals. Inbound traffic of at least 10 Mbps can defer scheduled downloads. Speed history contains actual measurements, while relative timestamps on the Speed tab show how long ago the last test ran and when the next one is due.

---

## Charts and diagnostics

Select a chart period of 5 minutes, 15 minutes, 1 hour or 24 hours. The horizontal axis spans the entire selected period and ends at **Now**. Vertical lines mark intervals of 1 minute, 3 minutes, 15 minutes or 6 hours respectively. When a prior measurement exists just before the window start, the curve enters smoothly from the left edge; on **5m Speed** with no in-window test, a fresh speed result (`< TTL`) renders as a dashed reference line, while a stale or failed result shows an empty state. [Compare all four periods using the same samples](docs/screenshots/chart-periods.png). Speed shows the first measured value immediately. **Test now** on Speed runs a manual download on the active connection only. The More menu offers a test of all connections. Both manual actions bypass scheduled test limits. Failed automatic tests are eligible for retries after 30 and 60 seconds, subject to health checks, power and traffic limits.

Click the score for details. **Measured** uses a current speed result. **Estimated** uses HTTPS timing, ping, loss and jitter when available. **Stale** indicates an expired or invalidated speed result. **Unavailable** indicates insufficient connectivity data. A missing or invalid jitter sample is omitted. The chart uses the standard deviation reported by ping.

Settings → Diagnostics controls local chart history and optional **Route diagnostics (Hop trace)**. When enabled, a route button in the header opens a manual, one-shot 10-round hop-by-hop check bound to any interface (`/sbin/ping -b`). It filters intermediate ICMP rate-limits, identifies whether packet loss or latency spikes start at your **Router**, **ISP**, **Transit**, or **Target**, and lets you copy a plain-text report — with zero background or battery overhead when closed or idle. LinkPulse keeps up to 24 hours of measurements in SQLite in Application Support/LinkPulse, using hashed connection identifiers. Clearing history also removes the current graph samples. Wi-Fi history is grouped by SSID when available. When macOS hides the SSID, history is scoped to the current session and resets on a confirmed disconnect or restart. Routine Wi-Fi notifications and sleep do not reset it. macOS may not distinguish two hidden networks with identical connection details if no disconnect is reported. Archived values never participate in routing decisions.

Local diagnostics rotate across three files of 1 MB each. After an unexpected exit, LinkPulse offers a report on the next launch. It includes recent events and, when available, a summary of the matching macOS crash report. Review and edit the report before opening a draft to d.v.barannik@gmail.com, or export it as text. LinkPulse never sends a report automatically.

## Connecting Smartphones over USB (Intel & Apple Silicon)

### 1. iPhone over USB (Works Natively)
1. Connect your iPhone via USB cable and tap **Trust** on the iPhone screen.
2. Turn **off** Wi-Fi on the iPhone so it shares cellular data rather than a dead router.
3. On iPhone: **Settings → Personal Hotspot → Allow Others to Join** (choose **USB Only** if prompted).
4. **Important macOS setting:** Open **System Settings → Network → iPhone USB** and uncheck **"Disable unless needed"** — otherwise macOS keeps `iPhone USB` inactive while Wi-Fi is connected.

### 2. Android over USB (via BetterTether)
Modern macOS versions no longer include native RNDIS kernel drivers for most Android phones. You can enable Android USB tethering on both **Intel** and **Apple Silicon** Macs **without disabling SIP** using the open-source user-space bridge [BetterTether](https://github.com/s4wbvnny/BetterTether):

```bash
./scripts/setup-android-usb.sh
```

Then enable **USB tethering** on your Android phone and start the bridge:
```bash
sudo nohup bettertether >/tmp/bettertether.log 2>&1 &
```
LinkPulse will automatically discover the new interface (`feth0`) and monitor it in parallel.

> **Note:** Starting with macOS 12 Monterey, Apple removed Bluetooth PAN tethering, so USB and Wi-Fi are the recommended backup transports.

---

## Security & Permissions

To switch macOS network priority silently without prompting for your password on every failover, LinkPulse offers a one-time **Allow** button that installs a user-wide `/etc/sudoers.d/linkpulse` rule (validated with `visudo -cf` before installation):

```text
<username> ALL=(root) NOPASSWD: /usr/sbin/networksetup -ordernetworkservices *, /sbin/route -n change default *
```

Existing installations retain the previous rule until you remove it and grant access again. You can remove this rule in 1 click anytime from **Settings → Remove system rule**.

> **Trade-off note:** Because LinkPulse is distributed as an ad-hoc signed app (without an Apple Developer ID / `SMAppService` privileged XPC helper), this `sudoers` rule allows your local user account to run `networksetup -ordernetworkservices` and `route -n change default` without a password prompt. On a single-user Mac this is a practical trade-off; on shared machines, remove the rule when not needed.

---

## Running Tests

```bash
./scripts/test.sh
```

---

## License

Released under the [MIT License](LICENSE).
