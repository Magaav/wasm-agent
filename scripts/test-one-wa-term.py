#!/usr/bin/env python3
# test-one-wa-term.py <wa> - ONE terminal program per console session (console-stream-2, phase B).
#
# `wa:terminal` was a second document: `wa-host` installed `terminal_host::install(screen::document(None))`, and
# `screen::document` built its OWN wire client, which started its OWN `wa-term` the first time a component painted
# through the world - into a transcript nobody could see. Its only consumer was its fixture, so it was removed.
# This row holds both halves of "one wa-term per console":
#   1. at run time: `wa chat` in a pty on a scratch home, then keys and a resize; the `wa-term` processes under
#      the console are counted (exactly 1) - before the keys, after them, and after the resize;
#   2. in the tree: the wire client (`Remote::new`) is built in exactly two places, `Screen::default` and
#      `Screen::remote_at` (the console's own screen and a test's), and nothing serves `wa:terminal` any more
#      (`terminal_host`, `screen::document`, `wit/terminal`). Part 2 is what fails on the base: the run-time count
#      is 1 there as well, because the second program only started when a component imported the world.
import os, pty, re, select, shutil, signal, struct, sys, tempfile, time, fcntl, termios

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

def descendants(pid):
    out, todo = [], [pid]
    while todo:
        p = todo.pop()
        try:
            for task in os.listdir(f"/proc/{p}/task"):
                with open(f"/proc/{p}/task/{task}/children") as f:
                    kids = [int(x) for x in f.read().split()]
                out += kids; todo += kids
        except OSError:
            pass
    return out

def terms(pid):
    found = []
    for p in descendants(pid):
        try:
            exe = os.path.basename(os.readlink(f"/proc/{p}/exe"))
        except OSError:
            continue
        if exe.startswith("wa-term"):
            found.append(p)
    return found

def main():
    wa = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.environ["WA_BIN"])
    checks, failed = 0, 0
    def check(ok, what):
        nonlocal checks, failed
        checks += 1
        if not ok: failed += 1
        print(f"  {'ok  ' if ok else 'FAIL'} {what}")

    # 2. the tree
    screen = open(os.path.join(ROOT, "rust/wa-capabilities/src/screen.rs")).read()
    builds = len(re.findall(r"\bRemote::new\(", screen))
    check(builds == 2, f"the wire client is built in two places only, the console's screen and a test's ({builds})")
    check("pub fn document(" not in screen, "screen.rs serves no second document (screen::document)")
    check(not os.path.exists(os.path.join(ROOT, "rust/wa-kernel-runtime/src/terminal_host.rs")), "no terminal_host world in the kernel runtime")
    check(not os.path.exists(os.path.join(ROOT, "wit/terminal")), "no wit/terminal package")
    main_rs = open(os.path.join(ROOT, "rust/wa-host/src/main.rs")).read()
    check("terminal_host::install" not in main_rs, "wa-host installs no terminal document")

    # 1. the run
    if not os.access(os.path.join(os.path.dirname(wa), "wa-term"), os.X_OK):
        print(f"  SKIP the run-time count: no wa-term beside {wa}")
    else:
        home = tempfile.mkdtemp(prefix="one-wa-term-")
        try:
            env = {k: v for k, v in os.environ.items() if k in ("PATH", "LANG", "LC_ALL", "USER", "LOGNAME")}
            env.update(HOME=home, WASM_AGENT_HOME=home, TERM="xterm-256color", TMPDIR="/tmp")
            pid, fd = pty.fork()
            if pid == 0:
                os.execve(wa, [wa, "chat"], env)
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
            buf = b""
            def pump(secs):
                nonlocal buf
                end = time.time() + secs
                while time.time() < end:
                    r, _, _ = select.select([fd], [], [], 0.1)
                    if r:
                        try: buf += os.read(fd, 65536)
                        except OSError: return
            pump(10)
            first = terms(pid)
            check(len(first) == 1, f"one wa-term under the console once it is open ({len(first)})")
            os.write(fd, b"hello there"); pump(1)
            os.write(fd, b"\x7f" * 11); pump(1)
            after_keys = terms(pid)
            check(after_keys == first, f"...the same one after keys ({after_keys} vs {first})")
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0)); os.kill(pid, signal.SIGWINCH); pump(2)
            after_resize = terms(pid)
            check(after_resize == first, f"...and after a resize ({after_resize} vs {first})")
            os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0)
        finally:
            shutil.rmtree(home, ignore_errors=True)
    print(f"test-one-wa-term: {checks} checks, {failed} failed")
    sys.exit(1 if failed else 0)

if __name__ == "__main__":
    main()
