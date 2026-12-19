#!/usr/bin/env bash
# factory-boring item 23b (13/12): upgrade.sh refuses to swap a release candidate when a member of the one list
# (WA_BUNDLE_MEMBERS, scripts/lib/node-binaries.sh) is not beside it. nextcloud's 21/11 installer swapped in v0.1.19
# without wa-operations-supervisor and the peer went offline.
#
# Scratch install and release directories only; the refusal happens before anything is staged, so the scratch install
# keeps the bytes it started with. No network, no node.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/wa-upgrade-members-XXXXXX")"
trap 'rm -rf "$W"' EXIT
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 1 ]; then echo "  ok   $2"; else failed=$((failed + 1)); echo "  FAIL $2 ${3:-}"; fi; }
mkdir -p "$W/install" "$W/release" "$W/home"
printf '#!/bin/sh\necho installed\n' > "$W/install/wa"; chmod +x "$W/install/wa"
for name in wa-x86_64-unknown-linux-musl-0123456789ab wa-term wa-operations-supervisor; do
  printf '#!/bin/sh\nexit 1\n' > "$W/release/$name"; chmod +x "$W/release/$name"
done
run() { # -> OUT, RC
  OUT="$(env -u WA_UPGRADE_TERM -u WA_UPGRADE_SUPERVISOR HOME="$W/home" WA_INSTALL_DIR="$W/install" WA_PORT=1 WA_CLIENT_PORT=1 \
    setsid bash "$ROOT/scripts/upgrade.sh" "$W/release/wa-x86_64-unknown-linux-musl-0123456789ab" --release "$W/release" 2>&1 </dev/null)"
  RC=$?
}
run
ok "$([ "$RC" = 2 ] && echo 1 || echo 0)" "a release candidate with no wa-sentinel beside it is refused (rc $RC)" "$OUT"
ok "$(printf '%s' "$OUT" | grep -q 'refused(manifest_member_missing): wa-sentinel is not beside' && echo 1 || echo 0)" \
  "by name, naming the member" "$OUT"
ok "$(printf '%s' "$OUT" | grep -q 'nothing was installed' && echo 1 || echo 0)" "and saying nothing was installed"
ok "$([ "$(cat "$W/install/wa")" = "$(printf '#!/bin/sh\necho installed')" ] && echo 1 || echo 0)" "the install is untouched"
# With every member beside it, this refusal is not the one that answers (the run goes on to the signature check).
printf '#!/bin/sh\nexit 1\n' > "$W/release/wa-sentinel"; chmod +x "$W/release/wa-sentinel"
run
ok "$(printf '%s' "$OUT" | grep -q 'manifest_member_missing' && echo 0 || echo 1)" "with every member beside it, no member is refused" "$OUT"
echo "test-upgrade-manifest-members: $checks checks, $failed failed"
[ "$failed" = 0 ]
