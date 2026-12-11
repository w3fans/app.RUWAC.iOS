# Changelog

## Unreleased

- Review a private VPN profile, connect through a native packet tunnel, and set automatic VPN behavior for multiple home Wi-Fi names.
- Open VPN settings and see or change the connection status from Hosts.

## v0.2.17i19 - 2026-12-11 - ios
- Open terminal options in a sheet so Read Output can be selected reliably on iPhone and iPad.
- Resume verified Codex threads whose index omits source metadata by checking the first record of the indexed rollout.

## v0.2.17i18 - 2026-12-06 - ios
- Check available Fedora CLI and desktop package updates over pinned SSH without requesting installation. Managed hosts use the installed updater to check their configured repository.

## v0.2.17i17 - 2026-12-06 - ios
- Focus the secure SSH password field when the sign-in sheet opens on iPhone and iPad.
- Read the full visible terminal snapshot and stop live playback if the verified foreground process changes.
- Preserve the paused terminal viewport when switching between inline and fullscreen on iOS 17 and later.
- Continue on-device dictation across completed phrases when using the fallback speech recognizer.
- Search saved hosts by name, address, or group.

## v0.2.17i16 - 2026-12-04 - ios
- Review a Fedora source build when the current release has no testing bundle and the host has the required build tools.
- Open Terminal Key Confirmations from About and Support before connecting to a host.
- Require an explicitly resolved or saved daemon socket before terminal input. Keep output available if the socket cannot be resolved.
- Keep a restarted dictation session independent of callbacks from earlier attempts.
- Preserve terminal conceal and colors in colon-delimited SGR sequences.
- Verify every registered iPhone and iPad test in the exported acceptance reports and exercise the current Linux engine with pinned SSH.

## v0.2.17i15 - 2026-12-04 - ios
- Keep the same paused terminal output in view when switching between inline and fullscreen on iOS 18 and later.

## v0.2.17i14 - 2026-12-03 - ios
- Review and build the exact Fedora 44 source release on a compatible x86-64 or ARM64 host when the signed bundle route is unavailable. Reuse the official non-root installer and keep running terminals open.

## v0.2.17i13 - 2026-12-03 - ios
- Review and install the signed Fedora 44 per-user bundle over pinned SSH without sudo. Keep an existing desktop installation and running terminal engines.

## v0.2.17i12 - 2026-12-03 - ios
- Inspect the exact Debian package commit and SHA-256 before granting APT permission. Verify provenance with an isolated GitHub CLI configuration that leaves the SSH account’s GitHub credentials out of verification.
- Combine provider, machine and session terms in Agents search. Return from fullscreen to the dashboard that opened the selected pane and keep its draft.

## v0.2.17i11 - 2026-12-03 - ios
- Review recent local iOS crash and hang summaries before copying diagnostics or sharing feedback. On supported iOS versions the summary also covers memory-pressure reports.
- Retry a pane read or choose a different session when the SSH connection is still available. Keep drafts and disable terminal input until the target is verified again.
- Choose from the six RUWAC terminal palettes or follow the device appearance.

## v0.2.17i10 - 2026-12-03 - ios
- Name and copy the phone SSH public key while preserving existing machine authorization.

## v0.2.17i9 - 2026-12-03 - ios
- Review the installed RUWAC updater before maintenance on supported Fedora hosts. Keep running terminals on their existing engine.
- Keep PNG approval visible while reviewing the selected agent and the image preview.

## v0.2.17i8 - 2026-12-03 - ios
- Tap recognized Codex and Claude choices directly in inline and fullscreen output. Review the selected row before sending Enter.

## v0.2.17i7 - 2026-12-03 - ios
- Review terminal input and provider shortcuts in native sheets. Switch fullscreen or ordinary terminal windows and open saved threads while keeping each pane draft.
- Verify the reviewed Debian release artifact and workflow attestation before installing or updating RUWAC with APT.

## v0.2.17i6 - 2026-12-03 - ios
- Review the exact SSH account and socket before starting an installed RUWAC daemon. Open an available terminal using Android’s existing-session preference. On an empty engine, review opening the first Codex session. An existing session takes precedence.

## v0.2.17i5 - 2026-12-03 - ios
- Preserve unconfirmed terminal delivery across app relaunch. Check the same pinned pane before sending again, with no automatic retry.

## v0.2.17i4 - 2026-12-03 - ios
- Disconnect SSH from the terminal while keeping its last output and draft. Reconnect from fullscreen when ready.
- Keep reviewed PNGs in per-pane drafts and attach them only after Send is confirmed. Hold text and Enter until the remote draft shows the image.

