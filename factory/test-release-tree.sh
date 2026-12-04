#!/usr/bin/env bash
# factory/release-tree.sh: dry says what is missing and changes nothing; --apply makes all three items true from
# the checkout; a second dry is ready; a checkout with nothing to copy is refused by name. No network: the incoming
# remote is a local bare repository and `node` (the assets provisioner) is a stub that writes a receipt.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
S=$(mktemp -d /tmp/test-release-tree.XXXXXX); trap 'rm -rf "$S"' EXIT
fail=0; pass=0
ok() { if eval "$2"; then pass=$((pass+1)); else echo "FAIL: $1"; fail=1; fi; }
export HOME=$S/home GIT_CONFIG_NOSYSTEM=1 WA_INSTALL_DIR=$S/none; unset WA_LAND_REPO WA_RELEASE_REPO WA_LAND_INCOMING
mkdir -p "$HOME" "$S/bin"
cat > "$S/bin/node" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"; dir=${@: -1}; mkdir -p "$dir" && echo '{}' > "$dir/receipt.json"
EOF
chmod +x "$S/bin/node"; export PATH="$S/bin:$PATH" STUB_LOG=$S/node.log
g() { git -c init.defaultBranch=main "$@"; }
g init -q --bare "$S/incoming.git"
g init -q "$S/checkout"; git -C "$S/checkout" config user.name Tester; git -C "$S/checkout" config user.email t@example.org
git -C "$S/checkout" commit -q --allow-empty -m base
git -C "$S/checkout" remote add oc-in "$S/incoming.git"; git -C "$S/checkout" push -q oc-in main:refs/heads/main main:refs/heads/change/x
git -C "$S/checkout" fetch -q oc-in
g clone -q "$S/checkout" "$S/tree"
RT="bash $HERE/release-tree.sh --repo $S/tree --from $S/checkout"

out=$($RT 2>&1); code=$?
ok "dry on an unprepared tree exits 1" '[ $code = 1 ]'
ok "dry names the missing remote and the URL it would copy" 'grep -q "incoming: missing (would add oc-in = $S/incoming.git" <<<"$out"'
ok "dry names the missing assets" 'grep -q "assets: missing" <<<"$out"'
ok "dry names the missing identity and whose it would copy" 'grep -q "identity: missing (would set Tester <t@example.org>" <<<"$out"'
ok "dry added no remote" '[ -z "$(git -C $S/tree remote | grep oc-in)" ]'
ok "dry set no identity" '[ -z "$(git -C $S/tree config --local user.name)" ]'
ok "dry ran no provisioner" '[ ! -s $STUB_LOG ]'

out=$($RT --apply 2>&1); code=$?
ok "apply exits 0" '[ $code = 0 ]'
ok "apply says ready" 'grep -q "release-tree: ready" <<<"$out"'
ok "the remote is the checkout's URL" '[ "$(git -C $S/tree remote get-url oc-in)" = "$S/incoming.git" ]'
ok "its branches were fetched" 'git -C $S/tree rev-parse -q --verify refs/remotes/oc-in/change/x >/dev/null'
ok "the identity is local to the tree" '[ "$(git -C $S/tree config --local user.email)" = t@example.org ]'
ok "the global config was not touched" '[ ! -e $HOME/.gitconfig ]'
ok "the assets are under the tree's common git dir" '[ -f $S/tree/.git/codemode-assets/pi-1.2.0-quickjs-3.6.2/receipt.json ]'
ok "through the pinned provisioner" 'grep -q "provision-codemode-assets.mjs" $STUB_LOG'

out=$($RT 2>&1); code=$?
ok "a second dry run is ready" '[ $code = 0 ] && grep -q "incoming: ok" <<<"$out" && grep -q "assets: ok" <<<"$out" && grep -q "identity: ok" <<<"$out"'

g init -q "$S/bare-checkout"; g clone -q "$S/checkout" "$S/tree2"
out=$(bash "$HERE/release-tree.sh" --repo "$S/tree2" --from "$S/bare-checkout" --apply 2>&1); code=$?
ok "a checkout with nothing to copy is not ready" '[ $code = 1 ]'
ok "and says so by name for the remote" 'grep -q "refused(no_incoming_url)" <<<"$out"'
ok "and for the identity" 'grep -q "refused(no_identity)" <<<"$out"'
out=$(bash "$HERE/release-tree.sh" --repo "$S/nowhere" 2>&1); code=$?
ok "no tree is a refusal by name" '[ $code = 2 ] && grep -q "refused(no_tree)" <<<"$out"'
out=$(WA_INSTALL_DIR=$S/inst bash -c "mkdir -p $S/inst && echo $S/tree > $S/inst/runtime-worktree.txt && bash $HERE/release-tree.sh --from $S/checkout" 2>&1); code=$?
ok "with no --repo it reads runtime-worktree.txt (the tree M.repo() uses)" '[ $code = 0 ] && grep -q "tree $S/tree," <<<"$out"'

[ $fail = 0 ] && echo "release-tree ok ($pass checks)" || { echo "release-tree FAILED"; exit 1; }
