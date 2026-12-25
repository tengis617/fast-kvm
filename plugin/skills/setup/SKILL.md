---
name: setup
description: Gets the fast-kvm Mac app installed, connected to a GL.iNet KVM, and open to Claude. Use when the user wants to start using fast-kvm, when the kvm tools are missing or failed to connect, or when a kvm tool says fast-kvm isn't reachable or isn't connected.
---

# Set up fast-kvm

Go through these in order and skip what is already done. If the `status` tool of the `kvm` server exists, call it
first: "Connected to" means setup is finished.

## 1. The app

```sh
"${CLAUDE_PLUGIN_ROOT}/scripts/mcp.sh" --find
```

If this prints a path, the app is installed: run `open` on that path and go to step 2.

Otherwise it has to be built. There is no download yet. It needs macOS 15, Xcode, and XcodeGen
(`xcodegen --version`). Tell the user what is missing and let them agree before you install anything. Ask where to
keep the source, then:

```sh
git clone https://github.com/tengis617/fast-kvm.git
cd fast-kvm
make run
```

`make run` builds the app and opens it. The app runs from `build/` in that folder, so the folder has to stay.

## 2. The user connects

Only the user can do these. Ask for them together, then wait:

1. Pick the KVM, or type its address, and sign in. The first time, compare the certificate fingerprint and trust it.
   If macOS asks about devices on the local network, allow it.
2. Turn on **Remote > Allow MCP Control** in the menu bar. It is off by default.

Never ask for the KVM password and never type it. The tools go through the open app and don't need it.

Tell the user what the switch means: while it is on, any program running as them on this Mac can see and work the
remote computer.

## 3. The tools

If the `kvm` tools are missing, the server started before the app existed. Ask the user to run `/mcp` and reconnect
`kvm`, or to start a new session.

Then call `status`, take one `screenshot`, and say what is on the remote screen. Send no input yet.

## When it still fails

| Message | Cause |
|---|---|
| fast-kvm isn't reachable | The app is closed, or Allow MCP Control is off |
| open but not connected | The user still has to sign in to the KVM |
| The user is controlling the remote computer | They press ⌃⌥esc, or switch to another window |
| No HDMI signal | The remote computer is off or asleep, or its cable is loose |
| relative mode | The KVM's mouse has to be set to absolute. Keys still work |
