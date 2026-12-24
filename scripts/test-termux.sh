#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
prefix="$work/prefix"
install="$prefix/opt/wasm-agent-preview"
mkdir -p "$install/ui" "$install/bin" "$prefix/bin" "$work/home/.wasm-agent"
cp "$root/scripts/termux/wa" "$install/bin/wa"
chmod +x "$install/bin/wa"
printf '<html></html>\n' > "$install/ui/index.html"
cat > "$install/wa" <<'EOF'
#!/usr/bin/env sh
printf 'native:%s\n' "$*"
EOF
chmod +x "$install/wa"
cat > "$prefix/bin/rg" <<'EOF'
#!/usr/bin/env sh
exit 0
EOF
chmod +x "$prefix/bin/rg"
printf 'WASM_AGENT_LLM_API_KEY=preserved-key\n' > "$work/home/.wasm-agent/env"

export PREFIX="$prefix" HOME="$work/home" WASM_AGENT_HOME="$work/home" PATH="$prefix/bin:$PATH"
[[ $(sh "$install/bin/wa") == 'native:' ]]
help=$(sh "$install/bin/wa" help)
[[ $(sh "$install/bin/wa" --help) == "$help" && $(sh "$install/bin/wa" -h) == "$help" ]]
[[ "$help" == *'wa setup'* ]]
delegated=$(sh "$install/bin/wa" status one)
[[ "$delegated" == 'native:status one' ]]
doctor=$(sh "$install/bin/wa" doctor)
[[ "$doctor" == *'UI assets: present'* ]]
[[ "$doctor" == *'Configuration: present'* ]]

printf 'Phone agent\n%s\nhttps://provider.example/v1\nmodel-name\n\n' "$work/home" | sh "$install/bin/wa" setup >/dev/null 2>&1
grep -q '^WASM_AGENT_DISPLAY_NAME=Phone agent$' "$work/home/.wasm-agent/env"
grep -q '^WASM_AGENT_LLM_API_KEY=preserved-key$' "$work/home/.wasm-agent/env"
mode=$(stat -c '%a' "$work/home/.wasm-agent/env")
permission_skip=0
# `uname -s` on the Windows development hosts is MSYS_NT-* or CYGWIN_NT-*, not only MINGW*:
# those hosts cannot represent a POSIX mode at all, so the 600 assertion is skipped and
# counted rather than reported as a failure.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) permission_skip=1 ;;
  *) [[ "$mode" == 600 ]] ;;
esac

# The terminal profile is app-wide: no implicit changes, no overwriting a
# user edit on rerun/undo, no following links, and no provider configuration.
profile=$HOME/.termux
backup=$profile/.wa-profile-v1
terminal() { sh "$install/bin/wa" setup terminal "$@"; }
refuse_terminal() {
  local expected=$1; shift
  if terminal "$@" > "$work/refused" 2>&1; then echo "unexpected terminal success: $*" >&2; exit 1; fi
  grep -Fq "$expected" "$work/refused"
}
refuse_terminal terminal_asset_missing
cp -R "$root/assets/terminal" "$install/terminal"
[[ $(terminal --preview) == *'ALL Termux sessions'* ]]
[[ $(sh "$install/bin/wa" doctor terminal) == *'different or absent'* ]]
[[ ! -e $profile ]]
refuse_terminal terminal_usage --oops
mkdir "$profile"
printf 'reader font\n' > "$profile/font.ttf"
cp "$profile/font.ttf" "$work/original"
cp "$HOME/.wasm-agent/env" "$work/provider"
# A failed second rename cannot leave only the new face in place.
export REAL_MV=$(command -v mv)
cat > "$prefix/bin/mv" <<'EOF'
#!/usr/bin/env sh
for arg do
  if [ "$arg" = "$HOME/.termux/colors.properties" ]; then
    echo 'injected rename failure' >&2
    exit 1
  fi
