## IPA release handoff

Use the iOS iteration tag and exact commit approved by the shared 0rig release
controller. The verifier checks the tagged project's Apple marketing version.
The app keeps its registered bundle ID
`com.pzb.ruwac.ios` and increments the build independently of the slot.

Check the approved local tag and its public GitHub identity before exporting an
archive. An unpublished approved tag is accepted. A public tag must point to
the same commit.

```sh
python3 -B ops/verify-ipa.py --source-only --tag "$APPROVED_TAG" \
  --source-commit "$APPROVED_COMMIT" --previous-build "$PREVIOUS_BUILD"
```

On an authorized Apple runner, keep the simulator results for iPhone and iPad
with their Xcode versions, result bundles and source receipt. Export a signed
device IPA from the reviewed archive. Use Xcode's local export destination and
keep the reviewed version and build numbers when exporting. Record the highest
previous App Store Connect build used for the allocation, then run:

```sh
python3 -B ops/verify-ipa.py "$IPA" --tag "$APPROVED_TAG" \
  --source-commit "$APPROVED_COMMIT" --previous-build "$PREVIOUS_BUILD" \
  --team-id "$APPROVED_APPLE_TEAM" > "$IPA_RECEIPT"
```

Signed verification repeats the public Git tag check. It verifies the tag projection, IPA metadata and hash, device
executable slices and their deployment targets and SDK versions, Apple distribution signature, embedded profile,
application identifier, signer certificate and expiration. The receipt pairs
the IPA with its declared tagged source and dependency lock. Keep the archive
build log as the provenance for that pairing. `--metadata-only` supports
fixture checks on Linux and marks signing as unchecked.

TestFlight is a distinct upload and processing run on the authorized Apple
account. Keep the processed build ID and status, tester installation on iPhone
and iPad, distribution group, and export-compliance result with the signed IPA
receipt. Obtain upload approval separately from candidate review. The local
verifier uses no App Store Connect credential and performs no upload.

## Physical dictation and playback with the SSH fixture

Install the indicated RUWAC build from internal TestFlight. Connect a test Mac
and one physical device to the same private Wi-Fi. Identify the IPv4 addresses
of the Mac and that device. Run the existing synthetic SSH responder from the
checkout with the acceptance dependencies installed, including Paramiko.

```sh
FIXTURE_PARENT=$(mktemp -d)
python3 -B tests/ssh_discovery_fixture.py "$FIXTURE_PARENT/run" \
  --physical-device "$MAC_WIFI_IP" "$DEVICE_WIFI_IP"
```

Open `physical-host.json` from the generated `run` directory in Files on the
test device. Use **Import JSON**, check the pin against the local fixture
manifest and approve the host. The generated JSON contains the pin and SSH
route. Read the generated password from the local `manifest.json` and enter it
when connecting. Allow local network access if iOS prompts. The listener
accepts the specified device IP and uses synthetic panes.

Open session **a** and select its running pane. Dictate a known test phrase and
review the transcript. Switch to the other pane before approving and confirm
the transcript stays with the original pane. Return, use **Add to Draft**, and
confirm it appends without sending.

In **Terminal options**, choose **Read output** (**Read recent output** on
build 27). Confirm the fixture output plays, then switch panes while playback
is active and confirm it stops. On a device that supports sustained on-device
recognition, repeat dictation for 60–90 seconds with natural pauses and check
that both the first and last phrases appear. Start another recording and put
RUWAC in the background. Return and confirm the recording stopped.

Verify the successful connection and absence of terminal input in the local
fixture audit. The check returns `true` when the expected sign-in occurred and
neither pane received an input request.

```sh
jq -es 'any(.[]; .event == "password" and .username == "picker-ui" and .accepted) and
        all(.[]; .method != "pane.sendText" and .method != "pane.sendKey")' \
  "$FIXTURE_PARENT/run/audit.jsonl"
```

Repeat with a new fixture on the other device. Record the build number, device
family, iOS version, microphone permission behavior, transcript and playback
results, and audit result. Share the result in TestFlight feedback. Stop the
local responder when the check is complete.

- [App Store Connect upload requirements](https://developer.apple.com/news/upcoming-requirements/)
- [Apple distribution and TestFlight workflow](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases)
- [Provisioning profile structure](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)
