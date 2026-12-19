#!/usr/bin/env bash
# THE INSTALL PROOF MUST ACCEPT A DETACHED CHECKOUT (06/12). The landing lane checks out the landed commit, so the
# canonical tree is usually detached, and `fatal: ref HEAD is not a symbolic ref` refused to prove a source that was
# exactly right - the operator's reconcile died on it. What makes a source is the COMMIT: equal to HEAD, to
# origin/main and to the remote's main; a checkout parked on a side branch is still not the source.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); fail=0
trap 'rm -rf "$T"' EXIT
git init -q --bare "$T/origin.git"
git init -q "$T/work"
cd "$T/work" || exit 1
git config user.email t@example.com; git config user.name t
git remote add origin "$T/origin.git"
printf 'hello\n' > file.txt
git add file.txt && git commit -qm first
git branch -q -M main && git push -q origin main
git --git-dir="$T/origin.git" symbolic-ref HEAD refs/heads/main
head=$(git rev-parse HEAD)
prove() { node --input-type=module -e "import {sourceIdentity} from 'file://$ROOT/scripts/sentinel-install-proof.mjs'; try { const r=sourceIdentity(process.argv[1],process.argv[2]); console.log('ok '+r.resolved_commit.slice(0,8)); } catch (e) { console.log('refused '+e.message); }" "$1" "${2:-}"; }
# (1) detached at the exact commit: accepted
git checkout -q --detach "$head"
out=$(prove "$T/work" "$head")
case "$out" in ok\ *) echo "ok   detached HEAD at the landed commit is accepted" ;; *) echo "FAIL detached HEAD: $out"; fail=1 ;; esac
# (2) a side branch at the same commit: refused (a parked checkout is not the source)
git checkout -q -b side "$head"
out=$(prove "$T/work" "$head")
case "$out" in *source_main_mismatch*) echo "ok   a symbolic head that is not main is refused" ;; *) echo "FAIL side branch: $out"; fail=1 ;; esac
# (2b) the deployed commit is BEHIND main now (a landing advanced it while the install ran): still the source
cd "$T/work" >/dev/null
git checkout -q --detach main && printf 'later\n' > later.txt && git add later.txt && git commit -qm later && git push -q origin main
git checkout -q --detach "$head"
out=$(prove "$T/work" "$head")
case "$out" in ok\ *) echo "ok   a commit that main moved past is still accepted" ;; *) echo "FAIL behind main: $out"; fail=1 ;; esac
# (3) a dirty tree: refused
git checkout -q --detach "$head"; printf 'dirty\n' >> file.txt
out=$(prove "$T/work" "$head")
case "$out" in *source_dirty*) echo "ok   a dirty tree is refused" ;; *) echo "FAIL dirty: $out"; fail=1 ;; esac
exit "$fail"
