#!/usr/bin/env bash
# The release lane's unit and environment (Fable 30/11), with FAKE values only: factory/units.sh renders orch-release as a
# oneshot service + .path on artifacts.tsv + 10-min timer, and it is the ONLY unit with the release EnvironmentFile;
# factory/release-env.sh is dry by default, writes exactly the URL and the token file's PATH at 0600 in a 0700 directory,
# never prints a value, never copies the token, refuses a non-loopback URL and a loose token file; release-lane.sh
# refuses without its environment. Seconds; nothing is installed and no daemon is touched.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; cat "$T/out" 2>/dev/null | head -20; exit 1; fi; }
mkdir -p "$T/units"; WA_FACTORY_CLONE=/clone bash "$ROOT/factory/units.sh" --apply --dir "$T/units" > "$T/out" 2>&1
S="$T/units/orch-release.service"
ok '[ -f "$S" ] && [ -f "$T/units/orch-release.path" ] && [ -f "$T/units/orch-release.timer" ]' 'orch-release is a service, a .path and a .timer'
ok 'grep -qx "Type=oneshot" "$S" && grep -qx "EnvironmentFile=%h/.wasm-agent/lane/release.env" "$S" && grep -qx "ExecStart=/usr/bin/bash %h/wasm-agent/checkout/.git/wa-factory/release-tree/factory/release-lane.sh" "$S"' 'a oneshot from the health-green release tree, its environment from release.env only'
ok '! grep -q "ExecStartPre" "$S" && ! grep -q "/clone/" "$S"' 'and never refreshed to the clone tip'
ok 'grep -qx "PathChanged=%h/wasm-agent/checkout/.git/wa-factory/artifacts.tsv" "$T/units/orch-release.path" && grep -qx "OnUnitActiveSec=10min" "$T/units/orch-release.timer"' 'started by a new request row, and every 10 min as a safety net'
ok '[ "$(grep -l "release.env" "$T"/units/* | wc -l)" = 1 ]' 'no other unit reads the release environment'

# release-env.sh on a fake publish-built.sh (a fake URL and a fake token, never the real ones)
M="$T/missions"; mkdir -p "$M/_orch"; printf 'fake-token-%s\n' "$RANDOM" > "$M/_orch/vault-admin.token"; chmod 600 "$M/_orch/vault-admin.token"
printf '#!/bin/bash\nexport WA_VAULT_ADMIN_URL=http://127.0.0.1:65001 WA_VAULT_ADMIN_TOKEN_FILE=$M/_orch/vault-admin.token\necho never-run\n' > "$M/_orch/publish-built.sh"
OUT="$T/home/.wasm-agent/lane/release.env"
bash "$ROOT/factory/release-env.sh" --from "$M/_orch/publish-built.sh" --out "$OUT" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 0 ] && [ ! -e "$OUT" ] && grep -q "would write" "$T/out"' 'dry by default: nothing written'
bash "$ROOT/factory/release-env.sh" --apply --from "$M/_orch/publish-built.sh" --out "$OUT" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 0 ] && [ "$(stat -c %a "$OUT")" = 600 ] && [ "$(stat -c %a "$(dirname "$OUT")")" = 700 ]' 'applied: the file is 0600 in a 0700 directory'
ok '[ "$(cat "$OUT")" = "WA_VAULT_ADMIN_URL=http://127.0.0.1:65001
WA_VAULT_ADMIN_TOKEN_FILE=$M/_orch/vault-admin.token" ]' 'exactly the URL and the token file PATH, $M resolved'
ok '! grep -qF "fake-token" "$OUT" && ! grep -qF "fake-token" "$T/out" && ! grep -qF "65001" "$T/out" && ! grep -q never-run "$T/out"' 'the token is never copied, no value is printed, the source is never run'
printf 'export WA_VAULT_ADMIN_URL=http://vault.example:80 WA_VAULT_ADMIN_TOKEN_FILE=$M/_orch/vault-admin.token\n' > "$M/_orch/bad.sh"
bash "$ROOT/factory/release-env.sh" --apply --from "$M/_orch/bad.sh" --out "$T/bad.env" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 2 ] && grep -q url_not_loopback "$T/out" && [ ! -e "$T/bad.env" ] && ! grep -q vault.example "$T/out"' 'a plain-http non-loopback URL is refused, unprinted'
printf 'export WA_VAULT_ADMIN_URL=https://vault.example WA_VAULT_ADMIN_TOKEN_FILE=$M/_orch/vault-admin.token\n' > "$M/_orch/tls.sh"
bash "$ROOT/factory/release-env.sh" --apply --from "$M/_orch/tls.sh" --out "$T/tls.env" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 2 ] && grep -q url_not_loopback "$T/out" && [ ! -e "$T/tls.env" ]' 'https to another host is refused too: loopback only'
chmod 644 "$M/_orch/vault-admin.token"
bash "$ROOT/factory/release-env.sh" --apply --from "$M/_orch/publish-built.sh" --out "$T/loose.env" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 2 ] && grep -q token_file_mode "$T/out" && [ ! -e "$T/loose.env" ]' 'a token file readable by others is refused'
env -i PATH="$PATH" HOME="$T" bash "$ROOT/factory/release-lane.sh" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 2 ] && grep -q "refused(no_release_env)" "$T/out"' 'the lane refuses by name without its environment'

