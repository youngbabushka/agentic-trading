# Risk-control improvement: broker-side resting stop (DRAFT / not implemented)

Status: **parked spike.** Not wired into `run.sh`, `policy.md`, or `exit-policy.md`.
Do not adopt until the open questions at the bottom are verified against the live
Robinhood MCP in paper mode.

## Motivation

Today the 15-minute `exit` monitor is the *only* thing between the position and a
-12% move. Worst-case detection lag is ~15 min, and it depends on the Mac being
awake and `launchd` firing on time. A -12% move on a 3x leveraged ETF between two
polls can realistically be a 20-30% realized loss.

A resting broker-side stop order triggers in exchange time instead of on the next
poll, and does not depend on our machine.

## What the MCP actually offers (from tool schemas, not yet exercised)

`place_equity_order` / `review_equity_order` accept:

- `type`: `"market" | "limit" | "stop_market" | "stop_limit"`
- `stop_price` (required for `stop_market` / `stop_limit`), `limit_price` (also for `stop_limit`)
- `time_in_force`: `"gfd" | "gtc"` — so a stop can rest until triggered or cancelled
- `cancel_equity_order` exists for teardown
- `get_equity_orders(state="open")` can list resting orders for reconciliation

Hard constraints that shape the design:

- **`stop_market` / `stop_limit` are `regular_hours` only.** Schema: "Market and
  stop orders are regular_hours-only; placed after hours ... they queue for the
  next regular open." A resting stop gives **zero** pre-market / after-hours /
  overnight protection. An overnight gap-down still fills at the 09:30 open price.
  This buys intraday speed, **not** gap protection.
- **`stop_market` cannot use fractional shares** (fractional is `type=market`
  only). Entry currently sizes with `dollar_amount` -> fractional position
  (~16.62 sh in the 2026-08-28 sim). The resting stop can only cover the
  whole-share part; the fractional remainder is covered only by the monitor.
- **`stop_market` not allowed with `tax_lots`** — irrelevant here (single lot, FIFO).
- **No native OCO / bracket.** `place_equity_order` has no bracket param. A stop
  and a take-profit are two independent orders; if one fills you must cancel the
  other yourself.

## Concurrent conditional sell orders — the issues

Running a resting stop **and** a resting take-profit limit on the same shares at
the same time:

