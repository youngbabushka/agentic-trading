# Deterministic regime engine (SPEC / not implemented)

Status: **spec only.** Nothing here is wired into `run.sh`, `policy.md`, or
`exit-policy.md`. See also `docs/resting-stop-risk-controls.md`.

## Goal

Move the ENTRY *decision* out of the LLM and into tested code. Today the model,
following `policy.md` STEP 3, pulls market data via MCP, computes returns, applies
the dip-vs-momentum rule, ranks the basket, and picks a symbol. All of that is
pure data retrieval + arithmetic + fixed rules — no judgment. The model should
only do the part that genuinely needs it: **be the transport to MCP.**

Non-goals: does not touch exit logic, does not add a direct Robinhood API
integration, does not change the strategy itself. `policy.md` STEP 3 stays as the
written spec; `regime.py` is its faithful, tested implementation.

## Architecture: fetch / decide / act

```
Stage 1  FETCH   constrained `claude -p`, read-only MCP tools, ONE job:
                 dump raw market data as JSON to stdout. No decisions.
                    |
                    v  market-data.json
Stage 2  DECIDE  regime.py  (pure function, no network, stdlib only)
                 reads market-data.json -> emits decision.json
                    |
                    v  decision.json
Stage 3  ACT     run.sh validates decision.json against hard rules, then:
                   paper -> log the intended order
                   live  -> minimal `claude -p` (tool: place_equity_order only)
                            with the exact validated params
```

The model appears twice, both times tightly boxed: once to fetch (read-only),
once to place an already-validated order. It never chooses.

## Stage 1 — FETCH contract

Constrained `claude -p`:
- allowed tools: `get_equity_quotes`, `get_equity_historicals`,
  `get_equity_tradability`, `get_portfolio`, `get_equity_positions` (read-only)
- prompt: "Call the tools and emit exactly one JSON object matching this schema
  to stdout. Do not analyse, decide, or comment. If a tool fails, put null for
  that field."

### `market-data.json` schema

```jsonc
{
  "as_of": "2026-08-29T13:35:02Z",          // when the fetch ran (UTC)
  "account": "958894404",
  "buying_power": "500.00",                  // from get_portfolio
  "positions": [ { "symbol": "…", "quantity": "…" } ],   // get_equity_positions; [] if flat
  "daily_bars": {                            // get_equity_historicals, interval=day, span>=10d
    "SPY":  [ { "date": "2026-08-27", "close": "771.10", "adjusted_close": "771.10" }, … ],
    "QQQ":  [ … ],
    "SOXX": [ … ],                           // semiconductor proxy for the dip-buy sub-rule
    "NVDL": [ … ],
    "TSLL": [ … ],
    "MSTU": [ … ],
    "CONL": [ … ]
  },
  "tradable": {                              // get_equity_tradability per symbol
    "TQQQ": true, "SOXL": true,
    "NVDL": true, "TSLL": true, "MSTU": true, "CONL": true
  }
}
```

Bars: oldest-first, most recent trading day last. Need >= 7 bars per symbol for a
5-day return (last close vs close 5 trading days earlier, plus one for the
prior-session move). Ask for span=10d to have slack.

## Stage 2 — `regime.py` decision logic

Pure function `decide(market_data: dict) -> dict`. Stdlib only (Decimal for
money, no pandas). All percentages are decimals: `-0.03` == "fell 3%".

### 2.1 Guards (any true -> `no_action`)

| Check | Rule |
|---|---|
| Already in a position | `positions` contains any equity with quantity != 0 -> `no_action` ("holding <sym>; entry skipped") |
| Cash not settled | `Decimal(buying_power) < MIN_BUYING_POWER` (default `1.00`, consider `10.00`) -> `no_action` ("buying_power <bp> below floor") |
| Stale / missing data | any of SPY, QQQ, or all four basket symbols missing bars, OR the latest bar date is older than the last expected trading day -> `no_action` + alert ("market data stale/missing") |

Last-expected-trading-day: computed from the Tier-3 static calendar (see
resting-stop doc) or, until that exists, "most recent weekday that is not a
known holiday".

### 2.2 Prior-session return

For a symbol, using `adjusted_close` of the last two daily bars
`b[-1]` (last completed session) and `b[-2]`:

```
prior_session_return(sym) = b[-1].adjusted_close / b[-2].adjusted_close - 1
```

(If the fetch runs pre-open, `b[-1]` is yesterday's close — correct. If it ever
runs intraday, `b[-1]` may be a partial bar; the Stage-1 fetch must request only
*completed* daily bars, or regime.py drops a bar dated == today.)

### 2.3 Regime branch

```
spy_r = prior_session_return("SPY")
qqq_r = prior_session_return("QQQ")

if spy_r <= -0.03 or qqq_r <= -0.03:
    regime = "dip_buy"
else:
    regime = "momentum"
```

### 2.4 DIP-BUY symbol (deterministic replacement for "concentrated in tech/semis")

`policy.md` says "SOXL if the weakness was concentrated in tech/semiconductors,
otherwise TQQQ." Make it data-driven:

```
soxx_r = prior_session_return("SOXX")
# semis led the drop if the semi proxy fell more than the Nasdaq proxy
if soxx_r <= qqq_r and soxx_r <= spy_r:
    pick = "SOXL"
else:
    pick = "TQQQ"
```

Then: if `tradable[pick]` is not true, fall back to the other; if neither is
tradable -> `no_action`.

**OPEN QUESTION:** is `soxx_r <= qqq_r` the rule we want, or a margin
(`soxx_r <= qqq_r - 0.005`), or a different proxy (SMH)? Decide before building.

