# fast-kvm

A native macOS client for GL.iNet KVMs (GL-RM1 and relatives), built for the lowest latency.

It skips WebRTC. Video comes over the KVM's Direct stream, which GL.iNet describes as its lowest-latency
mode, and goes from the socket to the hardware decoder to the screen with no jitter buffer.

```
/api/media/ws ─ NWConnection ─ Annex B ─ VideoToolbox ─ newest-frame slot ─ Metal
/api/ws       ─ keyboard, mouse, device state (its own socket, so input never waits behind video)
```

## Run

Needs macOS 15 and [XcodeGen](https://github.com/yonaskolb/XcodeGen). Built with Xcode 27.2; older versions
are untested. The tests also need [uv](https://docs.astral.sh/uv/) and ffmpeg.

```sh
make run
```

The KVM has a self-signed certificate, so the first connection shows its fingerprint and asks before
sending your password. If the certificate later changes, fast-kvm stops and says so.

- Click the picture to take control. **⌃⌥esc** gives the keyboard back.
- Move to the strip above the picture for controls. Nothing covers the remote screen.
- **⌥⌘I** shows live performance numbers.
- **Remote** menu: type the clipboard, ⌃⌥⌦, bitrate, swap ⌘ and ⌃.
- **Capture System Shortcuts** also sends ⌘Tab and ⌘Space. It needs Accessibility permission.
  Builds are ad hoc signed, so macOS may ask again after a rebuild.

## Let an AI use it

fast-kvm is also an MCP server, so tools like Claude Code can see and work the remote computer.

In Claude Code, install the plugin. It adds the server, a guide for setting up, and one for working a computer this way:

```
/plugin install fast-kvm --marketplace tengis617/fast-kvm
```

Then ask Claude to set up fast-kvm. It builds the app if you don't have it, and leaves two things to you: signing in
to your KVM, and turning on **Remote > Allow MCP Control**, which is off by default.

For other tools, the server is the app's own binary, `fast-kvm.app/Contents/MacOS/fast-kvm`, with the argument
`--mcp`. **Remote > Copy MCP Setup Command** gives a Claude Code command that adds only the server, without the plugin.

| Tool | |
|---|---|
| `status` | Whether a KVM is connected and input is welcome |
| `screenshot` | The screen, with a `state_id`, or a close-up of part of it |
| `act` | 1 to 20 actions planned from a `state_id`, then the new screen |
| `wait` | The screen once it stops changing |

Actions are `click`, `move_pointer`, `mouse_down`, `mouse_up`, `drag`, `scroll`, `type_text`, `key_press`, `hotkey`,
`hold_key` and `pause`. A batch is refused whole if any action is invalid, or if the screen has changed where it points
since that screenshot. The design follows the look, act, check loop of the computer controller in
[NVIDIA's NOCA](https://github.com/NVIDIA/NOCA), without the parts that need software on the remote computer.

- Tools go through the open app, so the AI never gets your KVM password.
- You come first. While you have control, the AI can look but not click or type. Taking control stops it midway.
- The strip says **AI in control** while a tool is running.
- While it is allowed, any program running as you can use it, not only the one you set up.

## Why it is fast

- **Newest frame wins.** A decoded frame that hasn't been drawn is replaced, never queued.
- **No copies after decode.** Metal samples the decoder's IOSurface directly.
- **Two drawables, not three.** This halved the time to screen in a window, from about 23 ms.
- **Nagle off**, with video and input marked for priority on Wi-Fi.
- **Mouse pacing.** The first movement goes out at once; the rest merge to 125 Hz. The KVM queues every
  report, so sending more makes the remote pointer trail. Clicks flush pending movement first.
- **Keyframe on demand** after a decode error, so there is no wait for the next one.

## Measure

**Remote > Measure Delay** times input to screen on your real KVM: it moves the remote pointer 30 times and
waits for the picture to show it. It clicks and types nothing, though a remote app may react to hovering. The
remote screen should be still, and the KVM's mouse in absolute mode. `make delay HOST=glkvm.local` does the
same without a window, up to the picture being received.

`make timing HOST=glkvm.local` runs `Tools/kvm_timing.py` on the KVM over SSH and times capture, encode and the
hand-off to the network. It writes nothing there and restarts nothing. Keep fast-kvm connected meanwhile.

`make bench HOST=glkvm.local` times receive and decode without a window.

Apple silicon MacBook Pro, mock KVM on the same Mac, 60 fps at about 20 Mbit/s, 10 s runs:

| | median | 99th percentile |
|---|---|---|
| 1080p H.264, last byte to decoded | 1.96 ms | 2.85 ms |
| 1440p H.265, last byte to decoded | 2.23 ms | 3.19 ms |

Last byte to on screen, 1080p H.264 at 47 fps (which drifts through every position against the display's
refresh), measured in a small test viewer using the same renderer:

| | median | 95th percentile |
|---|---|---|
| Window | 9.5 to 11.2 ms | 20.7 to 24.1 ms |
| Covering the whole screen | 6.3 to 6.9 ms | 12.3 to 12.7 ms |

These numbers leave out the KVM's own capture and encode time and your network.

## Limits

- No audio: the Direct stream has none. Virtual media, power control and cloud access are not built.
- Direct video is off while the KVM is in "WebRTC (Native)" mode. fast-kvm offers to switch it.
- Direct runs over TCP, so a lossy link stalls instead of smearing. WebRTC suits bad networks better.

## Develop

`make test` runs everything against `Tools/mock_kvm.py`, a stand-in KVM with TLS, sign-in, test video and
an input log. `Sources/KVMCore` holds the protocol and decoder; `App` holds the window, renderer and input.

The protocol was read from [gl-inet/glkvm](https://github.com/gl-inet/glkvm); no code was copied from it.

## License

[MIT](LICENSE)
