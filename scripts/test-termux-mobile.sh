#!/usr/bin/env bash
set -euo pipefail
launcher=${1:-$(cd "$(dirname "$0")" && pwd)/termux/wa}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME=$T/home PREFIX=$T/usr WA_TERMUX_INSTALL=$T/preview
unset WASM_AGENT_VAULT_PASSPHRASE WASM_AGENT_HOME
mkdir -p "$HOME/.wasm-agent" "$PREFIX/bin" "$WA_TERMUX_INSTALL"
export PATH=$PREFIX/bin:$PATH
cat > "$WA_TERMUX_INSTALL/wa" <<'EOF'
#!/bin/sh
case "$*" in
 'vault --help') echo 'usage: wa vault <command>' ;;
 'bind run') echo attached ;;
 '') echo chat ;;
 *) exit 1 ;;
esac
EOF
cat > "$PREFIX/bin/pm" <<'EOF'
#!/bin/sh
[ "$2" = com.termux.boot ] || [ "${API:-0}" = 1 ] || exit 1
echo package:test
EOF
for tool in termux-notification termux-tts-speak termux-battery-status termux-vibrate; do
  printf '#!/bin/sh\nprintf "%%s:" "$*"; cat\n' > "$PREFIX/bin/$tool"
done
printf '#!/bin/sh\nexec /bin/sh "%s" "$@"\n' "$launcher" > "$PREFIX/bin/wa"
chmod 700 "$PREFIX/bin/"* "$WA_TERMUX_INSTALL/wa"
wa() { sh "$launcher" "$@"; }
reject() { if wa "$@" > "$T/out" 2>&1; then echo "unexpected success $1 $2"; exit 1; fi; }
[ "$(wa)" = chat ]
wa mobile status | grep -Fx vault_cli=available
wa mobile storage | grep -q 'Filesystem'
reject mobile battery
grep -q termux_api_app_missing "$T/out"
reject mobile unknown
reject mobile boot enable
export API=1
[ "$(wa mobile vibrate </dev/null)" = '-d 200:' ]
[ "$(wa mobile battery </dev/null)" = ':' ]
[ "$(wa mobile notify '--action do-not-run')" = '--title WA:--action do-not-run' ]
[ "$(wa mobile speak 'two words')" = ':two words' ]
reject mobile notify one two
printf 'fixture' > "$HOME/.wasm-agent/binding.json"
wa mobile boot enable
wa mobile boot enable
wa mobile boot check
hook=$HOME/.termux/boot/90-wa-binding
[ "$(sh "$hook")" = attached ]
rm "$HOME/.wasm-agent/binding.json"
[ -z "$(sh "$hook")" ]
wa mobile boot disable
[ ! -e "$hook" ]
echo foreign > "$hook"
reject mobile boot disable
reject mobile boot enable
[ "$(cat "$hook")" = foreign ]
rm "$hook"; ln -s /dev/null "$hook"
reject mobile boot disable
[ -L "$hook" ]
echo 'mobile controls: PASS'
