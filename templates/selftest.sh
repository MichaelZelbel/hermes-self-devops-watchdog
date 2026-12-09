#!/usr/bin/env bash
# ==============================================================================
# Hermes Self Watchdog: the healer liveness probe.
#
# Asks the watchdog Hermes to say one word. If it cannot, the healer is down,
# and every repair the operator layer would file goes nowhere. This is the
# check the August 2026 incident lacked: eight days of green reports while a
# shared, expired sign-in killed every repair job at login.
#
# Exit codes:
#   0  the healer answered
#   20 the healer did not answer (alert sent, if notify.sh is reachable)
#
# JUDGED BY OUTPUT, NOT BY EXIT CODE. `hermes -z` exits 0 when it reached no
# model at all; the error goes to stdout. So the probe looks for the word.
#
# Overrides (env vars):
#   HERMES_BIN        hermes CLI (default: ~/.local/bin/hermes)
#   WATCHDOG_HOME     HERMES_HOME of the watchdog profile
#                     (default: ~/.hermes/profiles/watchdog)
#   PROBE_TIMEOUT     seconds allowed for the answer (default: 120)
#   LOG_FILE          (default: /var/log/hermes-watchdog/selftest.log)
#   STATE_DIR         (default: /var/lib/hermes-watchdog)
#   NOTIFY            path to notify.sh (default: beside this script)
#   ALERT_EVERY       re-alert interval while down, seconds (default: 21600)
#   OPERATOR_CMD      prefix that runs a command AS the gateway user with the
#                     watchdog profile selected, for a floor that runs from
#                     root's cron over a service user's Hermes, e.g.
#                     "sudo -n -u ai -H env HERMES_HOME=/home/ai/.hermes/profiles/watchdog"
#                     (default: empty; run directly with HERMES_HOME=WATCHDOG_HOME)
# ==============================================================================

set -uo pipefail

HERMES_BIN="${HERMES_BIN:-$HOME/.local/bin/hermes}"
WATCHDOG_HOME="${WATCHDOG_HOME:-$HOME/.hermes/profiles/watchdog}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-120}"
LOG_FILE="${LOG_FILE:-/var/log/hermes-watchdog/selftest.log}"
STATE_DIR="${STATE_DIR:-/var/lib/hermes-watchdog}"
NOTIFY="${NOTIFY:-$(dirname "$0")/notify.sh}"
ALERT_EVERY="${ALERT_EVERY:-21600}"
OPERATOR_CMD="${OPERATOR_CMD:-}"

# The agent cage, when this host has it: agent-cage (from kit-bootstrap,
# https://github.com/MichaelZelbel/kit-bootstrap, `agent-cage.sh install` as root)
# runs the one-shot in its own cage, at most one CPU core, and ends it together
# with everything it started once PROBE_TIMEOUT plus a minute is up, even if this
# script is gone by then. Without it, `timeout` below still bounds the call.
# Added after 2026-09-21, when an agent's command outlived its caller for 5.4
# days. AGENT_CAGE_BIN picks another binary; an empty one switches the cage off.
AGENT_CAGE_BIN="${AGENT_CAGE_BIN-$(command -v agent-cage 2>/dev/null || echo /usr/local/bin/agent-cage)}"
CAGE=""
if [ -n "$AGENT_CAGE_BIN" ] && [ -x "$AGENT_CAGE_BIN" ]; then
  case "$PROBE_TIMEOUT" in
    ''|*[!0-9]*) CAGE="$AGENT_CAGE_BIN --max 1h --" ;;
    *) CAGE="$AGENT_CAGE_BIN --max $((PROBE_TIMEOUT + 60))s --" ;;
  esac
fi

mkdir -p "$(dirname "$LOG_FILE")" "$STATE_DIR" 2>/dev/null || true
ts()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { printf '%s | %s\n' "$(ts)" "$*" >> "$LOG_FILE"; }

# Redact anything that looks like a bearer token or key before it can reach a
# log or an alert. The probe's output is model text; it should never carry a
# secret, and this makes sure a surprising error message cannot either.
# Token shapes (added 2026-12-09; the old list caught only sk-, eyJ, ghp_, xox?-): sk-/eyJ/GitHub (ghp_ gho_ ghu_ ghs_ ghr_ github_pat_)/GitLab glpat-/Slack xox?- xapp-, AWS AKIA keys, Telegram bot tokens (<digits>:<30+ chars>, which sit inside https://api.telegram.org/bot<token>/ URLs that httpx logs at INFO) and Discord bot tokens (three dot-separated parts). The same line is in notify.sh, selftest.sh and run-prompt.sh on purpose, so the install layout stays one file each; tests/test-notify.sh checks they are identical.
redact() { sed -E 's/((sk-|eyJ|gh[opusr]_|github_pat_|glpat-|xapp-|xox[a-z]-)[A-Za-z0-9._-]{8,}|AKIA[0-9A-Z]{16}|[0-9]{6,12}:[A-Za-z0-9_-]{30,}|[A-Za-z0-9_-]{23,28}\.[A-Za-z0-9_-]{6,7}\.[A-Za-z0-9_-]{27,})/[redacted]/g'; }

