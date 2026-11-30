#!/usr/bin/env bash
# THE RELEASE LANE'S SERVICE BODY (Fable 30/11: "do not leave the artifact build to a human"). Run by orch-release
# (factory/units.sh, shape=path): activated when health appends a request row to <canonical .git>/wa-factory/
# artifacts.tsv, and by a 10-min timer as a safety net. It builds, signs and publishes the newest health-green
# commit with scripts/factory-artifact.sh build - in the background lane, under the stall watchdog, newest request
# wins, one build at a time (its own flock; a second activation while one runs exits at once).
#
# Its environment is ONE file, ~/.wasm-agent/lane/release.env (0600, written by factory/release-env.sh), read by the
# unit's EnvironmentFile and by nothing else: no ship, health or test process may read it (scripts/live-home-guard.sh
# fails a suite row that opens anything under ~/.wasm-agent/lane/). This script never prints its values.
set -uo pipefail
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
repo=${WA_RELEASE_REPO:-$HOME/wasm-agent/checkout}
if [ -z "${WA_VAULT_ADMIN_URL:-}" ] || { [ -z "${WA_VAULT_ADMIN_TOKEN_FILE:-}" ] && [ -z "${WA_VAULT_ADMIN_TOKEN:-}" ]; }; then
  echo "release lane: refused(no_release_env): WA_VAULT_ADMIN_URL and a token source are not in this environment; the unit reads them from ~/.wasm-agent/lane/release.env (factory/release-env.sh --apply)" >&2
  exit 2
fi
exec bash "$here/scripts/factory-artifact.sh" --repo "$repo" build
