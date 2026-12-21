#!/usr/bin/env bash
# IS A PUBLISHED COMMIT ACTUALLY INSTALLABLE BY DOWNLOAD? - every URL the release and its components lock
# name, asked for HEAD, in seconds.
#
# WHY (24/11). Publishing is per landing and covers the node binary only, while a node also needs the
# components bundle named by the sha256 of its components.lock (scripts/lib/deploy-components.sh,
# wa_component_release_tag). A landing that changed the lock therefore published a binary whose components
# bundle was never made - components-df6f97708c72 answered HTTP 404 - and every node without a toolchain
# refused the update, twice a day, with nothing anywhere saying which asset was missing. This file is the
# question that was never asked, in the one place it is cheap: after a publish, before the fleet step.
#
# THREE ANSWERS, NEVER TWO. `published` is an HTTP 200 for the asset; `missing` is a 404; anything else -
# no network, a rate-limited API, a redirect that never resolves, no curl - is `unknown`, and unknown is a
# REFUSAL about the question, not a pass (the row that says `unknown` never claims installable).
#
# ENDPOINTS. Defaults are GitHub's own: the API at https://api.github.com and assets under
# https://github.com/<slug>/releases/download/<tag>/<asset>. Both are overridable (WA_RELEASE_API_BASE,
# WA_RELEASE_DOWNLOAD_BASE) so a fixture can hold a local stand-in - the only way to prove the checks
# without asking the real channel, and how scripts/test-release-completeness.sh runs.
#
# Sourced by scripts/check-release-complete.sh, scripts/publish-node-binaries.sh and scripts/deploy.sh.

# THE BOUND EVERY REQUEST HERE RUNS TO, in seconds. A question this file asks is worth seconds, not a
# hang: `wa update --check` asks it while a person waits (24/11 - its refresh runs to 10 s,
# M.REFRESH_SECONDS in lua/core/update_banner.lua), and a channel that accepts a connection and then says
# nothing must become `unknown` inside that bound rather than hold the command open. WA_RELEASE_SECONDS
# is how a caller states its own; the check's --components mode asks for 10.
wa_release_seconds() {
  local seconds="${WA_RELEASE_SECONDS:-20}"
  case "$seconds" in ''|*[!0-9]*) seconds=20 ;; esac
  [ "$seconds" -ge 1 ] || seconds=1
  printf '%s\n' "$seconds"
}

wa_release_api_base() { printf '%s\n' "${WA_RELEASE_API_BASE:-https://api.github.com}"; }
wa_release_download_base() { printf '%s\n' "${WA_RELEASE_DOWNLOAD_BASE:-https://github.com}"; }

# <slug> <tag> <asset> -> the canonical download URL (the one a node's fetch uses).
wa_release_asset_url() { # <slug> <tag> <asset>
  printf '%s/%s/releases/download/%s/%s\n' "$(wa_release_download_base)" "$1" "$2" "$3"
}

# <url> -> "200", a three-digit status, or "unknown (<why>)". -I first (a HEAD: no body to pay for), and a
# range GET for a host that answers a HEAD with 501/403 (some CDNs do) - the status of the GET's first byte
# is the same answer. Never a redirect followed silently into another host's 200 for another asset: -L is
# used because GitHub's download URLs redirect to a canonical asset host, and the status of the FINAL hop is
# what a node's fetch sees.
wa_release_http_status() { # <url>
  local url="$1" code rc
  command -v curl >/dev/null 2>&1 || { printf 'unknown (no curl)\n'; return 2; }
  code="$(curl -s -o /dev/null -I -L -m "$(wa_release_seconds)" -w '%{http_code}' "$url" 2>/dev/null)"; rc=$?
  # A TRANSFER THAT DID NOT COMPLETE IS NOT AN ANSWER (measured 24/11): a host that accepts the connection
  # and then sends nothing makes curl PRINT the 200 it read from the headers and EXIT 28 when -m cuts the
  # transfer - so the status code alone would call an asset published that the host never sent. The exit
  # status is asked first, and a cut request is `unknown`, never a 200.
  [ "$rc" = 0 ] || { printf 'unknown (the request did not complete: curl %s)\n' "$rc"; return 2; }
  case "$code" in
    200) printf '200\n'; return 0 ;;
  esac
  if [ "$code" = 000 ] || [ -z "$code" ] || [ "$code" = 405 ] || [ "$code" = 501 ] || [ "$code" = 403 ]; then
    code="$(curl -s -o /dev/null -L -m "$(wa_release_seconds)" -r 0-0 -w '%{http_code}' "$url" 2>/dev/null)"; rc=$?
    [ "$rc" = 0 ] || { printf 'unknown (the request did not complete: curl %s)\n' "$rc"; return 2; }
  fi
  case "$code" in
    200|206) printf '200\n'; return 0 ;;
    ''|000) printf 'unknown (no answer from the host)\n'; return 2 ;;
    *) printf '%s\n' "$code"; return 1 ;;
  esac
}

