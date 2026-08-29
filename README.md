# robinhood-trading

Andrew's version of an agentic Robinhood trading setup, adapted from a friend's
system. Drives Robinhood's own "Agentic Trading" MCP server from Claude Code,
scheduled locally on a Mac via `launchd`.

See [`SETUP.md`](SETUP.md) for the full zero-to-running walkthrough.

## How it fits together

| File | Role |
|---|---|
| `.mcp.json` | Points Claude Code at Robinhood's hosted MCP server: `https://agent.robinhood.com/mcp/trading` |
| `bot/account.env.example` | Template for your Agentic account number — copy to `bot/account.env` (gitignored) |
| `bot/policy.md` | Entry strategy prompt — runs once near market open |
| `bot/exit-policy.md` | Exit/risk-management prompt — runs repeatedly during market hours |
| `bot/run.sh` | Orchestrator: picks paper vs. live, injects the account number, calls `claude -p` |
| `bot/install-launchd.sh` | Generates + loads the launchd jobs that call `run.sh` on schedule |
| `bot/uninstall-launchd.sh` | Removes those launchd jobs |

## Safety

This is a **live brokerage** integration — orders are real money and hard to
reverse. The repo defaults to **paper mode**: without a `bot/LIVE` file present,
`run.sh` strips out the order-placing tools entirely and only asks the model to
say what it *would* have done. Nothing places a real order until you
deliberately `touch bot/LIVE`.

- `touch bot/STOP` — kill switch, halts entry and exit immediately
- `touch bot/LIVE` / `rm bot/LIVE` — arm / disarm real trading
- Treat read-only calls (positions, quotes, history) as safe; treat anything
  that mutates an order as requiring a deliberate go-ahead.

Robinhood's own policy is explicit about this: *"Robinhood does not control,
supervise, monitor, recommend, or audit these AI agents"* — you carry full
liability for whatever the agent does. Read `bot/policy.md` and
`bot/exit-policy.md` before arming; they encode the actual strategy
(leveraged single-name/leveraged-ETF momentum and dip-buying, no diversification,
a hard stop-loss and take-profit). This is a genuinely risky strategy template,
not investment advice — adjust it to your own risk tolerance before going live.