done
exec "$REAL_MV" "$@"
EOF
chmod +x "$prefix/bin/mv"
refuse_terminal 'injected rename failure'
"$REAL_MV" "$prefix/bin/mv" "$work/fail-mv"
cmp "$profile/font.ttf" "$work/original"
[[ ! -e $profile/colors.properties && ! -e $profile/.wa-profile-lock ]]
terminal >/dev/null
cmp "$profile/font.ttf" "$install/terminal/WA-Mono-Regular.ttf"
cmp "$profile/colors.properties" "$install/terminal/colors.properties"
[[ $(sh "$install/bin/wa" doctor terminal) == *'Files: match'* ]]
terminal >/dev/null
cmp "$backup/original-font.ttf" "$work/original"
printf 'reader edit\n' >> "$profile/colors.properties"
refuse_terminal terminal_user_edit
refuse_terminal terminal_user_edit --undo
cmp "$profile/font.ttf" "$install/terminal/WA-Mono-Regular.ttf"
grep -q 'reader edit' "$profile/colors.properties"
cp "$install/terminal/colors.properties" "$profile/colors.properties"
cp "$backup/original-font.ttf" "$work/backup-copy"
printf 'broken backup\n' >> "$backup/original-font.ttf"
refuse_terminal terminal_backup_damaged --undo
cp "$work/backup-copy" "$backup/original-font.ttf"
terminal --undo >/dev/null
cmp "$profile/font.ttf" "$work/original"
[[ ! -e $backup && ! -e $profile/colors.properties ]]
if [[ $permission_skip == 0 ]]; then
  mv "$profile/font.ttf" "$work/outside"
  ln -s "$work/outside" "$profile/font.ttf"
  refuse_terminal terminal_unsafe_path
  cmp "$work/original" "$work/outside"
  rm "$profile/font.ttf"
fi
printf 'foreground=#123456\n' > "$profile/colors.properties"
terminal >/dev/null
mv "$install/terminal" "$work/offline"
"$REAL_MV" "$work/fail-mv" "$prefix/bin/mv"
refuse_terminal 'injected rename failure' --undo
rm "$prefix/bin/mv"
cmp "$profile/font.ttf" "$work/offline/WA-Mono-Regular.ttf"
cmp "$profile/colors.properties" "$work/offline/colors.properties"
[[ -d $backup && ! -e $profile/.wa-profile-lock ]]
terminal --undo >/dev/null
[[ $(cat "$profile/colors.properties") == 'foreground=#123456' ]]
mv "$work/offline" "$install/terminal"
cmp "$work/provider" "$HOME/.wasm-agent/env"
echo 'termux terminal profile: preview, apply, edit protection, damaged backup, rollback on apply/undo and restore ok'

ui_output=$(sh "$install/bin/wa" ui --no-open --port 18899)
[[ "$ui_output" == *'native:serve --port 18899 --client-port 18900'* ]]
bash -n "$root/scripts/install-termux.sh"
sh -n "$root/scripts/termux/wa"
sh -n "$root/scripts/termux/wa-update.sh"
sh -n "$root/scripts/termux/release-lib.sh"
bash -n "$root/scripts/termux/adopt-existing.sh"
bash -n "$root/scripts/termux/bootstrap.sh"
bash -n "$root/scripts/termux/install-bundle.sh"
bash -n "$root/scripts/termux/cross-build-android.sh"
bash -n "$root/scripts/test-termux-mobile.sh"
bash -n "$root/scripts/test-termux-update.sh"
bash -n "$root/scripts/test-termux-bundle.sh"
bash -n "$root/scripts/test-termux-release-fetch.sh"
# The Android section of the README is where the one command lives: if the script it names
# is renamed, the documented command must not keep pointing at nothing.
grep -q 'scripts/termux/bootstrap.sh' "$root/README.md"
if [[ "$permission_skip" == 1 ]]; then
  printf '%s\n' 'termux launcher: 17 passed, 1 skipped (POSIX mode semantics unavailable on Windows); Android build and runtime skipped on this non-Android host'
else
  printf '%s\n' 'termux launcher: 18 passed, 0 skipped; Android build and runtime skipped on this non-Android host'
fi

# Exercise the vault, API and boot commands with a mock runtime and Android tools.
bash "$root/scripts/test-termux-mobile.sh"
# The updater has its own fixture suite - a fake upstream, a pre-existing installation
# carrying identity and state, and the real switch - because that behaviour is too large
# to bolt onto the launcher contracts above.
bash "$root/scripts/test-termux-update.sh"
# So does the prebuilt-bundle installer: a fabricated Android bundle, the pasted hash, every
# refusal, the byte-for-byte backup and the switch. Neither suite can prove that a
# cross-built Android binary runs; that is the device step.
bash "$root/scripts/test-termux-bundle.sh"
# And so does the published-release channel `wa update` now uses first: a real local bundle
# served from file:// URLs, a real index, the hash refusal and the loud build fallback. It
# uses no network, so it proves the channel's own logic and not the HTTPS transport.
bash "$root/scripts/test-termux-release-fetch.sh"
