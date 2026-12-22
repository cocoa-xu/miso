# MISO

Build macOS Vanilla, Base and Xcode images on Apple silicon without starting a VM.

## Install

Download `miso.tar.gz` and `miso.tar.gz.sha256` from the
[latest release](https://github.com/cocoa-xu/miso/releases/latest), then:

```sh
shasum -a 256 -c miso.tar.gz.sha256
tar -xzf miso.tar.gz
mkdir -p "$HOME/.local/bin"
install -m 755 miso "$HOME/.local/bin/miso"
cp -R miso_MisoCore.bundle "$HOME/.local/bin/"
export PATH="$HOME/.local/bin:$PATH"
miso --version
```

Image construction requires Apple silicon macOS, an APFS workspace and administrator
privileges. Required host interfaces are checked at runtime; missing interfaces are
reported by name. Downloads and Apple personalization need network access.
No Python or third-party `ipsw` executable is required.

## Build an image

To collect all restore, login, TCC and capture-reminder hashes for a new build:

```sh
miso ipsw profile restore.ipsw
miso --profile restore.profile.yaml ipsw inspect restore.ipsw
```

This writes `restore.profile.yaml`, including version stamps for unregistered
builds. It retrieves the System component's key from Apple, mounts it read-only,
and removes temporary images afterward. Use `--output file.yaml` to choose the
file. The generated profile inherits the existing Command Line Tools product for
its macOS family. No VM is started.

Pass `--profile file.yaml` before any command to use the file without recompiling,
including `sudo miso --profile file.yaml restore ...`. Bundled profiles are also
YAML files; session hashes, capture reminders and service rules use the same data.
Base builds retain the selected profile in their output and pass that verified
snapshot to every child stage, including cleanup.

List supported targets and create a configuration:

```sh
miso profiles
miso config defaults > image.json
```

Edit `image.json` to set the account and image options. Default credentials are
`admin/admin`. Set `"require_screen_recording_consent": true` for a fresh
restore to leave screen recording under macOS consent, including for the
screen sharing service. Remote Login and Screen Sharing can still be enabled
independently. Provide the target IPSW and matching Command Line Tools packages:

```sh
miso config check image.json
sudo "$(command -v miso)" restore restore.ipsw \
  --packages /path/to/clt-packages --config image.json --output vanilla
```

The image bundle is written to `vanilla/assembled/bundle`. Output directories must
be new, with enough free space for the image and its inputs.
For external storage, put inputs, parent images and `--output` directories on the
same APFS volume. Downloads stream into their output directory; image stages use
APFS clones rather than copying the parent disk. No separate storage flag is needed.
You can also pass an Apple HTTPS IPSW URL. MISO removes its download after successful
input preparation; add `--keep-downloads` to retain it. Local IPSW files are always
preserved.

To build a Base image from a prepared recipe and its input directory:

```sh
sudo "$(command -v miso)" base build --source vanilla/assembled/bundle \
  --recipe base-recipe.json --inputs /path/to/inputs --output base
```

Use `miso base --help` for input preparation and `miso xcode --help` for Xcode,
SDK and Simulator installation. Each subcommand provides its own `--help`.

For Tahoe 25G72 and 25G76, an external software factory can consume the
verified bootstrap from the same Base construction run. Use a distinct output
directory for each command.

```sh
sudo -n miso base build --through-bootstrap --source vanilla --recipe base-recipe.json \
  --inputs inputs --output prepared
bootstrap_journal=$(shasum -a 256 prepared/journal.json | awk '{print $1}')
```

The stopped bundle is `prepared/02-bootstrap/bundle`. Its payload inventory and
both stages' journals and manifests are recorded in `result.checkpoint.evidence`.
Retain the journal digest on the build host. To continue the original build,
pass `--prepared-bootstrap prepared --bootstrap-journal-sha256 "$bootstrap_journal"`
to `miso base build` with the same Vanilla source and recipe. The command
checks their identities and the complete 02 disk before starting stage 03.

A build stopped after stages 01–07 can continue at security with
`--prepared-software prepared --software-journal-sha256 SHA256`, where the digest
is recorded from `prepared/07-gcm/journal.json`. Use a separate output directory
and the same Vanilla source and recipe. The command verifies all seven stage
receipts, their manifest chain and the complete software disk before continuing.
The explicit `stock-protections-no-screen-recording` security plan removes only
the recognized inherited MISO Screen Recording grant, preserves other policy
entries and verifies consent again through a read-only mount. Unexpected grants
or policy entries fail construction.

For Tahoe 25G72 and 25G76, a normally booted factory VM can install Base bottles
from the prepared resolution and local archives. Start with the empty Homebrew
prefix from the bootstrap stage. Save the output of `miso base bottles verify`
on the build host and pass its SHA-256 to the guest. Use the same formula
selection for both commands.

```sh
miso base bottles install-guest --resolution inputs/core --bottles inputs/bottles \
  --selection-sha256 "$EXPECTED_SELECTION_SHA256" --output bottle-install
```

Run as the ordinary guest user. The receipt records upstream post-installs and
the factory's boot session. Validate the separate delivery image after cold boot.

To verify installed bottles on a normally booted acceptance copy, save the JSON
from `miso base bottles verify` and its SHA-256 on the build host. Copy the JSON
to the guest and run as the ordinary guest user:

```sh
miso base bottles verify-runtime --selection bottles.json \
  --selection-sha256 "$EXPECTED_SELECTION_SHA256" --output bottle-check
```

The check records the guest boot session, matching keg versions, bottle receipts,
missing dependencies, linkage and development tool probes. Later Base stages can
add their own packages. The expected selection still has to match in full.

On arm64 Tahoe 26.6 (25G72) and 26.6.1 (25G76), the protected guest
can finish its development tools with SIP and authenticated root enabled.
Run `base settings-guest`, `base ca install-guest`, and `base cleanup-guest`
inside the disposable target VM. Each takes the expected plan SHA-256 and
records the actual boot session and protection checks. Use
`base cleanup-guest-plan` with the recipe, its inputs, and the completed
certificate journal to derive the cleanup plan. These commands operate on
guest tools, settings, and build caches. The image runner verifies screen
recording permissions on the stopped disk before accepting the image.

For a native Homebrew bootstrap, stage the pinned inputs on the construction host
and record the journal digest there.

```sh
miso base bootstrap stage --archive inputs/bootstrap --output bootstrap-stage
shasum -a 256 bootstrap-stage/journal.json
```

Copy the staging directory with its file modes and symlinks to a fresh Apple
silicon VM at the target macOS version and build. Run the following inside the
guest with the journal digest recorded on the host.

```sh
sudo -n "$(command -v miso)" base bootstrap install-guest \
  --staged /private/tmp/bootstrap-stage --staging-journal-sha256 "$STAGING_JOURNAL_SHA256" \
  --output /private/tmp/bootstrap-install
```

For unattended installation on an already running VM, give the host script the
materialized Base recipe, the root containing its relative input paths, and a
trusted SSH config. The configured guest administrator needs noninteractive
sudo and an SSH key trusted by this CI runner.

```sh
python3 Scripts/ci-bootstrap-guest.py --miso /path/to/miso \
  --recipe /path/to/recipe.json --inputs /path/to/inputs \
  --ssh-config /path/to/ssh_config --guest bootstrap-target --output /path/to/evidence
```

The host verifies the recipe's archive digest and runs MISO's staging command.
It streams the staged inventory and files over pinned SSH. The guest installer
checks the live macOS version, build and boot session and produces the original
`guest-base-bootstrap` journal. The host saves the exact bytes in
`guest-journal.json`, with the command logs in `guest-evidence.tar.gz`.
A retry using the same output and guest boot reuses the stage and collects any
completed journal. A failed or interrupted installation retains its evidence.
This step finishes Homebrew bootstrap only.

The **Image build test** workflow provides a `bootstrap-guest` integration test.
Configure `MISO_BOOTSTRAP_TEST_FIXTURE` to a private directory on the macOS
runner. It must contain the materialized `recipe.json` and its `inputs/` root.
Links to the managed cache are supported. The runner needs Tart, APFS clone
support and a free VM slot. Set `MISO_BOOTSTRAP_RUNNER` to its label when
it differs from `xcode-27`.

Initialize that runner fixture once from a stopped, pristine `01-static` Tart
export on the same APFS volume. Supply the project guest's existing admin
credential in an owner-only file. A fresh SSH host identity, network access to
the guest, and the image's noninteractive guest sudo are required. This command
does not download packages or require an interactive login:

```sh
MISO_FIXTURE_GUEST_PASSWORD_FILE=/private/path/to/credential \
  bash Scripts/ci-bootstrap-fixture.sh prepare /path/to/static-export/vm "$FIXTURE"
```

Preparation clones the export and refuses an existing guest SSH host identity.
It boots the clone headlessly and waits for an SSH key exchange. It takes
independent APFS copies of the running clone's disk and mounts each copy
read-only until the newly generated **public** host key appears on Data.
It compares that key with the SSH exchange. With the matching key
pinned it authenticates the initial admin login, installs a dedicated CI public
key, verifies a fresh key-only SSH connection and noninteractive sudo,
then asks the guest to shut down. The
runner retains the CI private key in `$FIXTURE/guest/`; keep this directory on
the runner and never use this test template as a publication input.

Each integration run clones the stopped fixture, assigns its own MAC, boots
without graphics, confirms the VM's MAC over strictly pinned batch SSH and
executes the installer. It retries with the same guest and checks that both
returned journal digests match. It stops and removes its disposable VM, checks
the original source metadata, and uploads the MISO journal and diagnostics.
On a supported Tahoe fixture, selecting `bottle-guest` continues from the
bootstrap result, validates the bottle selection on the runner, and installs it
as the ordinary user inside the VM. The workflow records the factory receipt
and runtime checks. The publication workflow has its own release acceptance.

The guest requires a fresh `/opt/homebrew` prefix. Its receipt records the boot
session, verified payload and offline Ruby and Homebrew probes. Subsequent Base
stages and release acceptance have their own receipts.

Golden Gate offline execution uses an authenticated copy of the host's dynamic
loader in its temporary execution environment, with the target's system libraries
and Cryptex cache. The image's own loader is preserved. Execution receipts record
both loader hashes alongside the host and target builds.
Standalone target libraries and loadable modules are authenticated before their
temporary copies receive local signatures, as are temporary execution tools.
The target shared cache and the image's original signatures remain unchanged.
Framework, application, and plugin executables keep their original signatures.

Use `miso xcode complete --refresh-existing` with the original `--config`,
`--source` and a new `--output` to refresh a completed, never-booted Xcode image
without downloading or reinstalling its components.

Final images automatically compress eligible installed files and reclaim unused
APFS blocks. To optimize an existing, trusted MISO bundle into a new clone:

```sh
sudo "$(command -v miso)" bundle optimize /path/to/bundle --output optimized
```

The result is `optimized/bundle`; the source is preserved. Add `--no-compress` to
only reclaim free blocks, or `--username NAME` for a different guest account.

## Upload and download

MISO transfers OCI VM images directly to GHCR. For uploads, set
`MISO_REGISTRY_USERNAME` and `MISO_REGISTRY_PASSWORD` using credentials with package
write access. In Actions, use `${{ github.actor }}` and `${{ github.token }}` with
`packages: write`.

```sh
miso bundle export-tart /path/to/bundle --output exported
miso bundle push exported/vm ghcr.io/owner/image:tag --output upload
miso bundle pull ghcr.io/owner/image:tag --output downloaded
```

Downloads produce `downloaded/vm` on an APFS workspace. Public images can be pulled
without credentials. Uploads use Zstd level 9; use `--compression lz4` for existing
Tart clients. Downloads accept both formats. Compression and transfers default to
four concurrent jobs; set `--concurrency 1` through `16` to adjust. Progress shows bytes and recent upload or
download speed. Temporary transfer data is removed automatically. No Tart executable
or VM is needed.

By default, a push stages all compressed blobs before upload. On disks with limited
free space, use `--disk-cache-bytes 0` to retain only active disk layers, or set a
byte limit to cache some completed layers. The cache excludes metadata and up to
520 MiB per active worker. MISO recreates missing uncached layers and checks their
compressed and uncompressed digests before uploading. It publishes the manifest
after every blob is available in the registry.

To reuse an exported parent, import it with its original MISO manifest. Optional
`--disk-bytes` expands the clone and its APFS container while preserving Recovery:

```sh
sudo miso bundle import-tart downloaded/vm --manifest parent-manifest.json \
  --output parent --disk-bytes 160000000000
```

## GitHub Actions

Use the Action in an Apple silicon macOS job:

```yaml
steps:
  - uses: cocoa-xu/miso@v0.5.0
    with:
      version: 0.5.0
      xcode-base-url: ${{ secrets.XCODE_BASE_URL }}
  - run: miso --version
```

`version` accepts a release number, `latest` (default), or `source` to build the
Action revision. Xcode mirror support requires MISO 0.2.3 or later.
Omit `xcode-base-url` when using local XIPs. The Action passes it to MISO through
`MISO_XCODE_BASE_URL` and masks it; MISO also masks the complete download URL.
Base preparation uses `GH_TOKEN` or `GITHUB_TOKEN` for GitHub metadata when available.

To download and prepare Xcode from that mirror:

```sh
miso xcode prepare-archive --config xcode.json \
  --target-version 27.0.1 --target-build 26A434 --output xcode-input
```

The configuration selects the Xcode version and build. MISO resolves the original
Apple filename from the public Xcode Releases catalog, verifies Apple signatures
and the selected version, then removes its downloaded XIP. Use `--keep-downloads`
to retain it. Local files supplied with `--archive` and `--sha256` are preserved.
Mirror URLs are excluded from receipts. Configure the base URL as a repository
secret; MISO provides no shared mirror.

For Slim, generate a configuration and use it throughout the Xcode stages:

```sh
miso xcode defaults --config xcode.json --slim > xcode-slim.json
```

Slim keeps macOS/iOS/watchOS SDKs and iOS/watchOS runtimes. It trims Intel code,
preserves ARM signatures, then compresses, cleans caches and sparsifies the image.
Use `--profile profile.yaml` instead for custom `platforms`, `trimIntel`,
`transparentCompression`, `cleanup` and `sparsify` settings. The last four are
independent booleans. Without a profile, the full installation remains the default.
Slim also disables optional personal services and automatic OS/App Store updates,
while retaining animations, local diagnostics, security-data updates and developer
services. Use `preset: slim` in YAML to override individual choices; see
[system settings](docs/system-settings.md).

Image construction needs an APFS workspace, administrator privileges and enough
free space for its inputs and output. The Action does not remove runner software.
