"""Checks the Claude plugin's launcher against a stand-in app: uv run Tools/test_plugin.py"""

import os
import pathlib
import subprocess
import tempfile

LAUNCHER = pathlib.Path(__file__).parent.parent / "plugin/scripts/mcp.sh"


def launch(app, *arguments):
    return subprocess.run(
        [LAUNCHER, *arguments], input="hello\n", capture_output=True, text=True, timeout=10,
        env={**os.environ, "FAST_KVM_APP": str(app)},
    )


with tempfile.TemporaryDirectory() as folder:
    app = pathlib.Path(folder, "with space", "fast-kvm.app")
    binary = app / "Contents/MacOS/fast-kvm"
    binary.parent.mkdir(parents=True)
    binary.write_text('#!/bin/bash\necho "$@"\ncat\n')
    binary.chmod(0o755)

    # The app must get the launcher's own arguments and standard input, not the list of apps.
    assert launch(app).stdout == "--mcp\nhello\n"
    assert launch(app, "--find").stdout == f"{app}\n"

    missing = launch(pathlib.Path(folder, "missing.app"))
    assert missing.returncode == 1 and not missing.stdout and "isn't on this Mac" in missing.stderr

print("plugin: passed")
