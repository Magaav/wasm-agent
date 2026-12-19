#!/usr/bin/env bash
# The node manifest's header names every column its rows write, and every member the shipper looks up by name.
#
# MEASURED 01/12 (release-20261201T155821Z-ee32cb7b, ship): scripts/publish-node-binaries.sh wrote nine fields per
# row (target + wa, wa-sentinel, wa-term, wa-operations-supervisor) under a header that named seven, and
# publish-artifacts-branch.sh - which finds each member's <member>_sha256/_bytes column BY NAME - refused the cut:
# "manifest_incomplete: the row for aarch64-unknown-linux-gnu names no wa-operations-supervisor_sha256/_bytes column".
# test-publish-artifacts.sh never saw it: its fixture writes the header by hand. This row reads the WRITER itself.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
fails=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fails=$((fails + 1)); }
W="$ROOT/scripts/publish-node-binaries.sh"
header="$(grep -E "^[[:space:]]*echo '# target " "$W" | head -1 | sed -E "s/^[[:space:]]*echo '# //; s/'[[:space:]]*$//")"
[ -n "$header" ] && ok "the writer has one header line" || bad "no '# target ...' header line in $W"
hfields=$(printf '%s\n' "$header" | awk '{print NF}')
# The row's format: the printf after the header whose first argument is "$triple".
fmt="$(awk "/echo '# target /{seen=1} seen && /printf '%s/{print; exit}" "$W")"
rfields=$(printf '%s\n' "$fmt" | grep -o '%s' | wc -l | tr -d '[:space:]')
[ -n "$rfields" ] && [ "$rfields" = "$hfields" ] && ok "the header names as many columns as each row writes ($hfields)" \
  || bad "the header names $hfields column(s), each row writes $rfields: $header"
# Every member the shipper asks for, at the row's width, has both its named columns.
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-manifest-header-XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
row="x86_64-unknown-linux-gnu"; for _ in $(seq 2 "${rfields:-1}"); do row="$row 0"; done
printf '# %s\n%s\n' "$header" "$row" > "$work/node-abc.manifest"
. "$ROOT/scripts/lib/node-binaries.sh"
members="$(wa_node_bundle_members "$work" x86_64-unknown-linux-gnu abc | sed -E 's/-x86_64-unknown-linux-gnu-abc$//')"
case " $(echo $members) " in *" wa-operations-supervisor "*) ok "a row of the writer's width carries the supervisor as a member" ;;
  *) bad "the members at $rfields fields are: $(echo $members)" ;; esac
for m in $members; do
  for c in "${m}_sha256" "${m}_bytes"; do
    printf '%s\n' "$header" | tr ' ' '\n' | grep -qx -- "$c" || bad "the header has no $c column (publish-artifacts-branch.sh looks it up by name)"
  done
done
[ "$fails" = 0 ] && ok "every member's sha256/bytes column is named in the header"
if [ "$fails" = 0 ]; then echo "test-manifest-header: ok"; exit 0; fi
echo "test-manifest-header: $fails failed"; exit 1
