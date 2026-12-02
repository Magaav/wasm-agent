#!/usr/bin/env bash
# HOW OLD MAIN'S LAST REAL VERDICT IS, in one line - and whether that is too old to trust.
#
#   bash scripts/health-line.sh [--record <file>] [--repo <checkout>] [--behind <n>] [--max-age <seconds>]
#
# A wrapper, not a second program: the line is `scripts/main-health.sh --line`, so the one program that WRITES the
# shared record is the one that describes it (one record, one writer). It exists under its own name because
# ~/Work/missions/status.sh prints it, and a status line should not have to know how main-health parses arguments.
# Exit 0 fresh, 1 RED (no record, not judged, past N landings - default 2 - or past an hour).
set -uo pipefail
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec bash "$here/main-health.sh" --line "$@"
