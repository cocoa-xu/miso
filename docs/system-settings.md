# Optional system settings

MISO configures the offline guest, never the host. It preserves Apple executables
and signatures. Optional missing services are reported as `not-present` and skipped.
Missing services required by a version-specific rule fail before policy writes.
Other errors fail the stage with the affected service or setting.

Use `miso xcode defaults --config xcode.json --profile profile.yaml`:

```yaml
preset: slim
system:
  features:
    messages: unchanged
  services:
    com.apple.photoanalysisd: unchanged
  settings:
    sessionRestore: true
    reduceMotion: false
    reduceTransparency: false
```

`preset: slim` inherits the complete Slim profile, including iOS/watchOS runtimes,
Intel trimming, compression, cleanup and sparse disk reclamation. Without a preset,
only the supplied system options change. Per-service entries override their group.

Service states are `disabled`, `enabled`, or `unchanged`. The last preserves the
parent image's state; it does not undo an earlier disable. Run
`miso bundle system-services` to list every group and service label. Custom service
labels can also be configured individually; MISO discovers their domains from the
target image's launchd definitions rather than using the host's service list.

| Feature group | Slim |
| --- | --- |
| `advertising` | Disabled: advertisements, Tips and promotions |
| `siri`, `appleIntelligence` | Disabled: personal assistant and generative features |
| `telemetryUpload` | Disabled: diagnostic submission; local crash reporting retained |
| `photoAnalysis` | Disabled: background photo/media analysis |
| `cloudSync`, `messages`, `continuity` | Disabled: personal cloud sync, messaging and device handoff |
| `home`, `personalApps` | Disabled: HomeKit, personal app sync and subscription services |
| `wifi` | Disabled on supported builds: unused virtual guest Wi-Fi services |
| `bluetooth` | Skipped on macOS 26.7.3/25G342 to preserve CoreAudio dependencies |
| `desktopWidgets` | Unchanged: preserve native macOS WidgetKit development |
| `spotlightUI` | Disabled on supported builds: Spotlight search interface |

### Target version matching

Each feature selects one complete rule using the guest's
`System/Library/CoreServices/SystemVersion.plist`. Selection is independent for
each feature, with this priority:

1. Exact product version and build (`major.minor.patch` plus `ProductBuildVersion`).
2. Patch version (`major.minor.patch`).
3. Minor version (`major.minor`).
4. Major version.

The selected rule replaces the broader rule's entire service set; service lists
from different specificity levels are not combined. An explicit skip at a more
specific level stops fallback. Duplicate matching rules at the winning level fail.
Version components are numeric; `26.7` and `26.7.0` describe the same release.

On macOS 27.3 build 26C60, the Siri rule leaves `com.apple.siriactionsd` at
the system default. Its VoiceShortcuts XPC service supplies intent references
to WidgetKit controls, including Screenshot, dark mode, and Stage Manager.
The rest of the Siri service group follows the requested policy.

Existing feature groups have major-level rules for macOS 15, 26 and 27. The four
new cloud groups above are limited to macOS 26.7.3 build 25G342, including an explicit
Bluetooth skip rule. Other builds skip
those groups until an applicable rule is added. No matching rule records
`unsupported` and makes no new override. If a parent receipt identifies an existing
managed override that the new rules no longer cover, construction fails instead
of silently inheriting it. Use an accepted Base parent when qualifying a new OS
release, or explicitly configure the old service. Unmanaged parent settings are
preserved. Explicit per-service configuration remains a deliberate override of
catalog selection; `unchanged` explicitly retains inherited state.

Rules live in `SystemServiceCatalog`; `SystemServiceRules` resolves them. A broader
rule should be added only after acceptance establishes that its operations apply
throughout that scope. Build-level skip rules can quarantine a known regression
without changing another feature's matching rules. The construction receipt records
the target release, each match, and effective service overrides. Runtime verification
rejects a different guest version/build instead of validating stale policy evidence.

Widget scheduling and the Spotlight UI are desktop conveniences. Shared
Core Spotlight APIs, Finder, Dock, accessibility, audio, networking, remote input
and development services remain installed. Spotlight indexing is a separate setting.
Explicitly disabling `desktopWidgets` on a supported build stops the shared widget
scheduler, including widgets developed by the user. It is an opt-in tradeoff and is
not enabled by the Slim preset. Disabling only Apple's personal widget extensions
requires a separate qualified policy; keeping their frameworks installed alone
does not preserve widget development when their shared scheduler is disabled.
Bluetooth audio dependencies remain available even when no physical radio is
passed through. Disabling guest radio services does not enforce hardware isolation; the VM's device
configuration does that, and a guest administrator can change launchd overrides.

| Boolean setting | Slim |
| --- | --- |
| `automaticOSUpdates`, `automaticAppUpdates` | `false`: automatic downloads/installations |
| `securityDataUpdates` | `true`: security configuration and system data updates |
| `spotlightIndexing`, `automaticBackups` | `false` |
| `sessionRestore` | `false`: reopen applications/windows after login |
| `reduceMotion`, `reduceTransparency` | Unchanged |
| `gatekeeperEnabled` | Unchanged |

Authentication, code-signing trust, networking, SSH/VNC, local crash reports,
development automation, WebKit debugging and shared asset services are retained
by the Slim preset. Disabling optional features can affect apps that use them.
CoreAnalytics (`analyticsd`) is also retained for local diagnostics. The preset
disables diagnostic submission services and automatic-sharing preferences instead
of treating a disabled launchd override as proof that this daemon has stopped.

To apply settings to an existing native bundle, put only `features`, `services`
and `settings` in `system.yaml`, then run:

```sh
sudo miso bundle optimize bundle --system-profile system.yaml --output optimized
```

This creates a separate offline clone. Spotlight configuration requires a prepared
Base image. A construction receipt is stored inside the guest at
`/Library/Application Support/MISO/system-policy.json`.

For an image downloaded with `miso bundle pull`, apply only the system policy to
a separate APFS clone. Stop the source VM first:

```sh
sudo miso bundle configure-system download/vm --profile system.yaml --output configured
```

The resulting `configured/vm` retains the original installed software and disk
compression. This operation does not import/export the image or hash the entire
disk again; it records clone isolation and source file metadata instead.

An explicit `gatekeeperEnabled` setting also records the current master-switch
time, as initial account construction does. Apply the intended policy before
booting a native derivative of an older image so an inherited rearm timer cannot
immediately undo it. This does not disable macOS's rearm mechanism or use a future
timestamp. Runtime verification checks the effective `spctl --status` result.

After booting a disposable acceptance clone, run inside that guest:

```sh
sudo miso bundle verify-system-policy --output /tmp/system-policy-verification
```

Repeat after reboot and alongside real compiler, simulator and remote-access
checks. The command checks launchd overrides/running services, retained preference
values and Spotlight status; it does not replace application-level acceptance.
Diagnostic consent uses the same `CRIsAutoSubmitEnabled` query as Apple's
SubmitDiagInfo, because macOS can migrate the stored consent key during startup.
The verification journal records stored and effective values; an unavailable
query or unexpected value fails verification.

Service selection draws on [mac-os-debloat](https://github.com/OleksandrKrupko/mac-os-debloat)
([MIT notice](../ThirdPartyLicenses/mac-os-debloat.txt)); VM settings were informed
by [osx-optimizer](https://github.com/sickcodes/osx-optimizer). Execution is implemented
independently in Swift; neither tool is installed or run.
