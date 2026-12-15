#!/usr/bin/env bash
# The row record's two 15/12 fixes (scripts/lib/recorded-readers.sh), each red on the code before them:
#   1. a LISTING changes only by name: an edit to a file that was there at the record's tree selects no row through
#      "its record lists <dir>/"; an added file does.
#   2. the FRESHEST record that fits is read: <git common dir>/wa-factory/records/rows.tsv (main-health writes it after
#      every run of main) wins over the committed records/rows.tsv when it is newer and in HEAD's history.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-recorded-listing.XXXXXX"); trap 'rm -rf "$work"' EXIT
fail=0; n=0
ok() { n=$((n+1)); if [ "$1" = 0 ]; then echo "ok - $2"; else echo "FAIL $2"; fail=$((fail+1)); fi; }
cd "$work" && git init -q . && git config user.email t@t && git config user.name t
mkdir -p records d && echo a > d/a && echo x > lone.txt
git add -A && git commit -qm base && base=$(git rev-parse HEAD)
rec() { printf '# generator scripts/records-from-ledger.mjs\n# run fixture\n# tree %s\n# schema 1: <row>\t<digest>\t<inputs>\t<dirs>\n' "$1"
        printf 'scripts/test-lister.lua\tdd\tlone.txt\td\n'; printf 'scripts/test-reader.lua\tdd\td/a\t\n'; }
rec "$base" > records/rows.tsv; git add -A && git commit -qm record
. "$here/scripts/lib/recorded-readers.sh"
echo b >> d/a
hits=$(wa_recorded_readers d/a)
printf '%s\n' "$hits" | grep -q '^scripts/test-reader.lua	reads	d/a$'; ok $? "a row that READ the edited file is selected"
printf '%s\n' "$hits" | grep -q '^scripts/test-lister.lua'; [ $? = 1 ]; ok $? "an edit to a file that was there selects no row through a listing (got: $hits)"
echo new > d/b
hits=$(wa_recorded_readers d/b)
printf '%s\n' "$hits" | grep -q '^scripts/test-lister.lua	lists	d/$'; ok $? "an ADDED file selects the row that listed its directory (got: $hits)"
git checkout -q -- d/a; rm -f d/b
# 2. the fresh record: same tree as HEAD's parent, different content
common=$(git rev-parse --path-format=absolute --git-common-dir); mkdir -p "$common/wa-factory/records"
git commit -q --allow-empty -m later; later=$(git rev-parse HEAD)
{ printf '# generator scripts/records-from-ledger.mjs\n# run fresh\n# tree %s\n# schema 1: x\n' "$later"; printf 'scripts/test-fresh.lua\tdd\tlone.txt\t\n'; } > "$common/wa-factory/records/rows.tsv"
[ "$(wa_recorded_file)" = "$common/wa-factory/records/rows.tsv" ]; ok $? "the fresher record in the factory's data is read ($(wa_recorded_file))"
wa_recorded_readers lone.txt | grep -q '^scripts/test-fresh.lua'; ok $? "and its rows answer"
# ABSOLUTE (health 15/12): in a canonical checkout --git-common-dir is ".git"; a relative record path is wrong
# from any other directory (main-health's generator wrote into "$tree/.git/..." and failed with ENOTDIR).
case "$(wa_recorded_file)" in /*) ok 0 "the factory record's path is absolute" ;; *) ok 1 "the factory record's path is absolute (got $(wa_recorded_file))" ;; esac
grep -q 'rev-parse --path-format=absolute --git-common-dir' "$here/scripts/main-health.sh"; ok $? "main-health writes the record to an absolute directory"
{ printf '# generator scripts/records-from-ledger.mjs\n# run other\n# tree %s\n# schema 1: x\n' "0000000000000000000000000000000000000000"; } > "$common/wa-factory/records/rows.tsv"
[ "$(wa_recorded_file)" = records/rows.tsv ]; ok $? "a factory record not in HEAD's history is never read: the committed one is"
WA_RECORDED_ROWS=/elsewhere/rows.tsv; [ "$(wa_recorded_file)" = /elsewhere/rows.tsv ]; ok $? "WA_RECORDED_ROWS still names a record outright"; unset WA_RECORDED_ROWS
[ "$fail" = 0 ] && echo "recorded-listing ok ($n checks)" || echo "recorded-listing: $fail of $n failed"
exit $(( fail > 0 ))
