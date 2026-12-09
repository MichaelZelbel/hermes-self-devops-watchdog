#!/usr/bin/env bash
# ==============================================================================
# Hermes Self Watchdog: run one operator prompt as a one-shot under the
# watchdog profile, and judge the run by what came back.
#
# Usage: run-prompt.sh <hourly-quick-repair|six-hour-deep-check|update-maintenance>
#
# `hermes -z` exits 0 whether or not it reached a model, so this wrapper reads
# the output: an API failure line means the operator did not run, and that is
# reported through notify.sh as a self-healing problem, not swallowed.
#
# Overrides (env vars):
#   REPO           this repository's checkout (default: parent of this script's dir)
#   HERMES_BIN     (default: ~/.local/bin/hermes)
#   WATCHDOG_HOME  (default: ~/.hermes/profiles/watchdog)
#   RUN_TIMEOUT    seconds (default: 900)
#   LOG_DIR        (default: /var/log/hermes-watchdog)
#   NOTIFY         (default: beside this script)
#   OPERATOR_CMD   prefix that runs the one-shot AS the gateway user with the watchdog
#                  profile selected (see selftest.sh); default empty
#   FLOOR_LOG      the floor's log, named to the operator (default: $STATE_DIR/floor.log,
#                  the premium runner's layout; the bare floor writes LOG_FILE, by
#                  default /var/log/hermes-watchdog/quick.log, so set this to that)
#   FLOOR_STATE    the floor's state file (default: $STATE_DIR/watchdog.log); set it
#                  EMPTY when the bare floor runs alone, which keeps no such file
# ==============================================================================

set -uo pipefail

REPO="${REPO:-$(cd "$(dirname "$0")/.." && pwd)}"
HERMES_BIN="${HERMES_BIN:-$HOME/.local/bin/hermes}"
WATCHDOG_HOME="${WATCHDOG_HOME:-$HOME/.hermes/profiles/watchdog}"
RUN_TIMEOUT="${RUN_TIMEOUT:-900}"
LOG_DIR="${LOG_DIR:-/var/log/hermes-watchdog}"
NOTIFY="${NOTIFY:-$(dirname "$0")/notify.sh}"
OPERATOR_CMD="${OPERATOR_CMD:-}"

# The agent cage, when this host has it: agent-cage (from kit-bootstrap,
# https://github.com/MichaelZelbel/kit-bootstrap, `agent-cage.sh install` as root)
# runs the one-shot in its own cage, at most one CPU core, and ends it together
# with everything it started once RUN_TIMEOUT plus a minute is up, even if this
# script is gone by then. Without it, `timeout` below still bounds the call.
# Added after 2026-09-21, when an agent's command outlived its caller for 5.4
# days. AGENT_CAGE_BIN picks another binary; an empty one switches the cage off.
AGENT_CAGE_BIN="${AGENT_CAGE_BIN-$(command -v agent-cage 2>/dev/null || echo /usr/local/bin/agent-cage)}"
CAGE=""
if [ -n "$AGENT_CAGE_BIN" ] && [ -x "$AGENT_CAGE_BIN" ]; then
  case "$RUN_TIMEOUT" in
    ''|*[!0-9]*) CAGE="$AGENT_CAGE_BIN --max 1h --" ;;
    *) CAGE="$AGENT_CAGE_BIN --max $((RUN_TIMEOUT + 60))s --" ;;
  esac
fi

name="${1:-}"
case "$name" in
  hourly-quick-repair|six-hour-deep-check|update-maintenance) ;;
  *) echo "run-prompt: unknown prompt '$name'" >&2; exit 2 ;;
