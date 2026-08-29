# Setup: zero to a running paper-trading bot

## 1. Robinhood side

1. You need a primary Robinhood brokerage account in good standing. If you
   don't have one yet, sign up at robinhood.com — regular KYC/ID-verification
   process, nothing special for this.
2. Once that account exists, enroll in **Agentic Trading**:
   https://robinhood.com/us/en/agentic-trading/
   This opens a separate, dedicated "Agentic" sub-account — your bot only ever
   touches that account, never your primary one. Fund it with only the amount
   you're willing to have an LLM trade autonomously.
3. This enrollment requires a desktop browser for the initial setup/OAuth —
   do this step on the same Mac you'll run the bot from.

## 2. Claude Code side

1. Install Claude Code locally if you haven't:
   `npm install -g @anthropic-ai/claude-code` (or see docs.claude.com).
2. Install GNU coreutils: `brew install coreutils`. `bot/run.sh` uses its
   `timeout` binary to hard-kill a stuck `claude -p` after 300s. Without it the
   bot still runs, but uncapped, and logs `WARN: no timeout binary found` — a
   poor failure mode for an unattended, scheduled, real-money job.
3. `cd` into this repo folder and run `claude` once, interactively.
4. Approve the project-scoped MCP server when prompted (reads `.mcp.json`).
5. Run `/mcp`, select `robinhood-trading` → **Authenticate**, and complete the
   Robinhood OAuth flow in your browser.
6. Verify anytime with `claude mcp list` — it should show `robinhood-trading`
   as connected, not "Needs authentication".

## 3. Get your account number

Still inside `claude`, ask it to call `get_accounts` on the
`robinhood-trading` server and tell you the account number for the Agentic
account (not your primary account). Then:

```bash
cp bot/account.env.example bot/account.env
# edit bot/account.env, set ACCOUNT_NUMBER=<that number>
```

## 4. Dry-run it manually before scheduling anything

```bash
bash bot/run.sh entry
tail -20 bot/logs/$(date +%Y-%m-%d).log
```

No `bot/LIVE` file exists yet, so this is paper mode: read-only tools only,
and the model just states what it *would* have ordered. Do this a few times
(and try `bash bot/run.sh exit` too) until the logged reasoning looks sane and
matches your read of `bot/policy.md` / `bot/exit-policy.md`. This is also the
point to tune the strategy itself — position sizing, the ETF basket, the
take-profit/stop-loss percentages — before it ever touches real orders.

## 5. Schedule it

```bash
bash bot/install-launchd.sh
```

This installs two `launchd` jobs under `~/Library/LaunchAgents`:
- entry, weekdays at 6:35am Pacific (a few minutes after regular open)
- exit, every 15 minutes (it self-limits to ~6:30am–1:00pm PT Mon–Fri; adjust
  the window inside `bot/run.sh` if you want it to watch closer to full-day
  session hours)

Keep the Mac powered on and not asleep during market hours — `run.sh` calls
`caffeinate` during the entry run, but a closed lid or forced sleep can still
override that. Check `launchctl list | grep robinhood-trading` to confirm both
jobs are loaded, and watch `bot/logs/` for a few days in paper mode.

## 6. Go live (when you're ready — not before)

```bash
touch bot/LIVE
```

Real orders now execute. `touch bot/STOP` at any time to halt everything
immediately (both entry and exit checks), regardless of the LIVE flag.

## Notes / things to double check before relying on this

- The model IDs in `bot/run.sh` (`claude-opus-4-8` for entry,
  `claude-haiku-4-5-20251001` for exit) may drift — confirm they're still
  valid before your first live run.
- The strategy in `bot/policy.md` trades single-name 2x/3x leveraged ETFs
  with no diversification and a hard 12% stop / 20% take-profit — that's a
  high-variance template inherited from the original system, not a
  recommendation. Treat it as a starting point to edit, not a finished
  strategy.
- This uses a cash (not margin) account, so unsettled proceeds from a sell
  can't be redeployed same-day — that's why the policy explicitly forbids
  re-buying after a sell in the same run.
