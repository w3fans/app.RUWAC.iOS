# Native iPhone and iPad port

## References inspected

The mobile intake verified Android **0.2.17, build 25 stable** and Linux **0.6.13**. The earlier Debian v0.6.11 review matched the published package digest. Prior remote package operations were qualified on disposable Fedora 44 and Ubuntu 24.04. Linux remote voice has a separate [iOS transport assessment](REMOTE-VOICE.md).

The mobile workspace intake verified Android **0.2.15, build 23** and Linux **0.4.99**.

The terminal interaction intake verified Android **0.2.14, build 22** and
Linux **0.4.96**. The Swift client follows Android's explicit bracketed paste
and Enter flow over pinned SSH.

The filtered cvf intake for saved-host pane output verified Android
**0.2.14, build 22** and Linux **0.4.93**. Android's README, acceptance notes, host-import format,
terminal screen, color renderer and capture request define the mobile UX.
Linux's API contract, protocol v0, inventory handlers and terminal grid export
define the wire behavior. The protocol change review below uses Linux 0.4.81 as
its comparison baseline. The reference versions are independent of the iOS
release version.

## Linux SSH transport regression

From the checkout root, run the protocol, terminal-output and SSH transport suites with Swift 6.2 or
later, Python 3 and the fixture's Paramiko 4.0.0 dependency available.

```sh
python3 tests/check_linux_ssh.py
```

The runner uses the repository's package revisions and caches build products
under `.artifacts/linux-ssh`. It starts the loopback SSH fixture with fresh
credentials, runs `RuwacProtocolTests`, `TerminalOutputTests` and
`SavedSSHTransportTests`, verifies the results and stops the fixture. The generated Ed25519 key exercises SSH public-key
authentication. Apple Keychain behavior and the iPhone and iPad UI require separate
verification on Apple platforms.

Pass `--live-daemon /path/to/ruwac` to `tests/check_linux_ssh.py` on Linux to also qualify an actual daemon. The runner creates two disposable PTYs in the checkout, then uses the production Swift SSH transport to read both through independently authenticated connections. It verifies the session, window, pane, process ID, start time and visible marker across reconnect. The SSH fixture accepts only inventory, job lookup and bounded capture for the live account.

Add `--live-input` to exercise a reviewed paste and a separately approved Enter through SSH. The two generated PTYs record raw bytes. Only the fixed test draft and one subsequent Enter on PTY A are accepted. The runner checks the exact bracketed paste before accepting Enter, then verifies one carriage return and an empty receipt from PTY B.

## Parity and ownership

