# Hub

Hub is a small app store for your own macOS apps. It installs signed builds from GitHub Releases into /Applications and keeps them updated.

```sh
curl -fsSL https://raw.githubusercontent.com/matejgerek/hub/main/install.sh | bash
```

The script checks the download's SHA-256 and code signature, then copies Hub.app to /Applications. After that, Hub updates itself like any other app. Requires macOS 26 on Apple silicon.

## How it works

| Step | What happens |
| --- | --- |
| Registry | Hub reads [`registry.json`](https://github.com/matejgerek/hub-registry) from a separate repo. It lists app ids, manifest URLs and the trusted signer. |
| Manifest | For each app, Hub reads `<repo>/releases/latest/download/manifest.json`. It holds the version, download, permissions and data paths. |
| Verify | Before installing, Hub checks HTTPS, SHA-256, size, bundle id, version and the code signature against the registry's signer. |
| Install | The zip is unpacked into a staging folder, then swapped into /Applications. A running app is quit and relaunched. |
| Update | A LaunchAgent runs `Hub --agent` at login and every 6 hours. It installs newer versions and posts a notification. |

Each app has an "Update automatically" switch in the window. The agent only updates apps Hub manages. It never installs a new app and never accepts a new signer.

Builds are free: GitHub Actions builds, one self-signed certificate ("Hub Personal Signing") signs, GitHub Releases hosts.

## Adding an app

1. Commit a `hub.json` at the root of the app repo:

```json
{
  "schema": "hub-manifest/1",
  "id": "local.tonal.eq",
  "kind": "macos-app",
  "name": "Tonal",
  "summary": "Menu bar EQ for headphones",
  "version": "1.0",
  "requires": { "macos": "26.0", "arch": ["arm64"] },
  "install": { "bundle": "Tonal.app" },
  "permissions": [{ "type": "audio-capture", "reason": "Applies the EQ to what you play" }],
  "build": { "run": "./build.sh", "output": "build/Tonal.app" }
}
```

   The `build.run` command must stamp `$HUB_VERSION` into `CFBundleShortVersionString`. It must sign with `codesign --sign "$HUB_SIGN_IDENTITY"`. The `id` must equal the bundle id.

2. Add `.github/workflows/hub.yml` and the two signing secrets:

```yaml
name: Release
on:
  push:
    branches: [main]
  pull_request:
  workflow_dispatch:
jobs:
  release:
    uses: matejgerek/hub/.github/workflows/release.yml@v1
    with:
      publish: ${{ github.event_name != 'pull_request' }}
    permissions:
      contents: write
    secrets:
      p12: ${{ secrets.HUB_SIGNING_P12 }}
      password: ${{ secrets.HUB_SIGNING_PASSWORD }}
```

```sh
base64 -i "Hub Personal Signing.p12" | gh secret set HUB_SIGNING_P12
gh secret set HUB_SIGNING_PASSWORD
```

   Each push to main publishes a release `v<major>.<minor>.<run number>`, e.g. `v1.0.42`.

3. Once the first release exists, add one entry to `registry.json` in [hub-registry](https://github.com/matejgerek/hub-registry):

```json
{ "id": "local.tonal.eq", "manifest": "https://github.com/matejgerek/tonal/releases/latest/download/manifest.json", "signer": "personal" }
```

## Formats

The JSON Schemas live in [`schema/`](schema), with examples in [`schema/examples/`](schema/examples):

| Schema | Describes | Example |
| --- | --- | --- |
| [`hub-registry-1.schema.json`](schema/hub-registry-1.schema.json) | `registry.json` | [`registry.json`](schema/examples/registry.json) |
| [`hub-json-1.schema.json`](schema/hub-json-1.schema.json) | the committed `hub.json` | [`hub.json`](schema/examples/hub.json) |
| [`hub-manifest-1.schema.json`](schema/hub-manifest-1.schema.json) | the published `manifest.json` | [`manifest.json`](schema/examples/manifest.json) |

The manifest has two stages, so there are two schemas. `hub-json-1` reuses the field definitions in `hub-manifest-1` through `$ref`. CI copies `hub.json` and drops `build`. It appends the run number to `version` and adds `released`, `commit`, `notes`, `icon` and `artifacts`.

Key rules:

- Manifests are pure data, never scripts. Unknown fields are ignored. A breaking change bumps the schema number.
- `kind` selects the installer. Version 1 knows only `macos-app`.
- `id` uses ASCII letters, digits, `.` and `-`, with at least one dot. For `macos-app` it equals the bundle id.
- `version` is dotted numeric and compared numerically. In `hub.json` it is `major.minor`.
- `install.bundle` is one file name ending in `.app`. The zip must hold only that bundle.
- `artifacts` needs at least one zip with an https URL and a 64-digit hex SHA-256.
- `permissions` are informational. Hub lists them and links to System Settings.
- `uninstall.data` paths start with `~/` and stay inside the home folder. They must be two levels deep or one hidden entry, e.g. `~/.config/m7ctl`.
- In the registry, `signers` maps a name to a macOS code requirement. Each app names one signer.

## Security model

What Hub trusts:

- The registry repo, which pins the signer for each app. It is separate from the app repos, so replacing a release zip is not enough.
- GitHub, for TLS and hosting.
- The signing certificate. Its private key sits in each app repo's secrets.

What Hub checks before every install:

- All URLs are https.
- The download matches the manifest's SHA-256 and size.
- The zip holds only the named bundle, with no paths outside it.
- The bundle id and version match the manifest.
- The signature satisfies `identifier "<id>" and (<signer requirement>)`, checked strictly across all architectures and nested code.

The current signer requirement is `certificate leaf = H"6574B5A313F37E7FEFC6DC1A26718094CB541ADA"`.

If the registry names a new signer for an installed app, Hub stops updating it until you confirm in the window. When an app moves to the registry's signer, Hub resets its privacy grants with `tccutil reset`. macOS asks once more, then the grants persist across updates.

What Hub does not defend against:

- A takeover of the GitHub account. It controls both the registry and the releases.
- A leaked `.p12`. Every app shares one certificate, so rotate the signer if a secret leaks.
- Unknown code. Apps are self-signed, not notarized and have no Developer ID. Hub is meant for your own Macs.

## Building from source

```sh
./build.sh          # build/Hub.app, ad hoc signed
swift test          # run the tests
```

Only the Command Line Tools are needed. Without Xcode, `swift test` needs the testing macros pointed out: add `-Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`. `HUB_VERSION` and `HUB_SIGN_IDENTITY` set the version and signing identity, as in CI.

- `Sources/HubCore`: the engine (registry, manifests, verification, install), no UI.
- `Sources/Hub`: the SwiftUI window and the `--agent` mode.
- `schema/`: JSON Schemas and examples.
- `.github/workflows/release.yml`: the reusable release workflow that app repos call.

Hub ships through its own workflow, listed in its own registry like any other app.

## Files

| What | Where |
| --- | --- |
| State (installed apps, registries, switches) | `~/Library/Application Support/Hub/state.json` |
| Download and HTTP cache | `~/Library/Caches/Hub` |
| Log | `~/Library/Logs/Hub/hub.log` |
| LaunchAgent, written by Hub when its window first opens | `~/Library/LaunchAgents/com.matejgerek.hub.agent.plist` |

## Uninstalling Hub

Hub cannot uninstall itself. Apps it installed stay in /Applications and keep working, but they stop updating.

```sh
launchctl bootout gui/$(id -u)/com.matejgerek.hub.agent 2>/dev/null
rm -f ~/Library/LaunchAgents/com.matejgerek.hub.agent.plist
osascript -e 'quit app id "com.matejgerek.hub"'
mv /Applications/Hub.app ~/.Trash/
rm -rf ~/Library/Application\ Support/Hub ~/Library/Caches/Hub ~/Library/Logs/Hub
```

## License

[MIT](LICENSE)
