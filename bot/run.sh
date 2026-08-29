#!/bin/bash
# Daily Robinhood trading bot runner.
#
# Task (arg 1):  entry (default) | exit
#   entry = once at the open; the entry model picks & buys per policy.md
#   exit  = intraday monitor; the exit model checks the open position and
#           sells on take-profit/stop per exit-policy.md (never buys).
#           Market-hours only.
#
# Live/paper gate (both tasks):
#   - bot/STOP present -> HALT (nothing runs, entry or exit)
#   - bot/LIVE present -> LIVE (real orders)
#   - neither          -> PAPER (reads + logs intended action, places nothing) [default]
#
# Controls:
#   touch bot/LIVE / rm bot/LIVE   # arm / disarm real trading
#   touch bot/STOP                 # kill switch (halts entry AND exit)
set -uo pipefail

# Paths derive from this script's own location (bot/run.sh), so moving the
# checkout doesn't silently break the run. pwd -P resolves symlinks.
BOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJ_DIR="$(dirname "$BOT_DIR")"
LOG_DIR="$BOT_DIR/logs"
STOP_FILE="$BOT_DIR/STOP"
LIVE_FILE="$BOT_DIR/LIVE"
MCP_CONFIG="$PROJ_DIR/.mcp.json"
ACCOUNT_ENV="$BOT_DIR/account.env"

mkdir -p "$LOG_DIR"
TASK="${1:-entry}"

STAMP="$(date '+%Y-%m-%d %H:%M:%S %Z')"
DAYLOG="$LOG_DIR/$(date '+%Y-%m-%d').log"

# --- Account number, injected into the policy prompt below. Kept in a
#     gitignored file rather than hardcoded in policy.md/exit-policy.md. ---
if [ ! -f "$ACCOUNT_ENV" ]; then
  echo "[$STAMP] FATAL: $ACCOUNT_ENV missing. Copy bot/account.env.example -> bot/account.env and fill in your Agentic account number." >> "$DAYLOG"
  exit 1
fi
# shellcheck disable=SC1090
source "$ACCOUNT_ENV"
if [ -z "${ACCOUNT_NUMBER:-}" ] || [ "$ACCOUNT_NUMBER" = "REPLACE_WITH_YOUR_AGENTIC_ACCOUNT_NUMBER" ]; then
  echo "[$STAMP] FATAL: ACCOUNT_NUMBER not set in $ACCOUNT_ENV." >> "$DAYLOG"
  exit 1
fi

# --- Kill switch (highest priority) ---
if [ -f "$STOP_FILE" ]; then
  echo "[$STAMP] HALTED ($TASK): STOP file present. No action." >> "$DAYLOG"
  exit 0
fi

# --- Market-hours gate (deterministic, BOTH tasks). The policy's SPY-quote
#     check is only a holiday backstop and has proven skippable by the model,
#     so don't even start claude outside the regular session. Machine is on
#     Pacific time; weekday 06:30-13:00 PT == 09:30-16:00 ET regular hours.
dow=$(date +%u)              # 1=Mon .. 7=Sun
hm=$((10#$(date +%H%M)))     # base-10 HHMM, e.g. 0930 -> 930
if [ "$dow" -gt 5 ] || [ "$hm" -lt 630 ] || [ "$hm" -gt 1300 ]; then
  if [ "$TASK" = "exit" ]; then
    exit 0                     # exit monitor runs many times/day: skip silently
  fi
  # entry runs once/day: leave a trail rather than exiting silently
  echo "[$STAMP] SKIPPED ($TASK): outside regular trading hours (Mon-Fri 06:30-13:00 PT). Nothing run." >> "$DAYLOG"
  SKIP_SUMMARY="SUMMARY: $(date '+%Y-%m-%d') | market closed | NO ACTION | run fired outside regular trading hours (run.sh gate)"
  echo "$SKIP_SUMMARY" >> "$DAYLOG"
  echo "$SKIP_SUMMARY" >> "$LOG_DIR/summary.log"
  exit 0
fi

# --- The entry run keeps the Mac awake through the session (~6.5h) so the
#     intraday exit monitor can fire. Best-effort: closed-lid/battery may override.
if [ "$TASK" = "entry" ]; then
  /usr/bin/caffeinate -dimsu -t 23400 >/dev/null 2>&1 &
fi

# --- Live/paper from the LIVE flag (hard gate) ---
if [ -f "$LIVE_FILE" ]; then MODE="live"; else MODE="dry"; fi

# --- Per-task config ---
# Verify these are still valid model IDs (`claude --model list` or the docs)
# before relying on them — they will drift over time.
case "$TASK" in
  entry) POLICY="$BOT_DIR/policy.md";      MODEL="claude-opus-4-8" ;;
  exit)  POLICY="$BOT_DIR/exit-policy.md"; MODEL="claude-haiku-4-5-20251001" ;;
  *) echo "[$STAMP] unknown task '$TASK'" >> "$DAYLOG"; exit 1 ;;