The mobile reference is Android `0.2.17` build `25`. Daemon and package
behavior is compared with [Linux `0.6.13`](https://github.com/w3fans/RUWAC/releases/tag/v0.6.13).
The table describes the iOS source. The signed build and physical-device
results are recorded separately.

| Workflow | Current SwiftUI behavior | Remaining parity |
| --- | --- | --- |
| Android Home/Machines → Agents | Local Add Host, reviewed `ruwac.hosts.v1` import and atomic catalog changes. Saved hosts discover sessions, windows and running or ended panes over pinned SSH. Open hosts retain independent navigation and drafts. Search saved hosts by name, address, or group. The searchable dashboard lists agents and other panes. If discovery fails, a pinned read-only engine check can offer to start an installed, stopped daemon. Review shows the SSH account, executable and exact socket. Discovery, panes and threads then use that socket. Open Available Terminal prefers a running pane in session `a`, then another running pane, then the first ended pane. With an empty engine, the user can review opening session `a` with `cx` or Codex Resume. Android and iOS use the same account lock and recheck that the engine is still empty. | Physical-device qualification of machine, pane, and provider navigation. |
| Existing terminals | Demo and saved hosts can fetch up to 200 lines from the selected pane's active buffer, including saved output from ended panes. Running saved panes refresh on daemon revisions where supported and fall back to bounded polling. | Android also requests the most recent 200 lines. An authenticated pane-specific `STALE_ID` offers Retry Pane Output and Sessions on the same connection. Input stays disabled until the pane and process are verified again. |
| Terminal colors and fullscreen | ANSI, 256-color and RGB styling by default, with a plain-text toggle. The saved terminal palette supplies the surface and default ink in both presentations while preserving explicit ANSI colors. Fullscreen expands the current snapshot and opens the same reviewed draft, key and dictation controls for live panes. Scrolling back pauses following for that pane. Manual refresh keeps the color setting. The Sessions picker restores fullscreen on the selected pane and preserves each pane’s draft. Fullscreen options also support saved threads, reviewed shell creation, window selection, and independent automatic refresh. iOS 18 and later retain the paused viewport between inline and fullscreen for the same pane. | iOS 17 retains the original follow and scroll controls. Connection and input controls depend on live transport. |
| Reconnect | Disconnect SSH retains the draft and last snapshot and stops live refresh. Reconnect is explicit after a manual disconnect and checks the same saved SSH endpoint, session, window, pane, root PID and process start time. | Unconfirmed sends are recorded before possible terminal mutation and remain blocked across app relaunch. Android also retains unsent drafts in memory. |
| Saved Codex/Claude threads | Search saved names and folders by provider, reopen recent results on the verified account, page through results, and optionally view internal Codex reviews. Confirming resume rechecks the exact ID and saved folder. It opens or reuses a separate terminal and preserves the original pane and draft. | Device acceptance against owner accounts. When the Codex index omits the source, the client can verify the exact indexed rollout from its first metadata record. Unknown sources remain read-only. |
| Explicit input, images and files | Confirmed bracketed paste plus Enter. The key controls offer Enter, Tab, Escape, arrows, Shift+Left, Ctrl+C, Ctrl+S, `n`, and `?` where appropriate. The client verifies the exact pane and foreground process before each request and holds the draft on uncertain delivery. Reviewed provider pickers open an exact receipt pane. Tap recognized live Codex and Claude rows in inline or fullscreen terminal output to move the highlight. Tapping the highlighted row reviews Enter against the exact displayed snapshot and foreground process. PNGs from Photos, Files, or the pasteboard are previewed and kept in the selected agent’s local draft. Confirming Send attaches the PNG to a verified Codex or Claude Code foreground when the daemon advertises image attachments. The client waits for evidence in the remote draft before sending text and Enter. | The window menu cycles within the selected session and reviews shell window creation. The native key sheet manages confirmation settings and lists commands for the selected agent, including the reviewed `/voice` command on the connected machine. Text drafts still require review. Queue admission does not establish provider execution. General file transfer is a desktop workflow in the inspected references. |
| Host trust and credentials | Explicit first-use SHA256 verification, pinned handshakes and changed-key refusal. A verified SSH connection is reused within a saved host until reconnect, backgrounding, route change or closure. A device-only Keychain Ed25519 key can be named and copied for manual authorization or enrolled after explicit approval and a second pinned sign-in. Renaming changes the public comment without replacing the private key. Saving a password is optional and bound to the exact verified destination. The package screen reviews Fedora COPR operations and the exact amd64 Debian release on Debian 12 or 13 and Ubuntu 22.04 or 24.04. APT installation requires a verified release digest and GitHub workflow attestation, plus the SSH account’s administrator access. A compatible Fedora 44 x86-64 account can review and apply the signed per-user testing bundle without sudo. | Physical-device package qualification and Debian host qualification beyond Ubuntu 24.04. |
| Speech | Read Output speaks the visible text of the selected capture and omits concealed ANSI text. Saved-pane playback stops when the verified foreground process changes. On-device dictation stages a transcript for review and checks the foreground again before adding it to the original draft. iOS 26 uses SpeechAnalyzer for sustained on-device recognition when supported. | [Physical microphone and playback qualification](https://github.com/w3fans/app.RUWAC.iOS/blob/4eecccd128960ee615a7219a21cb5343a54f2b83/docs/IPA-VERIFICATION.md#physical-dictation-and-playback-with-the-ssh-fixture). [Linux remote audio transport evaluation](REMOTE-VOICE.md). |
| VPN and home network | Hosts shows the RUWAC VPN status and offers Settings, Connect, and Disconnect. The proposed app reviews OpenVPN profiles and uses an Apple packet tunnel. On Demand exempts approved Wi-Fi names when the configured home HTTPS probe succeeds. Connect and Disconnect pause automation. [Focused simulator candidate](https://github.com/w3fans/app.RUWAC.iOS/tree/ff3e738ea8d217c23da95c4f7bfa78fa06d746f6). | Qualify the app and tunnel with separate Network Extension provisioning profiles. Verify network changes, background operation, and screen-off traffic on physical devices. |
| Settings and support | About, locally copyable connection and audio permission diagnostics, recent local system reports reduced to type, date and app version, and feedback with an optional screenshot preview before opening the native share sheet. | Qualify screenshot import on physical devices. The Android feedback endpoint accepts only `eu.w3f.ruwac.dev`. Direct submission for `com.pzb.ruwac.ios` needs server support for the native bundle ID. |
| GTK, RDP, web preview and desktop services | Outside the phone port scope. | Keep PTYs, focus, terminal buffers, checkpoints and provider processes in the Linux daemon. |

## Reviewed Fedora updates

On a host with RUWAC 0.6.2 or newer installed from the shared Fedora COPR, Package Maintenance can review the installed RPM and use Linux's installed updater. The client verifies RPM ownership and the update route again after confirmation and uses a non-interactive administrator policy with a fixed environment. The Linux updater handles its package lock, deferred offline updates and package-only changes while keeping running engines intact. On RUWAC 0.6.6 or newer, Check for Fedora Updates lists the available CLI and desktop versions before any maintenance approval. Hosts using the previous repository still use the migration path. [Linux release](https://github.com/w3fans/RUWAC/releases/tag/v0.6.2)

## Reviewed Fedora per-user bundle

On Fedora 44 x86-64, a non-root account can review the published testing bundle when no distribution package is active. The app shows the Linux release tag, exact commit and SHA-256 and preserves an existing owned desktop component. The remote helper uses GitHub CLI to verify the official workflow attestation and checks exact-commit quality and privacy jobs, the bounded archive and installed receipt. It refuses a stale review, an unowned executable layout or a downgrade. The disposable Fedora host installed v0.6.3 without sudo, verified the current-release no-op and kept the original PTY active. Without the bundle verifier, Fedora 44 x86-64 and ARM64 accounts with Git, Cargo, a C compiler and pkg-config can review a source build. RUWAC fetches the exact commit behind the reviewed published tag with Git credential configuration disabled and builds the locked dependencies in a temporary directory in the account's update cache. The same official installer and receipt checks apply. The desktop toolchain is required only when keeping an existing desktop installation. [Published Fedora bundle](https://github.com/w3fans/RUWAC/releases/tag/v0.6.3)

## Reviewed Debian packages

On supported x86-64 Debian and Ubuntu versions, Package Maintenance reviews the stable Linux release, exact source commit, and artifact digest before granting APT permission. It requires the GitHub CLI with attestation verification, APT and dpkg, and either root or pre-existing passwordless sudo on the pinned SSH account. It checks the archive and provenance against the reviewed release using an isolated GitHub CLI configuration before invoking APT, rejects unmanaged installs and downgrades, and verifies the installed version afterward. The native fixture checks review and cancel behavior. The published v0.6.3 package and its provenance were checked independently without using a GitHub login. On the disposable Ubuntu 24.04 runner, the production package helper rejected a changed review, installed the verified v0.6.3 package, left the current package in place and upgraded the published v0.4.96 package to v0.6.3. On disposable Fedora 44, the official shared COPR installed v0.6.3, rejected a stale review, deferred an offline transaction, and completed maintenance on the same live PTY. [Published packages](https://github.com/w3fans/RUWAC/releases/tag/v0.6.3) · [Package acceptance](https://github.com/w3fans/app.RUWAC.iOS/actions/runs/47047286743) · [Verification flags](https://cli.github.com/manual/gh_attestation_verify)

## Protocol and app structure

The saved-thread intake verified Android **0.2.14, build 22** and Linux
**0.4.96**. Linux has no thread-specific daemon RPC. The iOS helper uses
Python 3 on the pinned SSH host to return bounded account metadata. It reads a
Codex SQLite index or Claude project metadata, never returning transcript
messages or storage paths. Resume rechecks the folder, excludes internal
reviews and ambiguous threads, and serializes launches with Android's private
per-thread lock. It starts the provider's standard CLI resume operation by
passing the saved folder and ID as arguments to a fixed command. The only
daemon mutation is an explicitly confirmed `session.create` on the saved
socket. Ended sessions are preserved. When more than one live pane matches,
the picker asks the user to select a terminal from Sessions. An unconfirmed
result requires inventory inspection before retry.

The terminal screen uses one bounded capture at a time, two seconds apart,
with manual refresh and a pause toggle. The daemon's `job.query` supplies the
process identity. Input requires it, so older engines remain read-only.
Linux 0.4.96 accepts `pane.sendText` and `pane.sendKey` as separate operations.
The client uses distinct idempotency keys and checks process and foreground
identity before both operations. Linux does not make the checks and the writes
atomic. A missing or ambiguous receipt stops the sequence and requires the
user to inspect a fresh capture before another send. The client never retries input.

The 2026-11-29 intake again verified Android **0.2.13, build 21** and Linux
**0.4.85**. Add Host follows Android's metadata validation, with port 9223 and
Phone SSH key as the form defaults. Import accepts up to 2 MiB and 1,000 hosts,
defaults to Password when auth is omitted, and permits a blank username.
Files remain in preview until confirmation. Equivalent entries are skipped.
Matches use the ID, SSH endpoint, or case-insensitive name with the same account.
Corrections keep the saved ID and clear the expected fingerprint. They require
explicit approval before a single catalog write. iOS also rejects multiple
corrections aimed at the same saved ID and requires a fresh review if the
catalog changes meanwhile.

The iOS catalog stores metadata in app-private Application Support with
complete file protection and backup exclusion. Add and import are local
operations. Imported expected fingerprints are used as the pin. If the host
has no pin, iOS obtains the SHA256 fingerprint without offering credentials,
asks for out-of-band confirmation, and saves the pin for that exact bookmark.

A portable import can include the connection metadata fields
`id`, `name`, `hostname`, `port`, `username`, `group`, `auth`,
`fingerprint`, `executable`, and `socket`. Name and hostname are required.

```json
{
  "schema": "ruwac.hosts.v1",
  "hosts": [
    {
      "name": "Example node",
      "hostname": "192.0.2.10",
      "port": 22,
      "username": "operator",
      "auth": "PHONE_KEY"
    }
  ]
}
```

SwiftUI owns local navigation and selection. On iPad the Hosts list can sit beside the selected host. On iPhone the same flow uses stacked navigation. The typed protocol v0 client uses a fixture or a saved-host transport. The SSH transport accepts `session.list` with empty parameters and `window.list` or `pane.list` with one valid session ID. It accepts `pane.capture` for one pane ID, 200 lines and the active buffer. It submits JSON over stdin to the saved Linux `ruwac [--socket …] request` command, which forwards to the existing same-UID Unix socket. The command receives a quoted executable and socket, and stdout is bounded and checked for response correlation. Each request uses a dedicated exec channel under the authenticated SSH connection. Explicit reconnect asks for credentials again. Discovery stays read-only. Only the terminal screen enables the bounded input methods.

Android 0.2.14 reuses existing daemons and offers a Sessions picker. The iOS saved terminal can switch among the host’s existing sessions, windows and panes. It keeps each visited pane’s output and draft while the terminal is open. The picker uses read-only discovery over the active connection and the pane’s resolved socket. When the daemon supports revision subscriptions, the iOS client opens a dedicated channel and refreshes bounded snapshots on that same socket. It falls back to polling if the subscription is unavailable. Reviewed thread navigation keeps the socket selected before confirmation.

SwiftNIO SSH negotiates Ed25519 or NIST ECDSA host keys. A saved pin has to
match the negotiated key. An imported RSA fingerprint or a fingerprint for a
different key on the same server will be refused.

- The daemon frame is a 4-byte unsigned big-endian length followed by 1–1,048,576 UTF-8 JSON bytes. The response has protocol `version: 0`, the sent `id`, and exactly one of `result` or `error`. Errors carry `code` and `message`.
- `session.list` takes `{}` and returns an array. `window.list` and `pane.list` take `session` and return arrays. Windows carry their ordered pane IDs. Panes carry their owning `window` and `ended` status. The reads can race with pane closure or movement. The app joins by pane ID and owning window, keeps the window and pane order from `window.list`, and omits windows with zero matching panes. A stale session tells the user to return to the session list and refresh it.
- `pane.capture` takes the opaque `pane` ID plus bounded `lines` and supports an active or primary buffer and plain or ANSI format. The terminal view requests the active buffer with `format: "ansi"`, then checks the returned pane, buffer and format. If an older engine returns plain text or omits the format it remains readable. If the engine rejects the selector with `INVALID_PARAMS`, iOS repeats the same bounded read once with the selector omitted. Linux uses a 64 KiB limit for ANSI and may return unstyled text from ended/checkpoint history.
- iOS interprets the SGR styling emitted by Linux and discards other control sequences. Both the plain-text toggle and fullscreen use the same captured snapshot. Capture and presentation leave terminal attachments, focus, sizing and process state untouched. Rust fixtures exercise framed request correlation, live pane capture and ended history. Native fixtures use synthetic v0 messages.

### Protocol delta through 0.4.85

- The framing implementation, daemon request loop, and protocol v0 documentation are byte-identical to 0.4.81. `window.list`, `pane.list`, and `pane.capture` have identical handlers. The only change to `session.list` is the additive `size_policy` field. The current Swift decoder consumes `id` and `name`, so the new field requires no change to the snapshot client. This is a source comparison. Live transport compatibility still needs an isolated daemon test.
- `controller_owned_sizing: 1` adds opt-in `controller_owned` sessions and `session.size`, `session.sizeClaim`, and `session.sizeRelease`. Attachments begin as viewers in these sessions. Shared geometry changes require explicit control and the current generation. A future iOS renderer should attach as a non-sizing viewer and preserve the server grid. Reconnect should preserve the exact engine and opaque IDs. The newer CLI can list sessions across multiple engines and flag duplicate names, while the daemon RPC addresses one engine.
- `pane.clipboard` and render metadata expose an OSC 52 clipboard offer by serial. The desktop fetches it behind a user gesture. A future iOS client should preserve that consent boundary. `client.render` also accepts `links: true` for link metadata. The current client reads plain text snapshots. Ctrl+S flow control for new PTYs and the desktop shortcut changes do not change the wire format.

## License and release gates

The Android app declares GPLv3 and preserves distinct OpenVPN and Apache-2.0 installer notices in `THIRD_PARTY_NOTICES.md`. The Linux workspace declares Apache-2.0. The iOS implementation uses original Swift and SSH dependencies from Apple, pinned in `Package.resolved`, including [SwiftNIO SSH 0.15.2](https://github.com/apple/swift-nio-ssh/tree/0.15.2) and [SwiftNIO 2.105.2](https://github.com/apple/swift-nio/tree/2.105.2). Their source license is Apache-2.0. Paramiko is used only in the local test fixture. Review transitive notices and Apple distribution eligibility before release. The Linux security assessment documents an unsuppressed RSA issue in its desktop dependency graph, which the iOS app does not use.

Before distribution, qualify the release checkout and its committed candidate receipt, confirm the independent iOS version projection and intended Git authority, register the bundle ID, verify the signing identity and profile, and confirm the App Store Connect record. Pinned SSH is exercised against an isolated server in simulators. Physical-device networking and live-host interoperability remain separate acceptance work.

| Install target | Distribution path |
| --- | --- |
| macOS desktop client | Build a Mac-native `.app`, sign it with Developer ID and notarize it. Host the versioned archive and expose it through a [Homebrew tap](https://docs.brew.sh/How-to-Create-and-Maintain-a-Tap) as a [cask](https://docs.brew.sh/Cask-Cookbook). A command-line-only Mac build could use a formula. |
| iPhone, iPad, and compatible Apple silicon Macs | Release RUWAC.iOS through App Store Connect and verify [Apple silicon Mac availability](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-of-iphone-and-ipad-apps-on-macs-with-apple-silicon) if offering the iPad interface on Mac. |
| Fedora | Use the shared `zvegelj/apps` COPR repository for `ruwac` and `ruwac-desktop`, installed through [DNF](https://developer.fedoraproject.org/deployment/copr/copr-cli.html). |
| Android | Retain the existing hosted APK path for direct downloads. A store release uses a signed Android App Bundle in [Google Play Console](https://support.google.com/googleplay/android-developer/answer/9859152). |

## Simulator evidence

The first candidate targets iOS 17 and uses development metadata `0.0.1` / `1`. The repaired local 0rig 0.4.17 overlay bootstrapped `/app/RUWAC.iOS` on its initial Git branch. The candidate and protected memory receipts verified. `0rig ios test` generated the Xcode project and built the app with Xcode 27.2 using simulator-local ad hoc signing.

| iOS 26.5 simulator | Protocol tests | UI tests | Result bundle under `/app/RUWAC.iOS/.artifacts/TestResults` |
| --- | --- | --- | --- |
| iPhone 17 Pro | 5 passed | 2 passed | `20261128T181747Z.xcresult` |
| iPad Pro 13-inch (M5) | 5 passed | 2 passed | `20261128T181846Z.xcresult` |

The terminal snapshot update passed through `0rig ios test` in
`/app/app.RUWAC.iOS` on 2026-11-28. The protocol and rendering fixtures cover
ANSI styles and Unicode, legacy plain responses, an unsupported format selector
and response correlation. The UI suite covers color toggling and fullscreen
round-tripping on the selected pane, saved output, and host retry and empty states.

| iOS 26.5 simulator | Protocol and rendering tests | UI tests | Result bundle under `/app/app.RUWAC.iOS/.artifacts/TestResults` |
| --- | --- | --- | --- |
| iPhone 17 Pro | 10 passed | 3 passed | `20261128T221623Z.xcresult` |
| iPad Pro 13-inch (M5) | 10 passed | 3 passed | `20261128T221729Z.xcresult` |

The host catalog update passed through `0rig ios test` in `/app/app.RUWAC.iOS`
on 2026-11-29. Unit tests cover strict parsing, duplicate and ambiguous
matches, correction approval, stale review rejection and atomic persistence.
UI tests open and cancel the native Files picker and use synthetic JSON files
to test review, cancellation and approval. Add Host validation and persistence
after relaunch are also covered on both device families.

| iOS 26.5 simulator | Unit tests | UI tests | Result bundle under `/app/app.RUWAC.iOS/.artifacts/TestResults` |
| --- | --- | --- | --- |
| iPhone 17 Pro | 16 passed | 6 passed | `20261128T232014Z.xcresult` |
| iPad Pro 13-inch (M5) | 16 passed | 6 passed | `20261128T232211Z.xcresult` |

### Isolated SSH fixture

In `/app/app.RUWAC.iOS`, provision the fixture environment once and start a
fresh server in an unused private state directory.

```sh
python3 -m venv .artifacts/ssh-fixture/venv
.artifacts/ssh-fixture/venv/bin/python -m pip install 'paramiko==4.0.0'
.artifacts/ssh-fixture/venv/bin/python tests/ssh_discovery_fixture.py .artifacts/ssh-fixture/run-local
```

From the edit root, launch the shared test controller with the fixture manifest
in the runner environment. Specify the iPhone and iPad destinations in separate
runs with `IOS_TEST_DESTINATION`.

```sh
fixture=/app/app.RUWAC.iOS/.artifacts/ssh-fixture/run-local/manifest.json
TEST_RUNNER_RUWAC_SSH_FIXTURE="$(cat "$fixture")" 0rig ios test
```

The fixture binds to loopback, uses per-run keys and credentials, validates
the exec request and accepts discovery RPCs plus bounded `pane.capture`. Its
audit records authentication and request types without credentials. Stop the
fixture when the runs finish and discard its private manifest.

On 2026-11-29, the Xcode 27.2 simulator suites verified Ed25519 and password
authentication, first-use confirmation, changed-key refusal, reply correlation
and the output cap. The fixture recorded eight `session.list` requests across
both runs and zero authentication attempts for the wrong-pin test account.

| iOS 26.5 simulator | Unit and transport tests | UI tests | Result bundle under `/app/app.RUWAC.iOS/.artifacts/TestResults` |
| --- | --- | --- | --- |
| iPhone 17 Pro | 19 passed | 8 passed | `20261129T005358Z.xcresult` |
| iPad Pro 13-inch (M5) | 19 passed | 8 passed | `20261129T005646Z.xcresult` |

The window and pane discovery update passed the fixture and UI suites on both
simulators on 2026-11-29. Tests covered window and pane ordering, ended status,
moved or removed panes, stale sessions, and requests outside the discovery
scope. The final runs sent 20 requests across the three discovery methods.
The fixture recorded zero authentication attempts for the changed-key case.

| iOS 26.5 simulator | Unit and transport tests | UI tests | Result bundle under `/app/app.RUWAC.iOS/.artifacts` |
| --- | --- | --- | --- |
| iPhone 17 Pro | 20 passed | 8 passed | `TestResults/20261129T091352Z.xcresult` |
| iPad Pro 13-inch (M5) | 20 passed | 8 passed | `WindowPane-iPad/TestResults/20261129T091408Z.xcresult` |

Saved-host pane output passed on both simulators on 2026-11-30. The fixture
covered ANSI capture, legacy plain-text fallback, stale and mismatched panes,
and the active-buffer line limit. The UI tests opened a running pane and
verified that refreshing its snapshot preserved the color preference. The
acknowledged SSH requests were limited to discovery and capture.

| iOS 26.5 simulator | Unit and transport tests | UI tests | Result bundle under `/app/app.RUWAC.iOS/.artifacts` |
| --- | --- | --- | --- |
| iPhone 17 Pro | 21 passed | 8 passed | `TestResults/20261130T010007Z.xcresult` |
| iPad Pro 13-inch (M5) | 21 passed | 8 passed | `WindowPane-iPad/TestResults/20261130T010315Z.xcresult` |

After both simulator runs complete successfully, check the two result bundles
before recording SSH fixture qualification. Run from the repository root.

```sh
python3 ops/verify_fixture_results.py --iphone phone.xcresult --ipad tablet.xcresult
```

Run the verifier from the checkout being qualified. Each device family must report one pass for each case declared in SavedSSHTransportTests and SSHDiscoveryNavigationTests. A skipped case, a missing pass, or a bundle from the wrong family fails the check. Real-daemon interoperability and physical-device operation require separate evidence.

On an assigned Mac with Xcode, XcodeGen, and the Python SSH fixture dependencies installed, run both simulator lanes from the reviewed Git commit. Provide the UDIDs of an available iPhone and iPad and a new private evidence directory.

```sh
python3 ops/verify-simulators.py .artifacts/cockpit-run --commit "$(git rev-parse HEAD)" --iphone "$PHONE_UDID" --ipad "$TABLET_UDID"
```

The runner extracts the commit, checks the generated package lock, starts an independent loopback fixture for each lane, and records the Xcode results, hashes, device identity and required case passes in `receipt.json`. A failed run preserves the available evidence.

Both simulator lanes require one pass per named XCTest and Swift Testing case in the reviewed unit and UI targets. The summary totals must agree with the reported case list. The runner recognizes the project’s current one-suite-per-file layout and zero-argument test declarations. Extend source discovery when adding a different declaration layout. The standalone fixture verifier checks the SSH fixture suites.

For an offline review inside a checkout, use the authorized runner’s
`receipt.json` and the four hash-matched simulator reports
`iphone-summary.json`, `iphone-tests.json`, `ipad-summary.json`, and
`ipad-tests.json`. Use the reviewed commit and the assigned device UDIDs.

```sh
python3 ops/verify-simulators.py .artifacts/cockpit-run --verify-receipt --commit "$REVIEWED_COMMIT" --iphone "$PHONE_UDID" --ipad "$TABLET_UDID"
```

Offline review verifies the reported passes, source tree, dependency lock and
simulator identities. Establish the origin of the exported evidence with the
runner owner. Keep its original Xcode logs and result bundles with the run.
