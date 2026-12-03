#!/usr/bin/env bash
# scripts/factory-artifact.sh on a fixture repo: health requests green tips, the release lane builds only the newest,
# records the older one superseded, never builds one twice, and records a failure by name. Seconds; no publisher.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; cat "$ROWS" 2>/dev/null; exit 1; fi; }
R="$T/repo"; git init -q "$R" -b main; g() { git -C "$R" -c user.name=t -c user.email=t@t "$@"; }
echo a > "$R/a"; g add -A; g commit -qm a; A=$(g rev-parse HEAD)
echo b > "$R/b"; g add -A; g commit -qm b; B=$(g rev-parse HEAD)
cat > "$T/publish" <<'EOF'
#!/usr/bin/env bash
echo "$2 $(git -C "$1" rev-parse HEAD)" >> "$T/published"
[ "${ARTIFACT_FAIL:-}" = 1 ] && { echo "publish-node-binaries: release_not_signed: the sums were not signed"; exit 8; }
echo "publish-node-binaries ok: node-${2:0:12}"
if [ "${ARTIFACT_NO_BUNDLE:-}" = 1 ]; then echo "publish-node-binaries: installable-by-download: ${2:0:12} is NOT installable by download: components-aaaa/agent-core.wasm missing"
else echo "publish-node-binaries: installable-by-download: complete node-${2:0:12} and components-aaaa answer 200 for every asset"; fi
EOF
chmod +x "$T/publish"; export T WA_ARTIFACT_PUBLISH="$T/publish" WA_BG_LANE=0
# THE ONE SOURCE IS THE CHECK, AND THIS ROW HANDS IT ITS STUB ON EVERY CALL (2026-12-03): the seam is a
# prefix assignment on a SIMPLE command, which bash exports to the child process - a prefix on a FUNCTION
# call need not be exported, which is why an earlier attempt reached the real check instead.
# THE CHECK STUB EXISTS FROM THE FIRST CALL (2026-12-03): the completeness is the one source, so every
# build case in this row answers through this file; creating it later made the first case read "no check".
mkdir -p "$R/scripts"
if [ ! -f "$R/scripts/check-release-complete.sh" ]; then
  # THE DEFAULT ANSWER IS "COMPLETE" (2026-12-03): the first cases publish a release that is there, and the
# check is the one source now, so the stub must say so; every case that needs a NO (a missing manifest, an
# uploaded-but-not-yet-visible bundle) writes its own stub BEFORE its call, which is where that answer
# belongs.
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/crc-calls"\necho "complete node-${1:0:12} and components-x answer 200 for every asset"\necho "check-release-complete: installable by download: ${1:0:12}" >&2\nexit 0\n' "$T" > "$R/scripts/check-release-complete.sh"
  chmod +x "$R/scripts/check-release-complete.sh"