esac

READ_TOOLS="mcp__robinhood-trading__get_accounts,mcp__robinhood-trading__get_portfolio,mcp__robinhood-trading__get_equity_positions,mcp__robinhood-trading__get_equity_quotes,mcp__robinhood-trading__get_equity_historicals,mcp__robinhood-trading__get_equity_orders,mcp__robinhood-trading__get_equity_tradability,mcp__robinhood-trading__search,mcp__robinhood-trading__review_equity_order"
WRITE_TOOLS="mcp__robinhood-trading__place_equity_order,mcp__robinhood-trading__cancel_equity_order"

PROMPT="$(cat "$POLICY")"
PROMPT="${PROMPT//\{\{ACCOUNT_NUMBER\}\}/$ACCOUNT_NUMBER}"
if [ "$MODE" = "dry" ]; then
  TOOLS="$READ_TOOLS"
  PROMPT="$PROMPT

# PAPER MODE
Order tools are unavailable. Do NOT attempt to place or cancel anything. In the SUMMARY line, state exactly what order you WOULD place."
else
  TOOLS="$READ_TOOLS,$WRITE_TOOLS"
fi

echo "[$STAMP] === RUN START (task=$TASK, mode=$MODE, model=$MODEL) ===" >> "$DAYLOG"

# Resolve binaries to absolute paths. launchd's PATH is minimal and omits
# Homebrew (/opt/homebrew/bin on Apple Silicon), where coreutils' `timeout` lives.
CLAUDE_BIN="$(command -v claude || true)"
if [ -z "$CLAUDE_BIN" ]; then
  for c in "$HOME/.local/bin/claude" "$HOME/.claude/local/claude" /opt/homebrew/bin/claude /usr/local/bin/claude; do
    if [ -x "$c" ]; then CLAUDE_BIN="$c"; break; fi
  done
fi
if [ -z "$CLAUDE_BIN" ]; then
  echo "[$STAMP] FATAL: could not find the claude CLI on PATH or common install locations." >> "$DAYLOG"
  exit 1
fi
TIMEOUT_BIN=""
for c in /opt/homebrew/bin/timeout /opt/homebrew/bin/gtimeout /usr/local/bin/timeout /usr/local/bin/gtimeout timeout gtimeout; do
  if command -v "$c" >/dev/null 2>&1; then TIMEOUT_BIN="$(command -v "$c")"; break; fi
done

if [ -n "$TIMEOUT_BIN" ]; then
  "$TIMEOUT_BIN" 300 "$CLAUDE_BIN" -p "$PROMPT" \
    --allowedTools "$TOOLS" \
    --mcp-config "$MCP_CONFIG" \
    --model "$MODEL" \
    --output-format text >> "$DAYLOG" 2>&1 < /dev/null
  RC=$?
else
  echo "[$STAMP] WARN: no timeout binary found; running without a hard timeout" >> "$DAYLOG"
  "$CLAUDE_BIN" -p "$PROMPT" \
    --allowedTools "$TOOLS" \
    --mcp-config "$MCP_CONFIG" \
    --model "$MODEL" \
    --output-format text >> "$DAYLOG" 2>&1 < /dev/null
  RC=$?
fi

grep -h '^SUMMARY:' "$DAYLOG" | tail -1 >> "$LOG_DIR/summary.log" 2>/dev/null

echo "" >> "$DAYLOG"
echo "[$(date '+%Y-%m-%d %H:%M:%S %Z')] === RUN END (task=$TASK, mode=$MODE, exit $RC) ===" >> "$DAYLOG"
exit $RC
