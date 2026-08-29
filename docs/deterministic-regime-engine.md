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

## Resolutions (real MCP payloads pulled 2026-08-29)

All six open questions are closed. Where a resolution contradicts the sketch
above, **the resolution wins** — sections 2.2 / 2.4 / 2.5 and the Stage 1 schema
are superseded here.

### Q1 — MCP payload shapes (schema corrected)

**`get_equity_historicals`** (`interval=day`, `bounds=regular`, `adjustment_type=split`):

```jsonc
// data.results[].bars[] — oldest first, most recent last
{ "begins_at": "2026-08-27T00:00:00Z", "open_price": "768.50", "close_price": "771.10",
  "high_price": "772.36", "low_price": "767.16", "volume": 34557064, "session": "reg",
  "interpolated": true }   // present+true only on gap-fill bars
```

- No `date` field (use `begins_at`). **No `adjusted_close`** — adjustment is
  applied to `*_price` via the request param, so pass `adjustment_type=split`
  and treat `close_price` as the (split-adjusted) close. `adjustment_type=all`
  is documented "intraday only" — do **not** use it for `day` bars.
- **`interpolated: true` bars are gap-fill — drop them before any math**
  (the tool guide says ignore for analytics). In this sandbox SPY/QQQ/SOXX had
  an `interpolated` 2026-08-28 bar while MSTU/CONL/SMH had a real one — proof the
  filter matters and that symbols can disagree on their latest real date.
- The most-recent bar's `close_price` is explicitly **not** the official settled
  close — cross-check against `get_equity_quotes` (below).

**`get_equity_quotes`** — the better source for the prior close + staleness:

```jsonc
"quote": { "state": "active", "has_traded": true,
           "last_trade_price": "769.39", "venue_last_trade_time": "2026-08-28T19:59:59Z",
           "adjusted_previous_close": "771.10", "previous_close": "771.10",
           "previous_close_date": "2026-08-27" },
"close": { "date": "2026-08-27", "price": "771.1", "interpolated": false,
           "source": "sip-list-exchange-close" }   // official settled prior-session close
```

- `state: "active"` is **not** a market-open signal — it read `"active"` at
  00:20 PT Saturday. Use `close.date` vs the expected last session and
  `close.interpolated == false`.
- Note the sandbox quirk: on 2026-08-29 the quote's `close.date` was `2026-08-27`
  (Thursday), i.e. Friday 8/28 never settled here. A real Monday run would see
  `close.date == <Friday>`. The staleness guard (below) catches exactly this.

**`get_equity_tradability`:**

```jsonc
{ "symbol": "MSTU", "state": "active", "tradeable": true,
  "fractional_tradability": "tradable", "all_day_tradability": "untradable",
  "account_type_tradabilities": [ { "account_type": "individual",
                                    "account_type_tradability": "tradable" } ] }
```

- `tradable[sym]` (derived boolean) :=
  `state == "active" && tradeable == true && fractional_tradability == "tradable"
   && the individual entry's account_type_tradability == "tradable"`.
- **Ignore `all_day_tradability`** — MSTU and CONL are `"untradable"` there but
  fine for `regular_hours` fractional, which is all the entry uses.

**`get_portfolio`:** buying power is `data.buying_power.buying_power`
(`"500.0000"`); also read `data.pending_deposits` and `data.total_value`.
**`get_equity_positions`:** `data.positions` (`[]` when flat); use
`shares_available_for_sells`, not `quantity`.

**Corrected `market-data.json`:**

```jsonc
{
  "as_of": "<UTC>",
  "account": "958894404",
  "buying_power": "500.0000",          // data.buying_power.buying_power
  "pending_deposits": "500", "total_value": "500",   // log-only warning inputs
  "positions": [],                      // data.positions
  "quotes": {                           // per symbol, from get_equity_quotes
    "SPY": { "state": "active", "has_traded": true, "adjusted_previous_close": "771.10",
             "close": { "date": "2026-08-27", "price": "771.1", "interpolated": false } }
  },
  "daily_bars": {                       // get_equity_historicals, interval=day, bounds=regular, adjustment_type=split
    "SPY": [ { "begins_at": "2026-08-10T00:00:00Z", "close_price": "773.03", "interpolated": false } ]
  },
  "tradable": { "MSTU": true }          // derived, see above
}
```

Symbols to fetch: `SPY`, `QQQ`, `SMH`, `NVDL`, `TSLL`, `MSTU`, `CONL` (bars +
quotes); `NVDL`, `TSLL`, `MSTU`, `CONL`, `SOXL`, `TQQQ` (tradability). Request
`start_time` ~15 calendar days back for ≥7 clean sessions of slack.

### Q3 addendum — align the measurement window (this was underspecified)