esac
prompt_file="$REPO/prompts/$name.md"
[ -f "$prompt_file" ] || { echo "run-prompt: missing $prompt_file" >&2; exit 2; }
mkdir -p "$LOG_DIR" 2>/dev/null || true
log="$LOG_DIR/$name.log"
STATE_DIR="${STATE_DIR:-$REPO/.state}"
FLOOR_LOG="${FLOOR_LOG:-$STATE_DIR/floor.log}"
FLOOR_STATE="${FLOOR_STATE-$STATE_DIR/watchdog.log}"
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Token shapes (added 2026-12-09; the old list caught only sk-, eyJ, ghp_, xox?-): sk-/eyJ/GitHub (ghp_ gho_ ghu_ ghs_ ghr_ github_pat_)/GitLab glpat-/Slack xox?- xapp-, AWS AKIA keys, Telegram bot tokens (<digits>:<30+ chars>, which sit inside https://api.telegram.org/bot<token>/ URLs that httpx logs at INFO) and Discord bot tokens (three dot-separated parts). The same line is in notify.sh, selftest.sh and run-prompt.sh on purpose, so the install layout stays one file each; tests/test-notify.sh checks they are identical.
redact() { sed -E 's/((sk-|eyJ|gh[opusr]_|github_pat_|glpat-|xapp-|xox[a-z]-)[A-Za-z0-9._-]{8,}|AKIA[0-9A-Z]{16}|[0-9]{6,12}:[A-Za-z0-9_-]{30,}|[A-Za-z0-9_-]{23,28}\.[A-Za-z0-9_-]{6,7}\.[A-Za-z0-9_-]{27,})/[redacted]/g'; }

# --- Paths are stated, not assumed (added 2026-09-03 after a live miss) ------
# The prompts named `hermes-devops-runbook.md` and `templates/notify.sh` by
# relative path and trusted the operator to be sitting in the kit. On the
# author's own host two scheduled runs reported "Runbook hermes-devops-runbook.md
# was not found on disk" and "templates/notify.sh not found; this run is
# recorded as a local note only". The second one is an alert the buyer never
# received. Every one of those paths is known here, so it is handed over here,
# and no run depends any more on where the one-shot happens to start.
render_prompt() {
  cat <<HEADER
## Paths on this host

These are absolute and correct. Use them as given. Do not look for these files
by relative path, and do not report one as missing until you have looked here.

- kit root:          $REPO
- runbook:           $REPO/hermes-devops-runbook.md
- send an alert:     $NOTIFY
- the floor's log:   $FLOOR_LOG
$( [ -n "$FLOOR_STATE" ] && printf -- '- the floor%ss state: %s\n' "'" "$FLOOR_STATE" )- self-check log:    $LOG_DIR/selftest.log
- this run's log:    $log

HEADER
  cat "$prompt_file"
}

# shellcheck disable=SC2086  # OPERATOR_CMD and CAGE are deliberate word-split prefixes
if [ -n "$OPERATOR_CMD" ]; then
  out="$(cd "$REPO" && $CAGE timeout "$RUN_TIMEOUT" $OPERATOR_CMD "$HERMES_BIN" -z "$(render_prompt)" </dev/null 2>&1 | redact)"
else
  out="$(cd "$REPO" && HERMES_HOME="$WATCHDOG_HOME" $CAGE timeout "$RUN_TIMEOUT" "$HERMES_BIN" -z "$(render_prompt)" </dev/null 2>&1 | redact)"
fi
rc=$?
{
  printf '%s | run %s (rc=%s)\n' "$(ts)" "$name" "$rc"
  printf '%s\n' "$out"
  printf '%s | end %s\n' "$(ts)" "$name"
} >> "$log"

# The operator did not run at all: say so, as a self-healing problem. Two shapes,
# both measured: an exit-0 one-shot whose stdout carries the API failure, and
# (Hermes 0.21.0, Run 10, 2026-09-02) an exit-1 "agent failed: No Codex credentials
# stored. Run `hermes auth` to authenticate." So: the pattern OR a non-zero exit.
#
# Anchored to the start of a line, and the anchor is the whole point (fixed
# 2026-09-03). The pattern used to match the bare word `credential` anywhere in
# the output. On the author's host a deep check that ran perfectly, reached the
# model, found the host healthy and correctly decided to send nothing, listed
# "ttyd PID 405604 still exposes a credential on its command line" among its
# findings. This wrapper read that word, threw the report away and sent
# "SELF-HEALING IS DOWN: the six-hour-deep-check run did not reach a model" to
# the operator instead. A finding the operator reports is not an error the
# runner suffered, and the difference is that a real failure IS the output,
# at the start of a line, rather than a phrase inside a paragraph of one.
FAIL_RE='^[[:space:]]*(✗[[:space:]]*)?(API call failed|agent failed|hermes( -z)?:|Rate limit reached|Authentication failed|Unauthorized|Not logged in|No [A-Za-z]+ credentials|Run .hermes auth.)'

# A run stopped at the cap is a SLOW run, not a dead one. `timeout` returns 124,
# and if the operator was talking when the axe fell it plainly reached a model,
# so "SELF-HEALING IS DOWN ... did not reach a model" would be a false alarm of
# the same family this file has already produced twice. Measured on the author's
# host 2026-09-03: a routine hourly run took 2 minutes, and the next one, which
# had an actual gateway restart to explain, took 12.5 against a 15-minute cap.
# A cap that is nearly reached on a working host is a tripwire, so it says what
# it is and what to change. A timeout with NOTHING to show still falls through
# to the down path below, because that one really did produce no diagnosis.
if [ "$rc" -eq 124 ] && [ -n "$out" ]; then
  msg="The $name run was stopped at its ${RUN_TIMEOUT}s limit while it was still working. It reached the model, so self-healing is up; this run just did not get to finish, and whatever it had not checked yet went unchecked. The floor is unaffected and still restarts a dead gateway. If this repeats, raise RUN_TIMEOUT in the cron environment."
  [ -x "$NOTIFY" ] && printf '%s\n' "$msg" | "$NOTIFY" >>"$log" 2>&1
  exit 21
fi
if [ "$rc" -ne 0 ] || printf '%s' "$out" | grep -qiE "$FAIL_RE"; then
  why="$(printf '%s' "$out" | grep -iE "$FAIL_RE" | head -1)"; [ -n "$why" ] || why="exit $rc: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
  msg="SELF-HEALING IS DOWN: the $name run did not reach a model ($why). The floor still restarts a dead gateway; no diagnosis ran."
  [ -x "$NOTIFY" ] && printf '%s\n' "$msg" | "$NOTIFY" >>"$log" 2>&1
  exit 20
fi
if [ -z "$out" ]; then
  msg="SELF-HEALING IS DOWN: the $name run produced no output within ${RUN_TIMEOUT}s."
  [ -x "$NOTIFY" ] && printf '%s\n' "$msg" | "$NOTIFY" >>"$log" 2>&1
  exit 20
fi
exit 0
