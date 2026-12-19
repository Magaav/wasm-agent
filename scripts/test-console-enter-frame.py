#!/usr/bin/env python3
# THE LINE IS ON SCREEN IN THE FIRST FRAME AFTER ENTER, AND EVERY FRAME IS ONE SYNCHRONIZED UPDATE
# (mission console-stream, phases 1 and 2).
#
# Victor, 08/12: "right after we send some prompt we get a quick broken frame that hangs a bit followed
# by a correct state". Measured on 13/12: the first three writes after Enter did not contain the line
# (it arrived in the fourth, when the interpreter took it), and 96% of the bytes reached the terminal
# outside any synchronized-output pair. This row drives the REAL binary in a REAL pty and reads the
# bytes the terminal was given:
#   1. no byte outside an ESC[?2026h ... ESC[?2026l pair (one frame = one update);
#   2. the first write after Enter carries the submitted line (both of its lines).
# It also counts the wire round trips, through the file switch <home>/.wasm-agent/term-wire.trace.
#
# Isolation: a scratch WASM_AGENT_HOME that is never the real one; no provider is configured, so the
# turn ends at once - this row is about the frames up to and at Enter, not the answer.
#
# Run: python3 scripts/test-console-enter-frame.py <wa binary> [out dir]
#      (wa-term is looked for beside the binary, the pair an install puts together)
import json, os, pty, select, struct, sys, tempfile, time, fcntl, termios

SYNC_START, SYNC_END = b"\x1b[?2026h", b"\x1b[?2026l"

def drive(wa, out):
    home = os.path.join(out, "home")
    os.makedirs(os.path.join(home, ".wasm-agent"), exist_ok=True)
    real = os.path.realpath(os.path.expanduser("~"))
    if os.path.realpath(home) == real: sys.exit("refusing: the scratch home is the real home")
    trace = os.path.join(home, ".wasm-agent", "term-wire.trace")
    open(trace, "w").close()                                   # the file IS the switch
    env = {k: v for k, v in os.environ.items() if k in ("PATH", "LANG", "LC_ALL", "USER", "LOGNAME")}
    env.update(HOME=home, WASM_AGENT_HOME=home, TERM="xterm-256color")
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(out)
        os.execve(wa, [wa, "chat"], env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
    writes, marks, t0 = [], {}, time.time()
    def pump(secs):
        end = time.time() + secs
        while time.time() < end:
            ready, _, _ = select.select([fd], [], [], 0.05)
            if not ready: continue
            try: data = os.read(fd, 65536)
            except OSError: return
            if not data: return
            writes.append((time.time() - t0, data))
    pump(12); marks["ready"] = time.time() - t0
    for ch in b"hello": os.write(fd, bytes([ch])); pump(0.3)
    os.write(fd, b"\x1b[13;2u"); pump(0.3)                    # Shift+Enter: a new line in the draft
    os.write(fd, b"second line"); pump(0.5)
    marks["enter"] = time.time() - t0
    os.write(fd, b"\r"); pump(6)
    os.write(fd, b"\x04"); pump(1)
    try: os.kill(pid, 9)
    except OSError: pass
    return writes, marks, trace

def check(writes, marks):
    stream = b"".join(data for _, data in writes)
    parts = stream.split(SYNC_START)
    outside = len(parts[0]) + sum(len(p.split(SYNC_END, 1)[1]) if SYNC_END in p else len(p) for p in parts[1:])
    after = [data for at, data in writes if at >= marks["enter"]]
    first = after[0] if after else b""
    return {
        "bytes": len(stream), "pairs": stream.count(SYNC_START), "bytes_outside_sync": outside,
        "first_write_after_enter_bytes": len(first),
        "first_write_after_enter_has_line": b"hello" in first and b"second line" in first,
        "writes_until_line": next((i + 1 for i, data in enumerate(after) if b"second line" in data), None),
    }

if __name__ == "__main__":
    wa = os.path.abspath(sys.argv[1])
    out = sys.argv[2] if len(sys.argv) > 2 else tempfile.mkdtemp(prefix="console-enter-")
    os.makedirs(out, exist_ok=True)
    writes, marks, trace = drive(wa, out)
    result = check(writes, marks)
    result["wire_calls"] = sum(1 for _ in open(trace)) if os.path.exists(trace) else None
    with open(os.path.join(out, "raw.json"), "w") as f:
        json.dump({"marks": marks, "writes": [[at, data.decode("latin-1")] for at, data in writes]}, f)
    print(json.dumps(result))
    ok = result["bytes_outside_sync"] == 0 and result["first_write_after_enter_has_line"]
    print("PASS" if ok else "FAIL", out)
    sys.exit(0 if ok else 1)