All symbols must be measured over the **same** session pair:

```
clean(sym)  = [ b for b in daily_bars[sym]
                if not b.interpolated and date(b.begins_at) != today_ET ]
ref         = min( date(clean(sym)[-1]) for sym in SPY,QQQ,SMH,+basket )   # earliest of each symbol's latest clean bar
```

- If any symbol has no clean bar, or `ref` is older than the last expected
  trading day (static calendar), or for any symbol
  `clean(sym)`'s bar at `ref` disagrees with `quotes[sym].close.price` (± $0.01)
  or `quotes[sym].close.date != ref` or `quotes[sym].close.interpolated` →
  **stale guard → `no_action` + alert**.
- `prior_session_return(sym) = close(ref) / close(ref − 1 session) − 1`
- `five_day_return(sym)      = close(ref) / close(ref − 5 sessions) − 1`
  (sessions counted within `clean(sym)`, not calendar days)

### Q2 — DIP-BUY sub-rule: **SMH proxy, 0.5 pp margin**

```
if smh_prior_session_return <= qqq_prior_session_return - 0.005:
    pick = "SOXL"        # semis clearly led the drop -> 3x semis
else:
    pick = "TQQQ"        # 3x Nasdaq
# then tradability fallback: pick not tradable -> the other; neither -> no_action
```

SMH over SOXX: more liquid, mega-cap-weighted, and better populated in practice.
The 0.5 pp margin keeps a coin-flip from tipping into the more concentrated bet.

### Q3 — MOMENTUM definition: **keep `policy.md` exactly for v1**

Ranker = `five_day_return` (window per Q3 addendum); require `> 0`; walk the
ranked list for the first name that is both `> 0` and `tradable`; none →
`no_action` ("no tradable basket name trending up"). No reversal filter in v1 —
revisit in v2 with `verify`-mode data.

### Q4 — tie-break: **alphabetical first**

Exact `Decimal` tie on `five_day_return` → the alphabetically first symbol wins.
Documented for determinism; with real prices it never triggers.

### Q5 — buying-power floor: **keep `$1`, add a notional floor**

- `MIN_BUYING_POWER = Decimal("1.00")` — unchanged; its real job is detecting
  unsettled cash (`buying_power` ≈ 0).
- Add `MIN_TRADE_NOTIONAL = Decimal("25.00")`: if `buying_power - CUSHION < 25.00`
  → `no_action` ("notional too small").
- If `pending_deposits >= total_value` (all funds uncleared) → log a warning line
  but do **not** block: `buying_power` is the broker's authoritative spendable
  figure (it reported `500.0000` on 2026-08-29 despite `pending_deposits: 500`).

### Q6 — entry runs intraday (confirmed)

`bot/install-launchd.sh` fires entry at **06:35 PT = 09:35 ET, 5 min after the
open** — so a partial "today" daily bar can exist. Handled by the Q3-addendum
`clean()` filter (drop `interpolated` and today-ET-dated bars) plus the
`quotes[].close` cross-check. Optional, not required for correctness: move the
job to ~06:32 PT for a tighter open fill.

### Golden case from the 2026-08-29 payloads

`ref = 2026-08-27` (8/28 interpolated for SPY/QQQ → earliest-of-latest = 8/27).

- `prior_session_return`: SPY `771.10/766.08−1 = +0.66%`, QQQ `721.11/711.37−1 = +1.37%`
  → neither ≤ −3% → **momentum**
- `five_day_return` (8/20 close → 8/27 close): NVDL `+8.90%`, TSLL `+4.84%`,
  MSTU `+47.18%`, CONL `+20.82%` → all `> 0`
- ranked MSTU > CONL > NVDL > TSLL → pick **MSTU**, `tradable` ✓
- `499.50 ≥ 25.00` ✓ → `{ "action": "buy", "regime": "momentum",
  "symbol": "MSTU", "dollar_amount": "499.50" }`

The 2026-08-28 LLM sim reported MSTU 5-day `+10.1%` (it used `27.30 → 30.05`,
including the possibly-partial 8/28 bar); the aligned/completed-session rule
gives `+47.18%`. **Same pick, 4× different magnitude** — precisely why `verify`
mode runs before the engine becomes authoritative.

## Residual risks

- Sandbox data quirks (missing 8/28 settle, `interpolated` majors) may not match
  production shapes — re-capture payloads on a real trading day before building.
- The `all` vs `split` adjustment behaviour for `day` bars wasn't fully pinned
  (the call accepted `all` but may have silently used `split`). v1 uses `split`.
- `ref` = earliest-of-latest can silently pull the whole basket back a day when
  one symbol lags; the staleness guard bounds how far, but log `ref` every run.