| Issue | Detail | Severity |
|---|---|---|
| Share reservation | Robinhood may reserve `shares_available_for_sells` against the first resting sell, rejecting the second outright. Not documented in the schema — must be tested with `review_equity_order`. If it reserves, two resting orders is impossible. | Blocking (maybe) |
| Partial-fill desync | A partial fill on one order leaves the other over-sized; its next trigger sells more than held -> partial/reject. Monitor must re-size the survivor after every partial. | Medium |
| Orphan after fill | When one fills and the position is flat, the other is a resting sell on 0 shares. Robinhood should reject it on trigger, but it lingers as an open order / logs a rejection. Monitor must cancel it. | Low, noisy |
| Transient double-sell | Triggers are price-exclusive (can't be +20% and -12% vs one basis at once), so only one fires in normal markets. The bad window is a halt/reopen violent gap where a triggered stop's market order is still working while the other triggers. Cash account can't hold a short, so realistic worst case is the second order *rejecting* — not an actual short. | Very low prob, non-catastrophic |

### Conclusion

Do **not** run two resting conditional sells. Use **one** resting `stop_market`
(the -12% tail risk is what needs broker-side speed) and keep the +20%
take-profit and the dip-buy 3-trading-day exit in the monitor, where a 15-30 min
lag is tolerable. This sidesteps issues 1-4 entirely; only a single orphan-cancel
remains (cancel the stop when the monitor sells for TP or time).

Fixed basis helps: the stop is anchored to `average_buy_price * 0.88`, not
trailing, so it only needs re-placing when the position *quantity* changes, never
on price moves.

## `policy.md` sketch

**STEP 3 — ENTRY**, after the "Place the order" paragraph:

> After the buy fills, hand off to STEP 3a to set the protective stop.

**New STEP 3a:**

```
# STEP 3a — Protective stop (immediately after an entry fill)
Poll get_equity_positions until the buy shows filled, then:
- avg = average_buy_price;  avail = shares_available_for_sells
- stop_qty = floor(avail)              # stop_market cannot use fractional shares
- stop_px  = round(avg * 0.88, 2)      # the -12% hard stop
- review_equity_order, then place_equity_order:
    type="stop_market", side="sell", quantity=stop_qty,
    stop_price=stop_px, market_hours="regular_hours",
    time_in_force="gtc", fresh ref_id
- This is the ONLY resting sell order. Do NOT place a resting take-profit limit —
  the +20% exit and the dip-buy 3-day exit stay with the monitor.
- Any fractional remainder (avail - stop_qty) is covered only by the monitor,
  which always sells the FULL position on a stop/TP trigger.
- If the stop order is rejected (account not permitted stop orders, etc.):
  fall back to monitor-only exits and say so in SUMMARY.
```

**STEP 4 — EXIT (only if holding)**, prepend a reconcile block:

```
# STEP 4 — EXIT (only if holding)
Reconcile the resting stop first:
- get_equity_orders (state=open) for the held symbol.
- Expect exactly ONE open GTC stop_market sell with
  quantity == floor(shares_available_for_sells) and
  stop_price within $0.01 of average_buy_price * 0.88.
  - missing      -> place it (STEP 3a)
  - wrong qty/px -> cancel and re-place correctly
  - >1 open sell -> cancel all but the correct one
Then the sell rules are unchanged (+20% TP, -12% stop, dip-buy held 3+ days).
If you SELL the full position here, also cancel any remaining open stop for that symbol.
```

## `exit-policy.md` sketch

Replace the STEPS block:

```
# STEPS
1. Market open?  (unchanged — state=="active" AND last trade <= ~15 min old,
   else NO ACTION | market closed)

2. get_equity_positions for <ACCOUNT>.
   - FLAT -> cancel any leftover open GTC sell order for a symbol no longer held
     (orphan from a filled stop/TP), then output: NO ACTION | no open position.
   - HOLDING -> continue.

3. Reconcile the resting stop (get_equity_orders, state=open, held symbol):
   - Expect ONE open GTC stop_market sell,
     quantity == floor(shares_available_for_sells),
     stop_price within $0.01 of average_buy_price * 0.88.
   - missing    -> review_equity_order + place_equity_order (stop_market, sell,
                   gtc, regular_hours, fresh ref_id)
   - wrong      -> cancel + re-place
   - duplicates -> cancel all but the correct one
   If placed or repaired, may stop here: SUMMARY ... | STOP-REPAIRED sym | ...

4. Discretionary exits the resting stop does NOT cover. Compute unrealized %
   vs average_buy_price; SELL THE FULL POSITION (market, sell,
   shares_available_for_sells, regular_hours, fresh ref_id) if EITHER:
   - unrealized >= +20%  (take profit), OR
   - it is a SOXL/TQQQ dip-buy held 3+ trading days.
   Backstop: if unrealized <= -12% AND no valid resting stop exists, sell now.

5. After any SELL in step 4, cancel the now-orphan resting stop for that symbol.

6. Otherwise HOLD.
```

Output line gains one state:

```
SUMMARY: <ts> | exit-check | <SELL sym @ +X% | HOLD sym @ +X% | STOP-REPAIRED sym | NO ACTION> | <reason>
```

## Supporting notes

- **`run.sh` tools** — no change needed. `READ_TOOLS` already has
  `get_equity_orders`; `WRITE_TOOLS` already has
  `place_equity_order,cancel_equity_order`.
- **Close the entry -> first-poll gap** — either keep STEP 3a in the entry run
  (sketch above does), or have `launchd` fire one `exit` run ~2 min after entry
  so the stop is set within minutes.
- **Overnight gap risk is unchanged** — stop is `regular_hours` only.

## Open questions — verify in paper before adopting

1. Does the Agentic **cash** account accept `stop_market` at all?
   `review_equity_order` a `stop_market` sell and check for a rejection/alert.
2. **Share reservation:** place a resting stop, then `review_equity_order` a
   second resting limit sell on the same shares. Does it flag "insufficient
   shares available"? This decides whether a resting take-profit is even possible.
3. Does `get_equity_orders(state="open")` actually return resting GTC stop
   orders in a shape the reconcile step can match on
   (`type`, `stop_price`, `quantity`, `time_in_force`)?
4. On a `stop_market` trigger in a fast move, what does the fill look like
   (slippage vs `stop_price`)? Informs whether `stop_limit` is worth the
   no-fill risk.
5. GTC expiry behaviour (Robinhood ~90 days) — confirm the reconcile step
   re-places an expired stop.
