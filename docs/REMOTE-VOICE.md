# Native remote voice on iPhone and iPad

Linux RUWAC `0.6.0` introduced opt-in bidirectional voice for Codex and Claude
Code over verified SSH. In the current `0.6.13` reference, the published
acceptance record includes the signed `0.6.12` desktop passing generated audio
in both directions on an isolated Linux audio graph. It covers device loss and
cleanup on disconnect. Physical microphone and speaker tests and signed-in
provider voice are still open. [Linux remote voice specification](https://github.com/w3fans/RUWAC/blob/v0.6.13/spec/RUWAC_REMOTE_VOICE.md) · [Published Linux acceptance](https://github.com/w3fans/RUWAC/blob/v0.6.13/spec/RUWAC_ACCEPTANCE_STATUS.md)

## Transport compatibility

Linux Desktop creates a private PipeWire graph and uses OpenSSH to forward its PulseAudio Unix socket to an agent-specific endpoint. The Linux launch helper configures one new agent process to use that endpoint. It holds a private directory lock and retires the socket when sharing stops. Existing agent processes keep their launch environment. [Linux SSH transport](https://github.com/w3fans/RUWAC/blob/v0.6.13/ruwac/desktop/src/ssh_transport.rs) · [Linux launch helper](https://github.com/w3fans/RUWAC/blob/v0.6.13/scripts/remote-agent.py)

The pinned SwiftNIO SSH dependency exposes session channels and TCP forwarding. The Linux route uses OpenSSH Unix-socket forwarding. An iOS adaptation needs both a compatible media channel and a way to expose per-agent audio devices on Linux. A TCP listener would still require an audio broker and agent-ownership checks. [SwiftNIO SSH channel and forwarding interfaces](https://github.com/apple/swift-nio-ssh/blob/0.15.2/Sources/NIOSSH/Docs.docc/index.md)

A native adaptation can use `AVAudioEngine` and a foreground playback-and-recording audio session on iPhone and iPad. A Linux-side broker would expose the existing process-scoped audio devices and bridge bounded PCM in both directions. The app can open one dedicated session channel under the same authenticated and pinned SSH connection. A capabilities check must establish that the exact engine and selected agent launch support the broker before presenting audio-sharing controls. [Apple AVAudioEngine](https://developer.apple.com/documentation/avfaudio/avaudioengine) · [Apple playback and recording category](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/playandrecord)

## Consent and acceptance

Require an explicit audio-sharing action with visible microphone status. Bind the share to the selected host, socket, session, window, pane, and foreground process. Close the audio channel and discard its queues on stop, a route or process change, leaving the foreground, an audio interruption, or SSH loss. Require fresh consent after reconnect. Keep terminal input and output available during audio interruption and preserve the running agent. [Apple audio interruption notification](https://developer.apple.com/documentation/avfaudio/avaudiosession/interruptionnotification)

First qualify a Linux broker and iOS channel with generated bidirectional audio, format conversion, bounded playback, and revocation. Then test native Codex and Claude controls independently with physical iPhone and iPad microphones. Record provider eligibility, playback through the selected output route, and behavior after a tab switch or reconnect. Qualify on-device dictation and Read Aloud through their own permission and pane-binding tests.
