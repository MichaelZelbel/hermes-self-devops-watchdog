#!/usr/bin/env bash
# notify.sh through a stub `hermes send`: delivery, failure, empty, redaction.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; }

cat > "$W/bin/hermes" <<'EOF'
#!/usr/bin/env bash
# records argv and stdin; SEND_RC decides the exit; SEND_OUT the printed text
printf '%s\n' "$*" > "$STUB_ARGS"
cat > "$STUB_BODY"
printf '%s\n' "${SEND_OUT:-sent}"
exit "${SEND_RC:-0}"
EOF
chmod +x "$W/bin/hermes"
export STUB_ARGS="$W/args" STUB_BODY="$W/body"

# GODSPEED_NOTIFY points at nothing on purpose: on a mission control host the real /usr/local/bin/mc-notify
# exists, "auto" would pick it, and cases 1-10 would test that host instead of this script.
# NOTIFY_DEDUP_SECONDS=0: several cases send the same one-letter message, and since the
# alert policy of v1.0.10 a repeat inside the window is deliberately not sent again.
run() { GODSPEED_NOTIFY="$W/no-godspeed-notify-here" STATE_DIR="$W/state" NOTIFY_DEDUP_SECONDS=0 HERMES_BIN="$W/bin/hermes" SEND_HOME="$W/home" ALERT_TARGET="${TARGET:-telegram}" LOG_FILE="$W/notify.log" bash "$HERE/templates/notify.sh" "$@" 2>"$W/err" >/dev/null; echo $?; }

