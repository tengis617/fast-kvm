#!/bin/bash
# Starts the MCP server inside the fast-kvm app. With --find, only prints which app that is.
# Set FAST_KVM_APP to choose one.
id=dev.tengis.fast-kvm

find_app() {
    if [ -n "$FAST_KVM_APP" ]; then
        echo "$FAST_KVM_APP"
        return
    fi
    # The open app comes first, so the server and the app are the same version.
    lsappinfo info -only bundlepath "$(lsappinfo find bundleID=$id)" 2>/dev/null | sed -n 's/^"LSBundlePath"="\(.*\)"$/\1/p'
    echo "/Applications/fast-kvm.app"
    echo "$HOME/Applications/fast-kvm.app"
    # A build from source can be anywhere.
    mdfind "kMDItemCFBundleIdentifier == '$id'" 2>/dev/null
}

# The list comes in on 3, because standard input belongs to the MCP server.
while IFS= read -r app <&3; do
    binary="$app/Contents/MacOS/fast-kvm"
    [ -x "$binary" ] || continue
    if [ "$1" = --find ]; then
        echo "$app"
        exit 0
    fi
    exec "$binary" --mcp 3<&-
done 3< <(find_app)

echo "The fast-kvm app isn't on this Mac. Build it from https://github.com/tengis617/fast-kvm, then reconnect." >&2
exit 1