## v0.2.17i3 - 2026-12-02 - ios
- Keep fullscreen open when choosing another terminal from Sessions. Cancel returns to the original pane, and each pane keeps its own draft.

## v0.2.17i2 - 2026-12-02 - ios
- Review drafts, dictate, and use the existing reviewed send controls without leaving fullscreen. Scrolling back pauses automatic following for the selected pane.

## v0.2.17i1 - 2026-12-02 - ios
- Port Android 0.2.17 terminal behavior with recent provider results, reviewed shell windows, shared Fedora package maintenance, and Apple on-device long-form dictation.
- Move the exact foreground provider highlight and review the selected prompt before pressing Enter.
- Include connection and audio permission status in reviewable diagnostics.

## v0.2.15i5 - 2026-12-02 - ios
- Make host switches reliable after closing the chooser. Add configurable terminal key confirmations, device key enrollment, opt-in SSH passwords in Keychain, and reviewable feedback.

## v0.2.15i4 - 2026-12-02 - ios
- Keep independent saved-host workspaces and drafts, browse searchable agents, open reviewed provider pickers, and attach reviewed PNGs to a provider draft.

## v0.2.15i3 - 2026-12-02 - ios
- Reuse verified SSH connections and bind terminal input, live events, and reviewed thread resume to the observed RUWAC socket.

## v0.2.15i2 - 2026-12-02 - ios
- Package on-device terminal dictation for internal TestFlight. Physical microphone verification is pending.

## v0.2.15i1 - 2026-12-01 - ios
- Dictate on device, review the transcript, and append it to the correct terminal draft after rechecking the live foreground process.

## v0.2.14i5 - 2026-12-01 - ios
- Read recent terminal output aloud from the terminal options. Keep concealed ANSI text masked or silent.
- Switch existing sessions and windows directly from a saved terminal, with cached output and a separate draft for each pane.

## v0.2.14i4 - 2026-12-01 - ios
- Refresh pane output in fullscreen without restarting automatic polling.
- Edit or remove saved hosts, and verify a pinned SSH route before signing in.
- Recheck the reviewed foreground folder before sending terminal input.
- Record exact-source iPhone and iPad results with isolated SSH fixtures and final bundle checksums.
- Recheck the reviewed project folder before opening or reusing a saved Codex or Claude thread.
- Add reviewed paste without Enter, preserve the draft if delivery is uncertain, and show when Enter was withheld.

## v0.2.14i3 - 2026-12-01 - ios
- Require import review when a saved host changes to a byte-distinct RUWAC socket. Clear that host’s SSH pin after approval.
- Preserve saved Claude and Codex thread metadata across scan boundaries and tolerate a missing Codex title index.
- Add signed IPA verification and isolated SSH and Linux PTY regression checks.

- Added Codex and Claude saved-thread search and explicit resume to a separate terminal over pinned SSH.

- Added confirmed terminal text and Enter, foreground auto-refresh, and reconnect with the draft preserved for saved hosts.

## v0.2.14i2 - 2026-11-30 - ios
- Added the RUWAC app icon for iPhone, iPad, and TestFlight using the Android app's terminal artwork.

## v0.2.14i1 - 2026-11-30 - ios
- Added read-only pane snapshots for saved hosts, with manual refresh and
  fullscreen viewing over pinned SSH.
- Added read-only window and pane discovery for saved hosts. Session inventory
  shows running and ended panes in server order over pinned SSH.
- Added pinned SSH session discovery for saved hosts, with first-use fingerprint
  verification, password or device-key authentication, and a read-only session list.
- Added local host setup and a Files-based JSON import review with duplicate
  detection and explicit approval for corrected connection details.
- Added default terminal colors, a plain-text toggle and a fullscreen snapshot
  viewer for iPhone and iPad. Older engines and saved plain output remain readable.
- Split the editable Apple sources into `app.RUWAC.iOS` and `RUWAC.mOS`.
- Added a separate native macOS client with RUWAC terminal sessions, remote file
  downloads, Web Preview, and a handoff to an installed Remote Desktop client.
- Compared the Fedora 0.4.85 protocol with the iOS client's snapshot calls.
- Provisioned the local development checkout and passed the protocol and navigation
  suites on iPhone 17 Pro and iPad Pro 13-inch simulators.
- Added a fixture-backed iPhone and iPad app for browsing hosts, sessions, windows,
  and read-only pane snapshots, including saved output and connection retries.
- Added a protocol v0 read client with framed replies and local contract fixtures.
- Created the native project scaffold and separate Linux and Android reference intake.