# <slug> <tag> -> "published" (0), "missing" (1, the tag does not exist: HTTP 404) or "unknown (<why>)" (2).
# gh is asked FIRST only when no API base was named: an authenticated view is one request and no rate limit.
# A gh that FAILS is not an answer (a token can be missing while the release exists), so the API is asked
# next - and gh is never asked when the caller pointed the lib somewhere else.
wa_release_tag_state() { # <slug> <tag>
  local slug="$1" tag="$2" code rc
  if [ -z "${WA_RELEASE_API_BASE:-}" ] && command -v gh >/dev/null 2>&1; then
    local gherr
    if gherr=$(gh release view "$tag" -R "$slug" 2>&1 >/dev/null); then printf 'published\n'; return 0; fi
    # GH'S OWN "release not found" IS AN ANSWER (30/11): an authenticated gh said the tag does not exist. Falling
    # through to the TOKENLESS API turned it into "unknown (rate limiting)" once that 60/h quota was spent - the
    # release lane then could not publish a missing components bundle because it could not "ask" about it.
    case "$gherr" in *"release not found"*) printf 'missing\n'; return 1 ;; esac
  fi
  command -v curl >/dev/null 2>&1 || { printf 'unknown (no curl, and gh could not answer)\n'; return 2; }
  code="$(curl -s -o /dev/null -m "$(wa_release_seconds)" -w '%{http_code}' "$(wa_release_api_base)/repos/$slug/releases/tags/$tag" 2>/dev/null)"; rc=$?
  # The exit status first, for the same reason as the asset check: a request cut by the bound is not a 200.
  [ "$rc" = 0 ] || { printf 'unknown (the release API did not answer: curl %s)\n' "$rc"; return 2; }
  case "$code" in
    200) printf 'published\n'; return 0 ;;
    404) printf 'missing\n'; return 1 ;;
    ''|000) printf 'unknown (the release API did not answer)\n'; return 2 ;;
    403|429)
      # THE DOWNLOAD URL IS NOT RATE-LIMITED (30/11: the scratch install of 4fae07d5 by download refused with
      # components_unknown - the tokenless API at 0/60 - while every asset of components-910b215373ee answered 200).
      # A stranger's first install is exactly a tokenless node, so ask the one asset every tag of this kind carries,
      # where a node's own fetch would get it: a 200 there is a published tag. Anything else falls through to the
      # held list and then to unknown, as before - a 404 on one asset is not proof the TAG is missing.
      local probe_asset=""
      case "$tag" in components-*) probe_asset=components.lock ;; node-*) probe_asset="$tag.manifest" ;; esac
      if [ -n "$probe_asset" ] && [ "$(wa_release_http_status "$(wa_release_asset_url "$slug" "$tag" "$probe_asset")" 2>/dev/null)" = 200 ]; then
        printf 'published (its %s answers 200 at the download URL; the API is rate limiting)\n' "$probe_asset"; return 0
      fi
      # A TOKENLESS NODE IS RATE-LIMITED, NOT TOLD THERE IS NO RELEASE (work retry #3, 27/11: `HTTP 403` became
      # `components_unknown: ... unknown is not published`, which turned "I could not ask" into a verdict). The node
      # already keeps a release list it fetched for its own updates; ask that before giving up, and say which source
      # answered so the log cannot be misread later.
      if command -v wa_node_release_list >/dev/null 2>&1 || [ -n "${NODE_BINARIES_LIB:-}" ]; then
        local listed
        listed="$(wa_node_release_list "$slug" 200 2>/dev/null || true)"
        if [ -n "$listed" ]; then
          if printf '%s\n' "$listed" | grep -qx "$tag"; then printf 'published (from the release list the node already holds)\n'; return 0; fi
          # NOT IN A HELD LIST IS NOT "MISSING" (review of this change, 27/11): a list the node already holds can be
          # OLDER than the release being asked about, and "missing" from a stale list is the same wrong verdict as
          # "unknown is not published" - just in the other direction. Only a list fetched after the release existed may
          # say missing, and this function cannot prove the list postdates the tag, so it says unknown and why.
          printf 'unknown (the release API is rate limiting and the tag is not in the list this node already holds, which may predate the release: %s)\n' "$tag"; return 2
        fi
      fi
      printf 'unknown (the release API answered HTTP %s, which is rate limiting, not an answer; the node holds no release list to ask)\n' "$code"; return 2 ;;
    *) printf 'unknown (the release API answered HTTP %s)\n' "$code"; return 2 ;;
  esac
}