fi
A_() { WA_ARTIFACT_COMPLETENESS="$R/scripts/check-release-complete.sh" bash "$ROOT/scripts/factory-artifact.sh" --repo "$R" "$@"; }
export WA_ARTIFACT_RECHECKS=0
ROWS="$R/.git/wa-factory/artifacts.tsv"
A_ build | grep -q "nothing requested"; ok '[ $? = 0 ]' 'with no request nothing is built'
A_ request "$A" >/dev/null; A_ request "$B" >/dev/null
out=$(A_ build)
ok '[ "$(cat "$T/published")" = "$B $B" ]' 'only the newest green request is built, from a tree pinned at it'
ok 'grep -qP "\tskipped\t$A\tsuperseded by ${B:0:12}" "$ROWS"' 'the older request is recorded superseded, not built'
ok 'grep -qP "\tbuilt\t$B\tnode-${B:0:12} in \d+s; installable by download: yes" "$ROWS"' 'the build is recorded with its tag, and installable by download'
A_ build >/dev/null; ok '[ "$(wc -l < "$T/published")" = 1 ]' 'a built commit is never built twice'
ok '[ "$(A_ request "$B")" = "factory-artifact: ${B:0:12} already has its artifact" ]' 'nor requested again'
echo c > "$R/c"; g add -A; g commit -qm c; C=$(g rev-parse HEAD); A_ request "$C" >/dev/null
ARTIFACT_FAIL=1 A_ build > "$T/out"; rc=$?
ok '[ "$rc" = 1 ] && grep -qP "\tfailed\t$C\texit 8: publish-node-binaries: release_not_signed" "$ROWS"' 'a failed build exits 1 and names why'
ok '! grep -rq "VAULT" "$T/out" "$ROWS"' 'nothing about the vault is printed or recorded'
ok '[ "$(git -C "$R" worktree list | grep -c artifact-tree)" = 1 ]' 'one stable artifact tree, reused'
# systemd's bare environment (the orch-release unit, 30/11: "cargo_missing"): the build gets its toolchain from
# wa_build_env, the one owner fast.sh uses, so the publisher finds cargo in ~/.cargo/bin with PATH=/usr/bin:/bin.
mkdir -p "$T/h/.cargo/bin"; printf '#!/bin/sh\necho fake-cargo\n' > "$T/h/.cargo/bin/cargo"; chmod +x "$T/h/.cargo/bin/cargo"
printf '#!/usr/bin/env bash\ncommand -v cargo > "%s/cargo-seen"\necho "${WA_PUBLISH_COMPONENTS:-unset}" > "%s/components-flag"\necho "publish-node-binaries ok: node-${2:0:12}"\necho "publish-node-binaries: installable-by-download: complete node-${2:0:12} and c answer 200 for every asset"\n' "$T" "$T" > "$T/publish2"; chmod +x "$T/publish2"
echo d > "$R/d"; g add -A; g commit -qm d; D=$(g rev-parse HEAD); A_ request "$D" >/dev/null
# THE FIRST BUILD CASE RUNS WITH A CLEAN ENV, SO THE CHECK STUB MUST EXIST AND TRAVEL WITH IT (2026-12-03):
# factory-artifact.sh reads the completeness from WA_ARTIFACT_COMPLETENESS before any tree or repo, and an
# env -i drops everything it is not told.
mkdir -p "$R/scripts"; printf '#!/usr/bin/env bash
echo "$*" >> "%s/crc-calls"
case "$1" in %s) echo "complete node-${1:0:12} and components-x answer 200 for every asset"; exit 0 ;; *) echo "check-release-complete: NOT installable by download: node-${1:0:12}.manifest missing"; exit 1 ;; esac
' "$T" "$D" > "$R/scripts/check-release-complete.sh"; chmod +x "$R/scripts/check-release-complete.sh"
env -i PATH=/usr/bin:/bin HOME="$T/h" T="$T" WA_ARTIFACT_PUBLISH="$T/publish2" WA_ARTIFACT_COMPLETENESS="$R/scripts/check-release-complete.sh" WA_BG_LANE=0 bash "$ROOT/scripts/factory-artifact.sh" --repo "$R" build > "$T/out" 2>&1
ok '[ "$(cat "$T/cargo-seen" 2>/dev/null)" = "$T/h/.cargo/bin/cargo" ] && grep -qP "\tbuilt\t$D\t" "$ROWS"' 'from a bare unit environment the build still finds cargo (wa_build_env)'
ok '[ "$(cat "$T/components-flag")" = 1 ]' 'the publisher is asked for the commit components bundle too (WA_PUBLISH_COMPONENTS=1)'
# A node published WITHOUT its bundle is not published (Fable 30/11): recorded "no (why)", and built again.
echo e > "$R/e"; g add -A; g commit -qm e; E=$(g rev-parse HEAD); A_ request "$E" >/dev/null
# THE CHECK ANSWERS THIS CASE, AND ITS ANSWER IS THE BUNDLE (2026-12-03): the completeness is the one
# source now, so the case that publishes a node WITHOUT its bundle hands the check a stub that says exactly
# that - the publisher's own line is no longer what the row reads.
mkdir -p "$R/scripts"; printf '#!/usr/bin/env bash\necho "check-release-complete: NOT installable by download: components-aaaa/agent-core.wasm missing"\nexit 1\n' > "$R/scripts/check-release-complete.sh"; chmod +x "$R/scripts/check-release-complete.sh"
ARTIFACT_NO_BUNDLE=1 A_ build > "$T/out"
ok 'grep -qP "\tbuilt\t$E\tnode-${E:0:12} in \d+s; installable by download: no \(components-aaaa/agent-core.wasm missing\)" "$ROWS"' 'a node without its bundle is recorded NOT installable, with why'
mkdir -p "$R/scripts"; printf '#!/usr/bin/env bash\necho "complete node-${1:0:12}"\necho "check-release-complete: installable by download: ${1:0:12}" >&2\nexit 0\n' > "$R/scripts/check-release-complete.sh"; chmod +x "$R/scripts/check-release-complete.sh"
sleep 1; A_ request "$E" >/dev/null; A_ build > "$T/out"
ok '[ "$(grep -c "^$E " "$T/published")" = 2 ] && [ "$(grep -P "\tbuilt\t$E\t" "$ROWS" | tail -1 | grep -c "installable by download: yes")" = 1 ]' 'and is built again, on a new request, until it is installable'
# A COVERED commit is installable when its COVERING release is (30/11, 5ef85bb covered by node-8dd2e0b44950): the
# completeness question goes to the covering commit, never to a node-<this sha> that cannot exist.
# THE STUB SPEAKS LIKE THE REAL SCRIPT (30/11): a complete release prints its "complete ..." line, then a last line
# "check-release-complete: installable by download: <sha12>", and exits 0; an incomplete one exits 1. A stub that
# ended on the "complete" line let the lane parse `tail -1` and pass here while every real covered commit read "no".
mkdir -p "$R/scripts"; printf '#!/usr/bin/env bash\necho "$*" >> "%s/crc-calls"\ncase "$1" in %s) echo "complete node-${1:0:12} and components-x answer 200 for every asset"; echo "check-release-complete: installable by download: ${1:0:12}" >&2; exit 0 ;; *) echo "${1:0:12} is NOT installable by download: node-${1:0:12}.manifest missing"; exit 1 ;; esac\n' "$T" "$D" > "$R/scripts/check-release-complete.sh"
export WA_ARTIFACT_COMPLETENESS="$R/scripts/check-release-complete.sh"
# THE ONE SOURCE IS THE CHECK, SO THE ROW HANDS IT ITS STUB (2026-12-03): factory-artifact.sh asks
# completeness_of, which takes WA_ARTIFACT_COMPLETENESS first - the same seam the library documents -
# instead of relying on the publisher log line it no longer reads.
echo f > "$R/f"; g add -A; g commit -qm f; F=$(g rev-parse HEAD); A_ request "$F" >/dev/null
printf '#!/usr/bin/env bash\necho "publish-node-binaries: covered: node-%s covers the compiled inputs of $2 for x86_64 (source_commit %s)"\necho "publish-node-binaries: installable-by-download: ${2:0:12} is NOT installable by download: node-${2:0:12}.manifest missing (or unreadable)"\n' "${D:0:12}" "$D" > "$T/covered"; chmod +x "$T/covered"
WA_ARTIFACT_COMPLETENESS="$R/scripts/check-release-complete.sh" WA_ARTIFACT_PUBLISH="$T/covered" A_ build > "$T/out"
ok 'grep -qP "\tcovered\t$F\t.*installable by download: yes" "$ROWS" && grep -qx "$D" "$T/crc-calls"' 'a covered commit is judged by its covering release (installable: yes)'
# THE SAME QUESTION GETS NO NEW ROW (30/11): a failed attempt is not retried with the same code and no new request;
# a new request is.
echo h > "$R/h"; g add -A; g commit -qm h; Hh=$(g rev-parse HEAD); A_ request "$Hh" >/dev/null
ARTIFACT_FAIL=1 A_ build > /dev/null; before=$(grep -c . "$ROWS")
ARTIFACT_FAIL=1 A_ build > "$T/out"
ok '[ "$(grep -c . "$ROWS")" = "$before" ] && grep -q "was tried with this code" "$T/out"' 'the same sha with the same code and no new request writes no new row'
sleep 1; A_ request "$Hh" >/dev/null; A_ build > /dev/null
ok '[ "$(grep -P "\t$Hh\t" "$ROWS" | tail -1 | cut -f2)" = built ]' 'a new request is tried again'
# THE PINNED ROOT (30/11): the publisher builds components where components.lock says the pins were made, through the
# real background lane - which otherwise hands its builds <default>-background, a root whose bytes are never the pins.
printf '#!/usr/bin/env bash\necho "${WA_COMPONENT_BUILD_ROOT:-unset}" > "%s/build-root"\necho "publish-node-binaries ok: node-${2:0:12}"\necho "publish-node-binaries: installable-by-download: complete"\n' "$T" > "$T/publish3"; chmod +x "$T/publish3"
echo r > "$R/r"; g add -A; g commit -qm r; Rr=$(g rev-parse HEAD); A_ request "$Rr" >/dev/null
env -u WA_COMPONENT_BUILD_ROOT WA_ARTIFACT_COMPLETENESS="$R/scripts/check-release-complete.sh" WA_ARTIFACT_PUBLISH="$T/publish3" WA_BG_LANE=1 WA_BG_SCOPE=0 bash "$ROOT/scripts/factory-artifact.sh" --repo "$R" build > "$T/out" 2>&1
. "$ROOT/scripts/lib/component-build-root.sh"
ok '[ "$(cat "$T/build-root" 2>/dev/null)" = "$(wa_component_build_root_default)" ] && grep -q "^# BUILD-ROOT: $(wa_component_build_root_default)$" "$ROOT/components.lock"' "the release build builds components in the pinned root ($(cat "$T/build-root" 2>/dev/null)), the one components.lock records"
# A "NO" RIGHT AFTER THE UPLOAD IS ASKED AGAIN (30/11): the release answers incomplete once, then complete.
printf '#!/usr/bin/env bash\necho "${WA_ARTIFACT_PUBLISH_ROW:-}" >/dev/null\necho "publish-node-binaries ok: node-${2:0:12}"\necho "publish-node-binaries: installable-by-download: ${2:0:12} is NOT installable by download: components-x/agent-core.wasm missing"\n' > "$T/publish4"; chmod +x "$T/publish4"
mkdir -p "$R/scripts"; printf '#!/usr/bin/env bash\nn=$(cat "%s/lag" 2>/dev/null || echo 0); echo $((n + 1)) > "%s/lag"\n[ "$n" -ge 1 ] && { echo "complete node-${1:0:12}"; echo "check-release-complete: installable by download: ${1:0:12}" >&2; exit 0; }\necho "${1:0:12} is NOT installable by download: components-x/agent-core.wasm missing"; exit 1\n' "$T" "$T" > "$R/scripts/check-release-complete.sh"
g add -A; g commit -qm lagstub; echo l > "$R/l"; g add -A; g commit -qm l; Hl=$(g rev-parse HEAD); A_ request "$Hl" >/dev/null
WA_ARTIFACT_PUBLISH="$T/publish4" WA_ARTIFACT_RECHECKS=3 WA_ARTIFACT_RECHECK_S=0 A_ build > "$T/out" 2>&1
ok 'grep -qP "\tbuilt\t$Hl\t.*installable by download: yes" "$ROWS" && grep -qE "asked [2-9] times" "$T/out"' 'a no right after the upload is asked again, and the row says yes once the release answers complete'
echo "factory artifact: $n checks passed"
