#!/usr/bin/env bash
# test-shell-integration.sh — drive the bash/zsh snippets in a real PTY and
# check OSC 133 A/B/C/D, OSC 7, title, exit statuses and prompt-marker repair.
# Skips cleanly when python3, bash or zsh is unavailable.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DISTRO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
SHELL_DIR="$DISTRO_DIR/packages/a/shell"

if ! command -v python3 >/dev/null 2>&1; then
	echo "skip: python3 not available for PTY shell-integration test"
	exit 0
fi

run_shell_test() {
	local shell=$1 script=$2
	python3 - "$shell" "$script" <<'PY'
import os, pty, select, signal, sys, tempfile, time
from pathlib import Path

shell, script = sys.argv[1], os.path.abspath(sys.argv[2])
tmp = tempfile.mkdtemp(prefix="a-shell-int-")
rc = Path(tmp) / "rc"
shell_name = os.path.basename(shell)
if shell_name == "bash":
    rc.write_text(
        "PS1='BEFORE> '\n"
        f". {script}\n"
        "PS1='AFTER> '\n"   # replaced after sourcing: precmd must repair the B mark
    )
    argv = ["bash", "--noprofile", "--rcfile", str(rc), "-i"]
    env = dict(os.environ, TERM="xterm-ghostty")
elif shell_name == "zsh":
    (Path(tmp) / ".zshrc").write_text(
        "PROMPT='Z-BEFORE> '\n"
        f". {script}\n"
        "PROMPT='Z-AFTER> '\n"  # prompt theme replacement after sourcing
    )
    argv = ["zsh", "-i"]
    env = dict(os.environ, TERM="xterm-ghostty", ZDOTDIR=tmp)
else:
    raise SystemExit(f"unsupported shell {shell_name}")

pid, fd = pty.fork()
if pid == 0:
    os.execvpe(shell, argv, env)
out = b""
def read_for(sec):
    global out
    end = time.time() + sec
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            out += data
read_for(1.0)
os.write(fd, b'printf "hello\\n"\n'); read_for(0.5)
os.write(fd, b'false\n'); read_for(0.5)
os.write(fd, b'exit\n'); read_for(0.3)
try:
    os.kill(pid, signal.SIGKILL)
except ProcessLookupError:
    pass
try:
    os.waitpid(pid, 0)
except ChildProcessError:
    pass

errors = []
def need(cond, msg):
    if not cond:
        errors.append(f"{shell_name}: {msg}")
need(out.count(b"\x1b]133;A\x07") >= 2, "missing OSC 133 A prompt-start marks")
need(out.count(b"\x1b]133;B\x07") >= 2, "missing OSC 133 B prompt-end marks (prompt repair failed?)")
need(out.count(b"\x1b]133;C\x07") >= 2, "missing OSC 133 C command-start marks")
need(b"\x1b]133;D;0\x07" in out, "missing OSC 133 D;0")
need(b"\x1b]133;D;1\x07" in out, "missing OSC 133 D;1 for failed command")
need(b"\x1b]7;file://" in out, "missing OSC 7 cwd")
need(b"\x1b]0;" in out, "missing OSC 0 title")
need(b"%23/" not in out, "OSC 7 URL starts with a stray %23")
need(b"AFTER> \x1b]133;B\x07" in out or b"Z-AFTER> \x1b]133;B\x07" in out,
     "prompt-end marker not attached to the final prompt")
need(b"\x01" not in out and b"\x02" not in out, "literal SOH/STX control bytes emitted")
need(b"hello" in out, "command output missing")
if errors:
    print("\n".join(errors), file=sys.stderr)
    print("captured:", repr(out[:1000]), file=sys.stderr)
    raise SystemExit(1)
PY
}

if command -v bash >/dev/null 2>&1; then
	run_shell_test "$(command -v bash)" "$SHELL_DIR/a.bash"
	echo "bash integration ok"
fi
if command -v zsh >/dev/null 2>&1; then
	run_shell_test "$(command -v zsh)" "$SHELL_DIR/a.zsh"
	echo "zsh integration ok"
fi
