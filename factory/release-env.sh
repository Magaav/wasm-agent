#!/usr/bin/env bash
# WRITE THE RELEASE LANE'S ENVIRONMENT FILE (Fable 30/11), and print no value - only names, paths and modes.
#
#   factory/release-env.sh [--apply] [--from <publish-built.sh>] [--out <release.env>]
#
# The old factory set the vault's loopback admin URL in ~/Work/missions/_orch/publish-built.sh
# ("export WA_VAULT_ADMIN_URL=... WA_VAULT_ADMIN_TOKEN_FILE=$M/_orch/vault-admin.token", $M the missions root, the
# parent of that _orch directory). This copies exactly those two assignments into ~/.wasm-agent/lane/release.env,
# mode 0600 in a 0700 directory: the URL, and the PATH of the token file - the token itself stays in its file, is
# never read here, never copied, never printed (scripts/lib/release-signing.sh reads it at signing time). The source
# is parsed, never sourced or run. Dry by default: says what it would write, by name.
set -uo pipefail
apply=0; from="$HOME/Work/missions/_orch/publish-built.sh"; out="$HOME/.wasm-agent/lane/release.env"
while [ $# -gt 0 ]; do case $1 in
  --apply) apply=1; shift ;; --from) from=$2; shift 2 ;; --out) out=$2; shift 2 ;;
  *) echo "release-env: refused(unknown_argument): $1" >&2; exit 2 ;; esac; done
[ -r "$from" ] || { echo "release-env: refused(no_source): $from is not readable" >&2; exit 2; }
missions=$(cd "$(dirname "$from")/.." && pwd)
line=$(grep -E '^[[:space:]]*export[[:space:]]+WA_VAULT_ADMIN_URL=' "$from" | head -1)
url=$(printf '%s' "$line" | grep -oE 'WA_VAULT_ADMIN_URL=[^[:space:]]+' | cut -d= -f2-)
tok=$(printf '%s' "$line" | grep -oE 'WA_VAULT_ADMIN_TOKEN_FILE=[^[:space:]]+' | cut -d= -f2-)
tok=${tok//\$M/$missions}; tok=${tok//\$\{M\}/$missions}; tok=${tok/#\~/$HOME}
[ -n "$url" ] || { echo "release-env: refused(no_url): $from sets no WA_VAULT_ADMIN_URL on an export line" >&2; exit 2; }
# LOOPBACK ONLY (Fable 30/11): the vault's admin listener is loopback; any other host - https included - would receive
# signing requests carrying the token if the source line were tampered with.
case "$url" in http://127.0.0.1:*|http://localhost:*) ;; *) echo "release-env: refused(url_not_loopback): the admin URL in $from is not http://127.0.0.1:<port> or http://localhost:<port> (value not printed)" >&2; exit 2 ;; esac
[ -n "$tok" ] || { echo "release-env: refused(no_token_file): $from names no WA_VAULT_ADMIN_TOKEN_FILE" >&2; exit 2; }
[ -r "$tok" ] || { echo "release-env: refused(token_file_unreadable): the token file it names is not readable (path not printed)" >&2; exit 2; }
mode=$(stat -c %a "$tok" 2>/dev/null)
[ "$mode" = 600 ] || [ "$mode" = 400 ] || { echo "release-env: refused(token_file_mode): the token file is mode $mode, not 0600/0400" >&2; exit 2; }
if [ "$apply" != 1 ]; then
  echo "release-env: would write $out (0600, directory 0700) with WA_VAULT_ADMIN_URL and WA_VAULT_ADMIN_TOKEN_FILE from $from (values not printed); --apply writes it"
  exit 0
fi
umask 077
mkdir -p "$(dirname "$out")" && chmod 700 "$(dirname "$out")"
tmp="$out.tmp.$$"
printf 'WA_VAULT_ADMIN_URL=%s\nWA_VAULT_ADMIN_TOKEN_FILE=%s\n' "$url" "$tok" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$out" \
  || { rm -f "$tmp"; echo "release-env: refused(write_failed): $out" >&2; exit 1; }
echo "release-env: wrote $out (0600) with WA_VAULT_ADMIN_URL and WA_VAULT_ADMIN_TOKEN_FILE (values not printed)"