alert() {
  # Rate-limited: one alert when it goes down, then one every ALERT_EVERY.
  local stamp="$STATE_DIR/selftest.down-since" now last
  now="$(date +%s)"
  if [ -f "$stamp" ]; then
    last="$(cat "$STATE_DIR/selftest.last-alert" 2>/dev/null || echo 0)"
    [ $((now - last)) -ge "$ALERT_EVERY" ] || return 0
  else
    printf '%s\n' "$now" > "$stamp"
  fi
  printf '%s\n' "$now" > "$STATE_DIR/selftest.last-alert"
  if [ -x "$NOTIFY" ]; then
    printf '%s\n' "$1" | "$NOTIFY" >> "$LOG_FILE" 2>&1 || log "notify failed"
  fi
}

recovered() {
  if [ -f "$STATE_DIR/selftest.down-since" ]; then
    rm -f "$STATE_DIR/selftest.down-since" "$STATE_DIR/selftest.last-alert"
    log "healer answered again; clearing the down marker"
    # The all-clear is sent, not kept quiet (2026-12-09): the person was paged when it
    # went down, and word-derived status used to class this line "recovered on its own",
    # which is sent nowhere, so they never learned it came back.
    [ -x "$NOTIFY" ] && printf '%s\n' "Hermes DevOps: repaired. Self-check: the healer answers again." \
      | NOTIFY_STATUS="self-repair is back up" NOTIFY_ACT="Nothing to do; this closes the earlier alert." "$NOTIFY" >> "$LOG_FILE" 2>&1
  fi
}

if [ ! -x "$HERMES_BIN" ]; then
  msg="SELF-HEALING IS DOWN: there is no hermes program at $HERMES_BIN, so every repair job this watchdog files goes into a queue nothing can run. Reinstall Hermes as the gateway user."
  log "$msg"; alert "$msg"; exit 20
fi

if [ -z "$OPERATOR_CMD" ] && [ ! -d "$WATCHDOG_HOME" ]; then
  msg="SELF-HEALING IS DOWN: the watchdog profile is missing at $WATCHDOG_HOME. Run: hermes profile create watchdog"
  log "$msg"; alert "$msg"; exit 20
fi

# shellcheck disable=SC2086  # OPERATOR_CMD and CAGE are deliberate word-split prefixes
if [ -n "$OPERATOR_CMD" ]; then
  out="$(cd / && $CAGE timeout "$PROBE_TIMEOUT" $OPERATOR_CMD "$HERMES_BIN" -z "reply with the single word: ok" </dev/null 2>&1 | redact)"
else
  out="$(cd / && HERMES_HOME="$WATCHDOG_HOME" $CAGE timeout "$PROBE_TIMEOUT" "$HERMES_BIN" -z "reply with the single word: ok" </dev/null 2>&1 | redact)"
fi
rc=$?

# The word, on its own, somewhere in the output. Session banners and a
# `session_id:` line are normal and ignored.
if printf '%s\n' "$out" | grep -qiwE 'ok'; then
  log "healer answered (rc=$rc)"
  recovered
  exit 0
fi

# rc is informational only, because a failed one-shot exits 0. Say why we
# think it failed from the output, in one line, and where the fix lands.
why="$(printf '%s' "$out" | grep -iE 'failed|error|rate limit|unauthori|expired|no credential|not logged|timed out|timeout' | head -1)"
[ -n "$why" ] || why="$(printf '%s' "$out" | tail -1)"
[ -n "$why" ] || why="no output within ${PROBE_TIMEOUT}s"
msg="SELF-HEALING IS DOWN, so nothing below this line repairs itself: the watchdog Hermes could not answer one word (rc=$rc: ${why}). The floor still restarts a dead gateway, but no diagnosis and no bounded repair will run until this is fixed. If the sign-in expired: as the gateway user, run hermes auth add <provider> --type oauth --no-browser and type the code; the watchdog profile shares that store."
log "$msg"
alert "$msg"
exit 20