# <text on stdin> -> its sha256, or 7 without a sha tool (the identity of a lock, read from a commit).
wa_release_sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print $1}'
  else return 7; fi
}

# <repo> <commit> -> the release tag that publishes the components THIS COMMIT's lock pins. 2 when the lock
# cannot be read from the commit (a shallow clone): an unknown tag is refused, never guessed from the
# publisher's own checkout, which is a different commit the moment a landing moves.
wa_release_components_tag() { # <repo> <commit>
  local repo="$1" commit="$2" sha
  sha="$(git -C "$repo" show "$commit:components.lock" 2>/dev/null | wa_release_sha256_stdin)" || return 2
  [ -n "$sha" ] || return 2
  printf 'components-%s\n' "${sha:0:12}"
}

# <manifest file> -> the asset names a node's fetch reads for the triples the manifest publishes, one per
# line, plus the manifest itself, the sums and the signature. Only rows the manifest really carries: a
# release that publishes one triple is complete with one triple's assets.
wa_release_manifest_assets() { # <manifest>
  local manifest="$1" short triple rows
  short="$(sed -n 's/^source_commit=//p' "$manifest" 2>/dev/null | head -1)"
  short="${short:0:12}"
  [ -n "$short" ] || return 2
  rows="$(awk '!/=/ && NF >= 5 && $1 !~ /^#/ {print $1}' "$manifest")"
  [ -n "$rows" ] || return 2
  printf 'node-%s.manifest\nSHA256SUMS\nSHA256SUMS.sig\n' "$short"
  for triple in $rows; do
    printf 'wa-%s-%s\nwa-sentinel-%s-%s\n' "$triple" "$short" "$triple" "$short"
  done
  return 0
}

# <repo> <commit> [workdir] -> every asset name this commit's node release must carry, on stdout, one per
# line. The manifest is read from <workdir> when it is already there, else fetched (WA_RELEASE_MANIFEST_DIR
# names a directory to read it from). 2 when the manifest itself cannot be read: an unreadable manifest is
# an unanswerable question, never a short list.
wa_release_node_assets() { # <repo> <commit> [workdir]
  local repo="$1" commit="$2" work="${3:-}" short manifest slug file
  short="${commit:0:12}"
  manifest=""
  if [ -n "${WA_RELEASE_MANIFEST_DIR:-}" ] && [ -f "$WA_RELEASE_MANIFEST_DIR/node-$short.manifest" ]; then
    manifest="$WA_RELEASE_MANIFEST_DIR/node-$short.manifest"
  elif [ -n "$work" ] && [ -f "$work/node-$short.manifest" ]; then
    manifest="$work/node-$short.manifest"
  fi
  if [ -z "$manifest" ]; then
    [ -n "$work" ] || return 2
    slug="$(wa_release_repo_slug "$repo")" || return 2
    file="$(wa_release_asset_url "$slug" "node-$short" "node-$short.manifest")"
    mkdir -p "$work" 2>/dev/null || return 2
    curl -fsSL -m "$(wa_release_seconds)" "$file" -o "$work/node-$short.manifest" 2>/dev/null || return 2
    manifest="$work/node-$short.manifest"
  fi
  # An exact lookup must not accept a manifest advertising another source.
  [ "$(sed -n 's/^source_commit=//p' "$manifest")" = "$commit" ] || return 2
  wa_release_manifest_assets "$manifest"
}