### 2.5 MOMENTUM symbol

```
BASKET = ["NVDL", "TSLL", "MSTU", "CONL"]

def five_day_return(sym):
    b = bars[sym]
    return b[-1].adjusted_close / b[-6].adjusted_close - 1   # last close vs 5 sessions earlier

ranked = sorted(BASKET, key=lambda s: (five_day_return(s), s), reverse=True)
# tie-break: higher 5-day return first; on exact tie, alphabetically LAST
# wins from reverse=True — pin this explicitly instead of relying on sort stability
best = ranked[0]

if five_day_return(best) <= 0:
    -> no_action ("no basket name trending up")

# tradability walk: first name in ranked order that is tradable
for s in ranked:
    if five_day_return(s) > 0 and tradable.get(s) is True:
        pick = s; break
else:
    -> no_action ("no tradable basket name trending up")
```

**OPEN QUESTION:** "strongest recent uptrend" — is max 5-day return the whole
definition, or should it also require e.g. last close > close 2 sessions ago
(no sharp reversal)? `policy.md` today is just the 5-day return; keep it unless
we deliberately tighten.

### 2.6 Sizing

```
CUSHION = Decimal("0.50")
amount = (Decimal(buying_power) - CUSHION).quantize(Decimal("0.01"), ROUND_DOWN)
```

### 2.7 Output — `decision.json`

```jsonc
// trade
{
  "action": "buy",
  "regime": "momentum",
  "symbol": "MSTU",
  "dollar_amount": "499.50",
  "order": { "type": "market", "side": "buy", "market_hours": "regular_hours" },
  "reason": "momentum: MSTU 5d +10.1% led basket; SPY -0.22% / QQQ -0.65%, no dip",
  "inputs": {
    "buying_power": "500.00",
    "spy_prior_session_return": "-0.0022",
    "qqq_prior_session_return": "-0.0065",
    "five_day_return": { "NVDL": "0.014", "TSLL": "-0.080", "MSTU": "0.101", "CONL": "-0.094" },
    "as_of": "2026-08-29T13:35:02Z"
  }
}

// no trade
{ "action": "no_action", "regime": "momentum", "reason": "no basket name trending up", "inputs": { … } }
```

`inputs` is logged verbatim — every number the decision used, for audit and for
the `verify` diff below.

## Stage 3 — run.sh integration (sketch)

```
entry:
  gate (STOP/LIVE/market-hours)                # unchanged
  guard: bot/state/entry-$(date +%F) exists?   # already ran today -> exit
  market-data.json  <- Stage 1 (claude -p, read-only, timeout 120)
  decision.json     <- python3 bot/regime.py < market-data.json
  validate decision.json (jq):
    - action in {buy, no_action}
    - if buy: symbol in {NVDL,TSLL,MSTU,CONL,SOXL,TQQQ}
             dollar_amount matches (buying_power - 0.50), 2dp
             order.market_hours == regular_hours
    - invalid -> log RAW, treat as no_action, alert
  no_action -> write SUMMARY, exit
  paper     -> write SUMMARY with intended order, exit
  live      -> ref_id=$(uuidgen)
               claude -p "call place_equity_order with EXACTLY: {…}. Nothing else."
                 --allowedTools place_equity_order
               on fill -> write bot/state/position.json + bot/state/entry-$(date +%F)
```

`bot/regime.py` exits non-zero on malformed input; run.sh treats that as
`no_action` + alert, never as "proceed".

## Files

```
bot/regime.py                     # decide(), CLI: reads stdin, writes stdout
bot/tests/test_regime.py          # stdlib unittest, no network
bot/tests/fixtures/*.json         # captured market-data.json inputs + expected decision.json
docs/deterministic-regime-engine.md
```

Python 3 stdlib only (`json`, `decimal`, `datetime`, `sys`). No third-party deps,
so it runs anywhere `run.sh` does.

## Testing

- **Golden cases** (fixture in, decision out):
  - 2026-08-28 sim data -> `momentum` / `MSTU` / `499.50`
  - SPY prior session -3.5%, SOXX led -> `dip_buy` / `SOXL`
  - SPY -3.5%, SOXX did *not* lead -> `dip_buy` / `TQQQ`
  - all four basket 5-day returns <= 0 -> `no_action`
  - best basket name not tradable, 2nd is -> picks 2nd
  - buying_power 0.40 -> `no_action` (cushion)
  - positions non-empty -> `no_action`
  - SPY bars missing / stale -> `no_action` + alert
- **Property checks:** amount always <= buying_power - cushion; picked symbol
  always in the regime's allowed set; deterministic (same input -> same output).
- **`verify` mode:** a `run.sh` task that runs the current model path AND the
  engine on the same `market-data.json`, logs both SUMMARY lines, and flags
  divergence. Run in paper for ~2 weeks before the engine becomes authoritative.

## Open questions to close before building

1. Exact MCP response field names — capture a real `get_equity_historicals`
   payload (bar shape, `adjusted_close` vs `adjusted_previous_close`, ordering)
   and a real `get_equity_tradability` payload. The schema above is assumed.
2. DIP-BUY sub-rule (2.4): SOXX vs SMH, plain `<=` vs a margin.
3. MOMENTUM definition (2.5): 5-day return alone, or add a no-reversal filter.
4. Tie-break in the basket ranking — pin it explicitly.
5. `MIN_BUYING_POWER` — keep policy's `$1`, or raise to a level where a trade is
   actually worthwhile.
6. Pre-open vs intraday: confirm the entry job always runs before the open so
   `daily_bars[-1]` is always the *prior* completed session.
