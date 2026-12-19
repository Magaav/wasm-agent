#!/usr/bin/env python3
# test-term-pair-mismatch.py <wa> - a node beside a terminal program of ANOTHER protocol (console-stream-2, phase A).
#
# `wa` opens its console by running the `wa-term` beside it; the two speak one wire protocol
# (rust/wa-term-proto PROTOCOL). An install that replaces one of the two leaves a mismatched pair. Measured on a
# scratch home (14/12): both directions refuse by name (term_protocol_mismatch, both numbers) and the console goes
# on with plain lines - but the refusal was printed TWICE (screen.rs Inner::stop and host.rs input_start) and
# never said what to do. This row runs the given `wa` in a 100x30 pty, beside a stand-in `wa-term` that answers
# every hello with protocol 999 (as the real program does: its own number, then exit 2), and requires:
#   1. the refusal exactly once, by name, with both numbers;
#   2. one line that says what to do (install the pair from one build);
#   3. no hang and no crash: the plain console draws its prompt and is still running;
#   4. the binary states its protocol (`term_protocol=` in --build-info) and the REAL wa-term beside it, when
#      there is one, answers the same number - the pair this build ships is one pair.
# Isolation: a scratch HOME/WASM_AGENT_HOME, a copy (or hard link) of the binary in a scratch dir; nothing else.
import json, os, pty, re, select, shutil, signal, struct, subprocess, sys, tempfile, time
import fcntl, termios

FAKE = """#!/bin/sh
read line
printf '%s\\n' '{"v":999,"ok":{"protocol":999,"program":"wa-term"},"dirty":false}'
echo 'wa-term: term_protocol_mismatch: (stand-in program of protocol 999)' >&2
exit 2
"""

def hello(program):
    out = subprocess.run([program], input=b'{"v":0,"op":"hello","protocol":0,"program":"probe"}\n',
                         capture_output=True, timeout=10).stdout.decode(errors="replace")
    m = re.search(r'"protocol":(\d+)', out)
    return int(m.group(1)) if m else None

def main():
    wa = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.environ["WA_BIN"])
    checks, failed = 0, 0
    def check(ok, what):
        nonlocal checks, failed
        checks += 1
        if not ok: failed += 1
        print(f"  {'ok  ' if ok else 'FAIL'} {what}")

    info = subprocess.run([wa, "--build-info"], capture_output=True, timeout=30).stdout.decode()
    m = re.search(r"^term_protocol=(\d+)$", info, re.M)
    check(m is not None, "--build-info states term_protocol=<n>")
    real = os.path.join(os.path.dirname(wa), "wa-term")
    if m and os.access(real, os.X_OK):
        theirs = hello(real)
        check(theirs == int(m.group(1)), f"the wa-term built beside it answers the same protocol ({theirs} vs {m.group(1)})")

    scratch = tempfile.mkdtemp(prefix="term-pair-", dir=os.path.dirname(wa))
    try:
        bindir, home = os.path.join(scratch, "bin"), os.path.join(scratch, "home")
        os.makedirs(bindir); os.makedirs(home)
        node = os.path.join(bindir, "wa")
        try: os.link(wa, node)
        except OSError: shutil.copy2(wa, node)
        with open(os.path.join(bindir, "wa-term"), "w") as f: f.write(FAKE)
        os.chmod(os.path.join(bindir, "wa-term"), 0o755)
        env = {k: v for k, v in os.environ.items() if k in ("PATH", "LANG", "LC_ALL", "USER", "LOGNAME")}
        env.update(HOME=home, WASM_AGENT_HOME=home, TERM="xterm-256color", TMPDIR="/tmp")
        pid, fd = pty.fork()
        if pid == 0:
            os.execve(node, [node, "chat"], env)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
        buf, status, start = b"", None, time.time()
        # Wait for the PROMPT itself, not a fixed window (14/12: main health at load 32 on 8 cores drew "Welcome"
        # but not yet the prompt inside the old 20 s / 6 s cut, and the row read a slow console as a hung one).
        # 6 s still pass first, so every refusal line the node prints at attach is in the buffer.
        while time.time() - start < 90:
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                try: chunk = os.read(fd, 65536)
                except OSError: chunk = b""
                if not chunk: break
                buf += chunk
            done, st = os.waitpid(pid, os.WNOHANG)
            if done: status = st; break
            if b"Welcome" in buf and "❯".encode() in buf and time.time() - start > 6: break
        alive = status is None
        if alive:
            os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0)
        text = re.sub(rb"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07|\x1b[()][0-9A-B]|\x1b[=>]", b"", buf).decode("utf8", "replace")
        lines = [l.strip() for l in re.split(r"[\r\n]+", text)]
        refusals = [l for l in lines if l.startswith("wa: term_protocol_mismatch")]
        check(len(refusals) == 1, f"the node names the mismatch exactly once ({len(refusals)}: {refusals})")
        check(any("protocol 999" in l and "speaks " in l for l in refusals), "...with both numbers")
        advice = [l for l in lines if l.startswith("wa: ") and "one pair" in l and "wa update" in l]
        check(len(advice) == 1, f"...and says once what to do ({len(advice)})")
        check(alive, "no crash: the console is still running" + ("" if alive else f" (it exited, status {status})"))
        check("Welcome" in text and "❯" in text, "no hang: the plain console drew its prompt")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"test-term-pair-mismatch: {checks} checks, {failed} failed")
    sys.exit(1 if failed else 0)

if __name__ == "__main__":
    main()