[ "$(run "gateway restarted")" = "0" ] && ok "1 a message is sent and exit is 0" || bad "1 send failed"
grep -q -- "-t telegram" "$W/args" && ok "2 the default target is telegram" || bad "2 target wrong" "$(cat "$W/args")"
grep -q "gateway restarted" "$W/body" && ok "3 the body reaches hermes send on stdin" || bad "3 body missing"
[ "$(printf 'piped text' | GODSPEED_NOTIFY="$W/no-godspeed-notify-here" STATE_DIR="$W/state" HERMES_BIN="$W/bin/hermes" SEND_HOME="$W/home" LOG_FILE="$W/notify.log" bash "$HERE/templates/notify.sh" 2>/dev/null >/dev/null; echo $?)" = "0" ] && grep -q "piped text" "$W/body" && ok "4 stdin works when no argument is given" || bad "4 stdin path broken"
[ "$(SEND_RC=1 SEND_OUT="Error: no such target" run "x")" = "30" ] && ok "5 a failed send is exit 30" || bad "5 failure passed as delivery"
[ "$(SEND_RC=0 SEND_OUT="failed to deliver" run "x")" = "30" ] && ok "6 an error printed with exit 0 is still not delivery (output is tested)" || bad "6 exit code trusted"
[ "$(run "")" = "30" ] && ok "7 an empty message is refused" || bad "7 empty message sent"
run "token leak eyJhbGciOiJSUzI1NiJ9.secretsecret" >/dev/null
grep -q "secretsecret" "$W/body" && bad "8 a token reached the message" "$(cat "$W/body")" || ok "8 a token-shaped string is redacted before sending"
[ "$(TARGET="discord:#ops" run "x")" = "0" ] && grep -q -- "-t discord:#ops" "$W/args" && ok "9 ALERT_TARGET overrides the platform" || bad "9 override ignored"
grep -q "sent to" "$W/notify.log" && ok "10 deliveries are logged without the full body" || bad "10 no log line"

# --- the way across to mc-notify (2026-09-17) --------------------------------
# Until this date notify.sh hopped through `sudo -n` unconditionally, under a comment
# claiming the kit installs the rule. No kit ever did. Now the hop happens only where a
# rule already exists, or where the host says so; and a failure carries its own words.
cat > "$W/bin/mc-notify" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$HN_ARGS"
[ -n "${HN_ERR:-}" ] && { echo "$HN_ERR" >&2; exit 1; }
exit 0
EOF
cat > "$W/bin/sudo" <<'EOF'
#!/usr/bin/env bash
# a stub: `-n -l <cmd>` answers SUDO_RULE_RC (0 = a rule exists); anything else runs it
printf 'sudo %s\n' "$*" >> "$SUDO_LOG"
if [ "${1:-}" = "-n" ] && [ "${2:-}" = "-l" ]; then exit "${SUDO_RULE_RC:-1}"; fi
[ "${1:-}" = "-n" ] && shift
exec "$@"
EOF
chmod +x "$W/bin/mc-notify" "$W/bin/sudo"
export HN_ARGS="$W/hn-args" SUDO_LOG="$W/sudo.log"
godspeed() { : > "$SUDO_LOG"; rm -f "$HN_ARGS"; PATH="$W/bin:$PATH" NOTIFY_SENDER=mc-notify GODSPEED_NOTIFY="$W/bin/mc-notify" LOG_FILE="$W/notify.log" STATE_DIR="$W/state" bash "$HERE/templates/notify.sh" "$@" 2>"$W/err" >/dev/null; echo $?; }
ran_through_sudo() { grep -q "^sudo -n $W/bin/mc-notify" "$SUDO_LOG"; }

if [ "$(id -u)" -eq 0 ]; then
  ok "11-16 skipped: root needs no way across, so there is nothing to choose (run as the service user)"
else
  [ "$(SUDO_RULE_RC=1 godspeed "needs a look")" = "0" ] && [ -f "$HN_ARGS" ] && ! ran_through_sudo \
    && ok "11 no rule for this binary: mc-notify is called directly, nothing hops" || bad "11 hopped through sudo without a rule" "$(cat "$SUDO_LOG")"
  [ "$(SUDO_RULE_RC=0 godspeed "needs a look")" = "0" ] && ran_through_sudo \
    && ok "12 a rule that already exists is used" || bad "12 an existing rule was ignored" "$(cat "$SUDO_LOG")"
  [ "$(SUDO_RULE_RC=0 NOTIFY_SUDO="" godspeed "needs a look")" = "0" ] && [ -f "$HN_ARGS" ] && [ ! -s "$SUDO_LOG" ] \
    && ok "13 NOTIFY_SUDO=\"\" never hops and never even asks sudo" || bad "13 sudo was touched although the host said never" "$(cat "$SUDO_LOG")"
  [ "$(SUDO_RULE_RC=1 NOTIFY_SUDO="sudo -n" godspeed "needs a look")" = "0" ] && ran_through_sudo && ! grep -q -- "-n -l" "$SUDO_LOG" \
    && ok "14 NOTIFY_SUDO=\"sudo -n\" always hops, without probing" || bad "14 the explicit hop was not taken" "$(cat "$SUDO_LOG")"
  grep -q -- "--lane card" "$HN_ARGS" && ok "15 the card lane still reaches mc-notify with its arguments" || bad "15 arguments lost" "$(cat "$HN_ARGS" 2>/dev/null)"
  NOTIFY_STATUS="repaired automatically" HN_ERR="mc-notify: cannot read /etc/godspeed/secret: Permission denied" SUDO_RULE_RC=1 godspeed "restarted it" >/dev/null
  grep -q "Permission denied" "$W/notify.log" \
    && ok "16 when the ledger is not reached, the log carries mc-notify's own words" || bad "16 the cause was swallowed" "$(tail -2 "$W/notify.log")"
fi

# --- the bot lane says what the person does (2026-10-08) ---------------------
# mc-notify delivers nothing on the bot lane without --act (its gate R-050), and
# until 2026-10-08 notify.sh never passed one, so every urgent alert went to a log.
NOTIFY_SUDO="" NOTIFY_DEDUP_SECONDS=0 NOTIFY_STATUS="still down, needs you" godspeed "the gateway stayed down" >/dev/null
grep -q -- "--lane bot" "$HN_ARGS" && grep -q -- "--act Tell Mission Control to look at it now, or to leave it." "$HN_ARGS" \
  && ok "17 an urgent alert goes on the bot lane with what to do about it" || bad "17 the bot lane carried no --act" "$(cat "$HN_ARGS" 2>/dev/null)"
NOTIFY_SUDO="" NOTIFY_DEDUP_SECONDS=0 NOTIFY_STATUS="still down, needs you" NOTIFY_ACT="Approve the rollback." godspeed "the gateway stayed down" >/dev/null
grep -q -- "--act Approve the rollback." "$HN_ARGS" && ok "18 NOTIFY_ACT says it in the caller's words" || bad "18 NOTIFY_ACT ignored" "$(cat "$HN_ARGS" 2>/dev/null)"

# --- statuses derived from words (2026-12-09) ---------------------------------
# status_of <message>: the status notify.sh derives, read from its log line. Dedup off.
status_of() {
  : > "$W/s.log"
  GODSPEED_NOTIFY="$W/no-godspeed-notify-here" STATE_DIR="$W/sstate" NOTIFY_DEDUP_SECONDS=0 HERMES_BIN="$W/bin/hermes" SEND_HOME="$W/home" LOG_FILE="$W/s.log" bash "$HERE/templates/notify.sh" "$1" >/dev/null 2>&1
  sed -E 's/^[^|]*\| (sent to [a-z]+ \(|kept quiet \()([^)]*)\).*/\2/' "$W/s.log" | tail -1
}
expect_status() { # expect_status <label> <status> <message>
  local got; got="$(status_of "$3")"
  [ "$got" = "$2" ] && ok "$1" || bad "$1" "wanted '$2', got '$got' for: $3"
}
expect_status "19 a plain repair report is quiet" "recovered on its own" "Hermes DevOps: repaired. Self-check: healer answered."
expect_status "20 'not recovered' is not quiet" "needs a person" "gateway restart did not help, not recovered"
expect_status "21 'could not be repaired' is not quiet" "needs a person" "The gateway could not be repaired by the floor"
expect_status "22 'unresolved' is not quiet" "needs a person" "Disk pressure is unresolved after cleanup"
expect_status "23 'unable to' is not quiet" "needs a person" "Hermes DevOps: repaired the service but unable to verify the model"
expect_status "24 \"couldn't\" and 'cannot' are not quiet" "needs a person" "I couldn't get it back, cannot repaired"
expect_status "25 'still failing' is not quiet" "needs a person" "update repaired, but the cron job is still failing"
expect_status "26 'did not recover' is not quiet" "needs a person" "the gateway was repaired on paper but did not recover"
expect_status "27 'still down' in lower case is urgent" "still down, needs you" "the gateway is still down after two restarts"
expect_status "28 'stays down' is urgent" "still down, needs you" "it stays down whatever I do"
expect_status "29 'stayed down' is urgent" "still down, needs you" "the gateway stayed down"
expect_status "30 'still unreachable' is urgent" "still down, needs you" "the host is still unreachable"
expect_status "31 'is down' in lower case is urgent" "still down, needs you" "the Telegram connection is down"
expect_status "32 upper-case DOWN is still urgent" "still down, needs you" "gateway DOWN"
expect_status "33 SELF-HEALING IS DOWN keeps its own status" "self-repair is down, needs you" "SELF-HEALING IS DOWN: no hermes"
for w in "the shutdown finished fine" "download of the update done" "countdown to the next window" "a breakdown of the disk use"; do
  g="$(status_of "$w")"; [ "$g" != "still down, needs you" ] && ok "34 bare lower-case down in '$w' does not page" || bad "34 '$w' paged"
done
for w in "the model is downloading the update" "the cache is downgraded now"; do
  g="$(status_of "$w")"; [ "$g" != "still down, needs you" ] && ok "34b 'is down' inside a longer word does not page: '$w'" || bad "34b '$w' paged"
done
expect_status "34c 'is down.' with punctuation is urgent" "still down, needs you" "the gateway is down."
expect_status "34d a daily summary with a failure is not kept quiet" "needs a person" "Daily summary: 4 restarts; the cron job is still failing"
[ "$(NOTIFY_STATUS="repaired automatically" status_of "not recovered, could not repair, still down")" = "repaired automatically" ] \
  && ok "35 a caller's NOTIFY_STATUS beats all of it" || bad "35 NOTIFY_STATUS was overridden"
[ "$(NOTIFY_STATUS="self-repair is back up" status_of "Hermes DevOps: repaired. Self-check: the healer answers again.")" = "self-repair is back up" ] \
  && ok "36 'self-repair is back up' is delivered (it is in the default urgent list)" || bad "36 the all-clear was not sent"

# --- duplicate suppression keys on the whole message (2026-12-09) -------------
# runD: dedup ON, shared state, so a repeat inside the window is really suppressed.
runD() { rm -f "$W/args"; GODSPEED_NOTIFY="$W/no-godspeed-notify-here" STATE_DIR="$W/dstate" NOTIFY_DEDUP_SECONDS=3600 HERMES_BIN="$W/bin/hermes" SEND_HOME="$W/home" LOG_FILE="$W/d.log" bash "$HERE/templates/notify.sh" "$1" >/dev/null 2>&1; [ -f "$W/args" ] && echo sent || echo dropped; }
rm -rf "$W/dstate"
[ "$(runD "Hermes DevOps: needs the operator
Disk /var is 91% full at 04:17:22, pid 2231")" = "sent" ] && ok "37 the first card-class alert is sent" || bad "37 first alert dropped"
[ "$(runD "Hermes DevOps: needs the operator
The certificate for the dashboard expires soon")" = "sent" ] \
  && ok "38 a DIFFERENT alert with the same first line is also sent" || bad "38 a different alert was dropped as a duplicate"
[ "$(runD "Hermes DevOps: needs the operator
Disk /var is 91% full at 04:17:22, pid 2231")" = "dropped" ] && ok "39 the identical alert is suppressed" || bad "39 an exact repeat was sent"
[ "$(runD "Hermes DevOps: needs the operator
Disk /var is 94% full at 05:20:41, pid 2290")" = "dropped" ] \
  && ok "40 the same alert with only other numbers (time, percent, pid) is suppressed" || bad "40 changing numbers defeated dedup"

# --- secret masking: every token shape, identical in all three files (2026-12-09) ---
grab() { grep -m1 -F "redact() { sed -E" "$HERE/templates/$1"; }
[ -n "$(grab notify.sh)" ] && [ "$(grab notify.sh)" = "$(grab selftest.sh)" ] && [ "$(grab notify.sh)" = "$(grab run-prompt.sh)" ] \
  && ok "41 the redaction expression is byte-identical in notify.sh, selftest.sh and run-prompt.sh" || bad "41 the three redaction expressions differ"
eval "$(grab notify.sh)"
tg="123456789:AAH-abcdefghijklmnopqrstuvwxyz_0123456"
# assembled from parts so GitHub push protection does not mistake the fixture for a real token
dc="$(printf '%s.%s.%s' MTA1MjM0NTY3ODkwMTIzNDU2 GabcDe abcdefghijklmnopqrstuvwxyz0123456789)"
for t in "sk-abcdefghijklmnop" "eyJhbGciOiJSUzI1NiJ9.payloadpayload" "ghp_abcdefghijklmnopqrst" "gho_abcdefghijklmnopqrst" "ghu_abcdefghijklmnopqrst" \
         "ghs_abcdefghijklmnopqrst" "ghr_abcdefghijklmnopqrst" "github_pat_11ABCDEFG0abcdefghijkl_mnopqrstuvwxyz" "glpat-abcdefghijklmnopqrst" \
         "xoxb-1234567890-abcdefghij" "xapp-1-A0123456789-abcdefghij" "AKIAIOSFODNN7EXAMPLE" "$tg" "$dc" "https://api.telegram.org/bot$tg/getUpdates"; do
  o="$(printf 'x %s y\n' "$t" | redact)"
  case "$o" in *"[redacted]"*) ;; *) bad "42 not redacted: $t" "$o"; continue ;; esac
  # nothing of the secret part may survive
  case "$o" in *abcdefghijkl*|*AAH-abc*|*IOSFODNN7*|*payloadpayload*|*GabcDe*) bad "42 part of the token survived: $t" "$o" ;; *) ok "42 redacted: ${t%%[:_.-]*}..." ;; esac
done
[ "$(printf 'at 12:34 session 20260902_abcdef code a.b.c ratio 3:1 id 1234567:short' | redact)" = 'at 12:34 session 20260902_abcdef code a.b.c ratio 3:1 id 1234567:short' ] \
  && ok "43 ordinary text (times, session ids, ratios) is left alone" || bad "43 ordinary text was redacted" "$(printf 'at 12:34 session 20260902_abcdef' | redact)"

printf '\n  %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