# <repo> -> the owner/repo a release lives in: WA_RELEASE_REPO wins, else origin's GitHub slug, else the one
# source of truth every tree in this fleet is a worktree of (the same rule the component fetch uses).
wa_release_repo_slug() { # <repo>
  local repo="$1" url
  if [ -n "${WA_RELEASE_REPO:-}" ]; then printf '%s\n' "$WA_RELEASE_REPO"; return 0; fi
  url="$(git -C "$repo" config --get remote.origin.url 2>/dev/null)"
  case "$url" in
    *github.com[:/]*)
      url="${url##*github.com[:/]}"; url="${url%.git}"
      case "$url" in */*) printf '%s\n' "$url"; return 0 ;; esac ;;
  esac
  printf '%s\n' 'Magaav/wasm-agent'
}

# <repo> <commit> <workdir> -> the completeness verdict for ONE commit, in the format the land report and
# releases.jsonl carry (item 2). One `<status> <asset> <url>` line per asset on stdout, then:
#   complete      0
#   INCOMPLETE    1  and the last line is "<sha12> is NOT installable by download: <asset> missing"
#   unknown       2  when a question could not be answered (never reported as complete)
# <repo> <commit> -> one line per linux index ENTRY the channel carries at that commit: "<tag> <count|unknown> <url>".
#
# WHY THE COUNT IS IN THE INDEX (mission release-node-updates, Fable 25/11). A published bundle that carries
# ZERO install-side scripts cannot be updated from another node at all: the release door execs
# <install>/scripts/release-install.sh, and a node installed from such a bundle answers code 127 (measured on
# v0.1.1 before the bundle carried its doors). The tree that packs the bundle now states how many it derived
# (release-linux.sh writes install_doors into the manifest AND this entry), so the cut's own gate can refuse a
# zero-door release without downloading a 25 MB tarball: this function only reads the index at the commit.
wa_release_bundle_doors() { # <repo> <commit>
  local repo="$1" commit="$2" index
  # ABSENT IS NOT UNKNOWN: a commit that never published a linux bundle has no entry to judge, and that is the
  # normal case for the node-binaries channel every landing publishes to. Only an index that EXISTS and cannot be
  # parsed is unknown (exit 2).
  index="$(git -C "$repo" show "$commit:releases/index-linux.json" 2>/dev/null)" || return 0
  [ -n "$index" ] || return 0
  # THE ENTRY SAYS WHICH SHAPE IT IS, AND THAT IS WHAT DECIDES. An entry written by this code carries
  # entry_version (release-linux.sh writes it next to install_doors), so a NEW entry that does not state a
  # non-negative count is broken and must be refused exactly like a zero. An entry with no entry_version was
  # written by a packer that predated the field (v0.1.1 and earlier), and there the honest answer is unknown,
  # which decides nothing. The shape is read FROM THE ENTRY, not from a flag something else has to set.
  printf '%s' "$index" | python3 -c '
import json,sys
try: doc=json.load(sys.stdin)
except Exception: sys.exit(2)
for r in doc.get("releases") or []:
    v=r.get("entry_version")
    c=r.get("install_doors")
    if isinstance(v,int) and not isinstance(v,bool):
        if isinstance(c,int) and not isinstance(c,bool) and c>=0:
            state = "zero" if c==0 else "n=%d" % c
        else:
            state = "missing"
    else:
        state = "unknown"
    print("%s %s %s" % (r.get("tag") or "?", state, r.get("url") or ""))
' 
}

wa_release_completeness() { # <repo> <commit> <workdir>
  local repo="$1" commit="$2" work="$3" short slug lock_tag names name asset url status rc=0 missing="" unknown=""
  local node_tag indexed cover="" cover_tag cover_source cover_manifest cover_note=""
  short="${commit:0:12}"
  node_tag="node-$short"
  slug="$(wa_release_repo_slug "$repo")" || { printf 'unknown\n'; return 2; }
  if ! names="$(wa_release_node_assets "$repo" "$commit" "$work")"; then
    if command -v wa_node_index_source >/dev/null 2>&1 \
       && indexed="$(wa_node_index_source "$repo" "$commit")" \
       && names="$(wa_release_node_assets "$repo" "$indexed" "$work")"; then
      node_tag="node-${indexed:0:12}"
      cover_note=" ($node_tag is the indexed source of $short)"
      printf 'cover %s %s\n' "$node_tag" "$indexed"
    # NO RELEASE OF ITS OWN IS NOT "NOT INSTALLABLE" WHEN A PUBLISHED RELEASE COVERS IT (03/12). A docs-only commit
    # never gets node-<its sha12>: publish --ensure answers "covered" and the deploy installs the covering release.
    # Whether one covers it is ONE question with ONE owner (scripts/lib/node-binaries.sh, wa_node_release_cover_find:
    # the release's binary_inputs= and lua_inputs= are this commit's), asked here only when that lib is loaded
    # (scripts/check-release-complete.sh loads it); then the COVERING release's assets are the ones a node fetches.
    elif command -v wa_node_release_cover_find >/dev/null 2>&1 && [ -n "$work" ] \
       && cover="$(wa_node_release_cover_find "$repo" "$commit" "$work/cover" 2>/dev/null)"; then
      read -r cover_tag cover_source cover_manifest <<<"$cover"
      names="$(wa_release_manifest_assets "$cover_manifest")"
      node_tag="$cover_tag"
      cover_note=" ($cover_tag covers $short: same binary_inputs= and lua_inputs=, source_commit $cover_source)"
      printf 'cover %s %s\n' "$cover_tag" "$cover_source"
    else
      [ -z "$cover" ] || printf 'nocover %s\n' "$cover"
      printf 'unknown node-%s.manifest could not be read from %s\n' "$short" "$slug"
      printf '%s is NOT installable by download: node-%s.manifest missing (or unreadable)\n' "$short" "$short"
      return 1
    fi
  fi
  for asset in $names; do
    url="$(wa_release_asset_url "$slug" "$node_tag" "$asset")"
    status="$(wa_release_http_status "$url")" || true
    case "$status" in
      200) printf '200 %s %s\n' "$asset" "$url" ;;
      unknown*) printf '%s %s %s\n' "$status" "$asset" "$url"; unknown="$asset"; rc=2 ;;
      *) printf '%s %s %s\n' "$status" "$asset" "$url"; [ -n "$missing" ] || missing="$asset"; rc=1 ;;
    esac
  done
  # THE COMPONENTS BUNDLE, named by the sha256 of the lock AT THAT COMMIT (not the publisher's checkout: the
  # question is what a node deploying THIS commit asks for).
  lock_tag="$(wa_release_components_tag "$repo" "$commit" 2>/dev/null)"
  if [ -z "$lock_tag" ]; then
    printf 'unknown components.lock could not be read at %s\n' "$commit"
    rc=2
  else
    names="$(git -C "$repo" show "$commit:components.lock" 2>/dev/null | awk '/^[[:space:]]*(#|$)/ {next}; $1 != "" && $2 ~ /^[0-9a-f]+$/ {print $1}')"
    if [ -z "$names" ]; then
      printf 'unknown components.lock at %s pins no component\n' "$commit"
      rc=2
    else
      for name in $names; do
        for asset in "$name.wasm" "$name.json"; do
          url="$(wa_release_asset_url "$slug" "$lock_tag" "$asset")"
          status="$(wa_release_http_status "$url")" || true
          case "$status" in
            200) printf '200 %s %s\n' "$asset" "$url" ;;
            unknown*) printf '%s %s %s\n' "$status" "$asset" "$url"; unknown="$asset"; [ "$rc" = 0 ] && rc=2 ;;
            *) printf '%s %s %s\n' "$status" "$asset" "$url"; [ -n "$missing" ] || missing="$lock_tag/$asset"; rc=1 ;;
          esac
        done
      done
      url="$(wa_release_asset_url "$slug" "$lock_tag" components.lock)"
      status="$(wa_release_http_status "$url")" || true
      case "$status" in
        200) printf '200 components.lock %s\n' "$url" ;;
        unknown*) printf '%s components.lock %s\n' "$status" "$url"; unknown="components.lock"; [ "$rc" = 0 ] && rc=2 ;;
        *) printf '%s components.lock %s\n' "$status" "$url"; [ -n "$missing" ] || missing="$lock_tag/components.lock"; rc=1 ;;
      esac
    fi
  fi
  # THE PUBLISHED BUNDLE MUST CARRY THE DOORS A NODE EXECS (mission release-node-updates, Fable 25/11). The tree
  # that packs a bundle may be a FIXTURE and say so (release-linux.sh's door_list_fixture_tree), and that is fine
  # for a test bundle - but a PUBLISHED entry that says install_doors=0 is a release no node can be updated from,
  # whatever the tree claimed about itself. This is the cut's own gate, so it refuses HERE.
  doors_lines="$(wa_release_bundle_doors "$repo" "$commit" 2>/dev/null)"; doors_rc=$?
  if [ "$doors_rc" = 2 ]; then
    printf 'unknown install_doors releases/index-linux.json could not be read at %s\n' "$short"
    [ "$rc" = 0 ] && rc=2
  elif [ -n "$doors_lines" ]; then
    while read -r doors_tag doors_count doors_url; do
      [ -n "$doors_tag" ] || continue
      case "$doors_count" in
        zero) printf '0 install_doors %s %s\n' "$doors_tag" "$doors_url"
              [ -n "$missing" ] || missing="install_doors=0@$doors_tag"
              rc=1 ;;
        missing) # a NEW entry that does not state its count is broken, not old: refuse it like a zero
              printf 'missing install_doors %s %s\n' "$doors_tag" "$doors_url"
              [ -n "$missing" ] || missing="install_doors=missing@$doors_tag"
              rc=1 ;;
        unknown) # written by a packer that predated the field: nothing to judge, and nothing claimed
              printf 'unknown install_doors %s %s\n' "$doors_tag" "$doors_url" ;;
        n=*) printf '200 install_doors %s %s %s\n' "${doors_count#n=}" "$doors_tag" "$doors_url" ;;
      esac
    done <<< "$doors_lines"
  fi
  case "$rc" in
    0) printf 'complete %s and %s answer 200 for every asset%s\n' "$node_tag" "${lock_tag:-the components bundle}" "$cover_note" ;;
    1) printf '%s is NOT installable by download: %s missing\n' "$short" "$missing" ;;
    *) printf '%s: what this commit needs could not be asked (%s); that is not the same as installable\n' "$short" "${unknown:-an unanswerable question}" ;;
  esac
  return "$rc"
}

# A descriptor is not hash-pinned. Reject malformed or mislabelled objects both
# before adding immutable assets and when verifying what was actually served.
wa_release_check_descriptors() {
  python3 - "$1" <<'PY'
import json, pathlib, sys
for path in pathlib.Path(sys.argv[1]).glob('*.json'):
    try:
        obj = json.loads(path.read_text(encoding='utf-8'))
        if not isinstance(obj, dict) or obj.get('name', path.stem) != path.stem:
            raise ValueError('expected a component object with matching name')
    except (OSError, ValueError) as error:
        sys.exit(f'component_descriptor_invalid: {path.name}: {error}')
PY
}

# Publication gate, intentionally stronger than the cheap HEAD-based status
# check. Use a fresh download and the released commit's lock, never a cache or
# the working tree. The component format pins WASM bytes, not JSON descriptors.
# Only the cut supplies a repair file. Return 3 ONLY for a confirmed absent
# tag or a successful download in which every existing asset verified. The
# publisher must corroborate that exact set with its own public URL checks.
wa_release_verify_components() ( # <repo> <commit> <github-slug> [repair-file]
  local repair=${4:-} absent='' rc=0
  local repo="$1" commit="$2" slug="$3" work lock sha tag line name hash bytes seen=0
  local -a patterns=(--pattern components.lock)
  local row='^([a-z0-9][a-z0-9_-]*)[[:blank:]]+([0-9a-f]{64})[[:blank:]]+([1-9][0-9]*)[[:blank:]]*$'
  work=$(mktemp -d "${TMPDIR:-/tmp}/wa-release-components.XXXXXX") || return 2
  trap 'rm -rf -- "$work"' EXIT
  lock="$work/expected.lock"
  git -C "$repo" show "$commit:components.lock" > "$lock" || return 2
  sha=$(wa_release_sha256_stdin < "$lock") || return 2
  tag="components-${sha:0:12}"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    if ! [[ "$line" =~ $row ]]; then
      printf 'component_lock_invalid: %s has a row without an exact hash and size\n' "$commit" >&2
      return 2
    fi
    name=${BASH_REMATCH[1]}
    if [ -e "$work/$name.pin" ]; then
      printf 'component_lock_invalid: duplicate %s\n' "$name" >&2
      return 2
    fi
    printf '%s %s\n' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" > "$work/$name.pin" || return 2
    patterns+=(--pattern "$name.wasm" --pattern "$name.json")
    seen=$((seen + 1))
  done < "$lock"
  [ "$seen" -gt 0 ] || { printf 'component_lock_invalid: no pins at %s\n' "$commit" >&2; return 2; }
  mkdir "$work/assets" || return 2
  if ! gh release download "$tag" --repo "$slug" --dir "$work/assets" "${patterns[@]}"; then
    printf 'component_release_unavailable: %s could not be downloaded\n' "$tag" >&2
    [ -n "$repair" ] || return 2
    # A failed transfer of an existing tag, even a partial one, is not a gap.
    local partial
    partial=$(ls -A "$work/assets") || return 2
    [ -z "$partial" ] || return 2
    wa_release_tag_state "$slug" "$tag" >/dev/null || rc=$?
    [ "$rc" = 1 ] || return 2
    printf 'new-tag\n' > "$repair" || return 2
    return 3
  fi
  if [ ! -e "$work/assets/components.lock" ]; then
    printf 'component_release_missing: %s/components.lock\n' "$tag" >&2
    absent=' components.lock'
  elif ! cmp -s "$lock" "$work/assets/components.lock"; then
    printf 'component_release_lock_mismatch: %s/components.lock differs\n' "$tag" >&2
    return 1
  fi
  local pin actual asset
  for pin in "$work"/*.pin; do
    name=${pin##*/}; name=${name%.pin}
    read -r hash bytes < "$pin" || return 2
    for asset in "$name.wasm" "$name.json"; do
      if [ ! -e "$work/assets/$asset" ]; then
        printf 'component_release_missing: %s/%s\n' "$tag" "$asset" >&2
        absent+=" $asset"
      fi
    done
    [ -e "$work/assets/$name.wasm" ] || continue
    actual=$(wc -c < "$work/assets/$name.wasm" | tr -d '[:space:]') || return 2
    if [ "$actual" != "$bytes" ]; then
      printf 'component_size_mismatch: %s/%s.wasm has %s bytes, expected %s\n' "$tag" "$name" "$actual" "$bytes" >&2
      return 1
    fi
    actual=$(wa_release_sha256_stdin < "$work/assets/$name.wasm") || return 2
    if [ "$actual" != "$hash" ]; then
      printf 'component_hash_mismatch: %s/%s.wasm\n' "$tag" "$name" >&2
      return 1
    fi
  done
  wa_release_check_descriptors "$work/assets" || return 1
  if [ -n "$absent" ]; then
    [ -n "$repair" ] || return 1
    printf '%s\n' "$absent" > "$repair" || return 2
    return 3
  fi
  printf 'verified %s: released lock and %s component asset pairs\n' "$tag" "$seen"
)