# Only health-green code runs with the signing environment: a repo whose tip changed release-lane.sh and the artifact
# script AFTER the green sha; the green copies run, the tip's never do.
R="$T/repo"; git init -q "$R"; git -C "$R" config user.email t@t; git -C "$R" config user.name t
mkdir -p "$R/factory" "$R/scripts"; cp "$ROOT/factory/release-lane.sh" "$R/factory/"
printf '#!/bin/bash\necho "ARTIFACT FROM GREEN $*"\n' > "$R/scripts/factory-artifact.sh"
git -C "$R" add -A; git -C "$R" commit -qm green; G=$(git -C "$R" rev-parse HEAD)
EV() { env -i PATH="$PATH" HOME="$T" WA_RELEASE_REPO="$R" WA_VAULT_ADMIN_URL=http://127.0.0.1:65001 WA_VAULT_ADMIN_TOKEN_FILE=/nonexistent "$@"; }
EV bash "$R/factory/release-lane.sh" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 2 ] && grep -q "refused(no_green_sha)" "$T/out"' 'no health-green sha recorded: refused by name, nothing runs'
mkdir -p "$R/.git/wa-factory"; printf '1\trequested\t%s\thealth green\n' "$G" > "$R/.git/wa-factory/artifacts.tsv"
EV bash "$R/factory/release-lane.sh" --pin > "$T/out" 2>&1
printf '#!/bin/bash\necho "TIP LANE RAN"; exit 9\n' > "$R/factory/release-lane.sh"
printf '#!/bin/bash\necho "ARTIFACT FROM TIP"\n' > "$R/scripts/factory-artifact.sh"
git -C "$R" commit -qam "tip, not yet judged by health"
EV bash "$R/.git/wa-factory/release-tree/factory/release-lane.sh" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 0 ] && grep -q "ARTIFACT FROM GREEN --repo $R build" "$T/out" && ! grep -q TIP "$T/out"' 'tip ahead of the green sha with a changed release-lane.sh: the green version runs'
git -C "$R" checkout -q "$G" -- factory scripts
printf '#!/bin/bash\necho "ARTIFACT FROM GREEN2 $*"\n' > "$R/scripts/factory-artifact.sh"; git -C "$R" commit -qam "green 2"; G2=$(git -C "$R" rev-parse HEAD)
printf '2\trequested\t%s\thealth green\n' "$G2" >> "$R/.git/wa-factory/artifacts.tsv"
EV bash "$R/.git/wa-factory/release-tree/factory/release-lane.sh" > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 0 ] && grep -q "ARTIFACT FROM GREEN2" "$T/out" && [ "$(git -C "$R/.git/wa-factory/release-tree" rev-parse HEAD)" = "$G2" ]' 'a newer green sha moves the tree, and its code runs'
echo "release lane: $n checks passed"
