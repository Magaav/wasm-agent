#!/usr/bin/env bash
# scripts/lib/tool-pin.sh, proved on a fake version manager: no network, no real node, no real HOME.
#
# The failure this guards (06/12): a row sets a scratch HOME, calls `node`, reaches the manager's shim, and the
# shim DOWNLOADS a newer node instead of running the installed one - the row dies, main is judged red, and no
# release can be cut. Here the fake shim records that it was reached; after the pin it must never be.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 1 ]; then printf '  ok   %s\n' "$2"; else failed=$((failed + 1)); printf '  FAIL %s %s\n' "$2" "${3:-}"; fi; }

T=$(mktemp -d "${TMPDIR:-/tmp}/wa-tool-pin-XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT INT TERM
home="$T/home"; data="$home/.local/share/mise"
mkdir -p "$data/shims" "$data/installs/node/26.13.1/bin" "$data/installs/node/26.2.0/bin" "$T/plain" "$T/scratch"
# The shim: what a version manager puts on PATH. Reaching it is the failure.
printf '#!/bin/sh\necho reached >> "%s/shim-reached"\necho "installing node@26.14.0" >&2\nexit 1\n' "$T" > "$data/shims/node"
printf '#!/bin/sh\necho v26.13.1\n' > "$data/installs/node/26.13.1/bin/node"
printf '#!/bin/sh\necho v26.2.0\n' > "$data/installs/node/26.2.0/bin/node"
ln -s 26.13.1 "$data/installs/node/latest"
printf '#!/bin/sh\necho v1.0.0\n' > "$T/plain/node"
chmod +x "$data/shims/node" "$data"/installs/node/*/bin/node "$T/plain/node"
base="/usr/bin:/bin"

# 1. Before the pin, a row under a scratch HOME reaches the shim: the fixture really reproduces the failure.
out=$(env -i HOME="$T/scratch" PATH="$data/shims:$base" node 2>&1); rc=$?
[ "$rc" != 0 ] && [ -f "$T/shim-reached" ] && ok 1 "unpinned, a row under a scratch HOME reaches the shim (the failure exists here)" \
  || ok 0 "unpinned, a row under a scratch HOME reaches the shim" "rc=$rc out=$out"
rm -f "$T/shim-reached"

# 2. After the pin, the same row runs the installed tool and the shim is never reached.
out=$(env -i HOME="$home" PATH="$data/shims:$base" ROOT="$ROOT" SCRATCH="$T/scratch" bash -c '
  . "$ROOT/scripts/lib/tool-pin.sh"; wa_tool_pin node; printf "%s\n" "$WA_TOOL_PIN_LINE"; HOME="$SCRATCH" node' 2>&1)
case "$out" in *v26.13.1) ok 1 "pinned, the row runs the installed node whatever HOME it sets" ;; *) ok 0 "pinned, the row runs the installed node" "$out" ;; esac
[ ! -f "$T/shim-reached" ] && ok 1 "and the shim is never reached" || ok 0 "and the shim is never reached" "it was"
case "$out" in *"pinned to $data/installs/node/26.13.1/bin/node"*) ok 1 "the line names the file every row runs" ;; *) ok 0 "the line names the file every row runs" "$out" ;; esac

# 3. The NEWEST installed version by version order (26.13.1 over 26.2.0), and never the `latest` alias.
case "$out" in *26.2.0*|*/latest/*) ok 0 "the newest installed version is chosen, by version order" "$out" ;; *) ok 1 "the newest installed version is chosen, by version order, not the alias" ;; esac

# 4. A tool that is the executable itself is left alone.
out=$(env -i HOME="$home" PATH="$T/plain:$base" ROOT="$ROOT" bash -c '. "$ROOT/scripts/lib/tool-pin.sh"; before=$PATH; wa_tool_pin node; [ "$before" = "$PATH" ] && echo same; echo "$WA_TOOL_PIN_LINE"' 2>&1)
case "$out" in same*"nothing to pin"*) ok 1 "a tool that is not a shim is left exactly as it was" ;; *) ok 0 "a tool that is not a shim is left as it was" "$out" ;; esac

# 5. A shim with nothing installed: not pinned, said by name, and the run is not failed.
mkdir -p "$T/empty/.local/share/mise/shims"; cp "$data/shims/node" "$T/empty/.local/share/mise/shims/node"
out=$(env -i HOME="$T/empty" PATH="$T/empty/.local/share/mise/shims:$base" ROOT="$ROOT" bash -c '. "$ROOT/scripts/lib/tool-pin.sh"; wa_tool_pin node; echo "rc=$? $WA_TOOL_PIN_LINE"' 2>&1)
case "$out" in "rc=0 "*"NOT pinned"*) ok 1 "a shim with nothing installed is reported NOT pinned, and the run goes on" ;; *) ok 0 "a shim with nothing installed is reported" "$out" ;; esac
[ ! -f "$T/shim-reached" ] && ok 1 "resolving never runs the shim (it cannot trigger the download itself)" || ok 0 "resolving never runs the shim" "it did"

# 6. A tool that is absent changes nothing.
out=$(env -i HOME="$home" PATH="$base" ROOT="$ROOT" bash -c '. "$ROOT/scripts/lib/tool-pin.sh"; wa_tool_pin wa-no-such-tool; echo "rc=$? $WA_TOOL_PIN_LINE"' 2>&1)
case "$out" in "rc=0 "*"not on PATH"*) ok 1 "an absent tool is said so and changes nothing" ;; *) ok 0 "an absent tool is said so" "$out" ;; esac

echo "tool pin: $checks checks, $failed failed"
[ "$failed" = 0 ]
