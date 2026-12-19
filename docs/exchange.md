# Exchange rules

The executable implementation is in [order book](../src/virtual_exchange/order_book.jl), [matcher](../src/virtual_exchange/matching_engine.jl), [accounting](../src/virtual_exchange/accounting.jl), and [fixed-message executor](../src/virtual_exchange/execution.jl). Policies choose economic objectives; the exchange admits and executes their instructions.

## Grids and admission

One quantity tick `h = book.quantity_tick` represents physical asset units. Policies use continuous calculations, then shared builders truncate signed volume toward zero: `h*sign(x)*floor(abs(x)/h)`. A zero result emits no order. Positions, outstanding quantities, finite limits, and order remainders are integer tick counts. A finite physical limit is truncated to its effective grid limit. `nothing` internally, written `"unlimited"` for liquidity inventory in TOML, represents no economic inventory cap; finite integer/physical representability still applies.

Venue admission accepts canonical submitted quantities, allowing ordinary floating-point representation error (eight ULPs of the grid ratio). It rejects materially off-grid, zero, nonfinite, or unrepresentable requests. It never searches for a different acceptable quantity. Prices must be finite, positive canonical grid values at least one price tick. Buy ceilings round downward; sell floors round upward. A buy whose ceiling is below one tick is omitted. A sell floor below the minimum can use one tick, provided this respects its constraint. Strict informed edge inequalities are checked after rounding.

For signed inventory `q`, accepted outstanding buy ticks `B`, sell ticks `A`, and finite limit `L`, the authoritative constraints are `q+B <= L` and `q-A >= -L`. Additional buy room is `max(0,L-q-B)`; sell room is `max(0,L+q-A)`. Pending unpriced requests count in these commitments. Opposing orders do not net. The pure capacity/admission rule is also used by shared planning. Cancellation/reduction releases only unfilled commitments; a fill consumes its original reservation while changing inventory.

Only unlimited cash margin is supported. Actual cash and fees are tracked, but `margin.unlimited=false` fails before execution. Funded persistent-order collateral and affordability optimization are deferred. Unlimited inventory and unlimited cash margin are separate concepts.

## Orders, identity and priority

`LimitOrder(quantity, price; tif=GTC(), marketable=false)` preserves its buy ceiling/sell floor. A false flag is not post-only: actual eligible external crossing prices make the instruction taking. An explicit true flag marks it taking even with an empty opposite book. Neither bypasses the bound. A taking remainder remains pending for the rest of its public tick; it is not immediately passive. An ordinary nonmarketable limit rests immediately.

`MarketOrder(quantity; tif=TICK())` is unpriced and always takes. It may consume any eligible valid price; the decision-time BBO is not a price protection. Full desired size can span levels and exceed displayed depth.

Each accepted order gets a stable ID, owner, asset, original arrival tick/rank/sequence and separate resting priority. Price leads priority. Equal-price passive priority uses the coordinates at **resting admission**; conversion allocates a fresh exchange sequence at the tick-end boundary. Original taking-arrival coordinates remain unchanged and govern pending retry order. Bootstrap GTC quotes arrive at `(-1,0)`. Partial fills and reductions retain ID, price and priority. Added quantity/repricing requires a new order. Fixed cancel/reduce messages release only live remainders. Inactive late amendments are outcomes; newly infeasible requests are rejected whole without resizing or invoking a policy.

There is no exchange depth cap or one-tick-per-price requirement. The dynamic specialist targets one bid and one ask per asset and cancels its orders at other prices. This is a policy choice. The exchange still accepts multiple orders and price levels.

## Matching, self orders and pending requests

The matcher sweeps eligible opposite orders from best price to worse price, with equal-price arrival priority. It skips the taker's own orders and continues. It never self-trades. After legitimate external fills, a limit remainder that would lock/cross its owner's opposite quote is explicitly canceled and its unused reservation released. Completed external fills remain valid.

Unfilled market quantity stays in a separate pending queue, preserving its ID, arrival coordinates, unpriced status, and original reservation. It can execute later at a worse price. It is not converted into a priced limit and is not admitted/reserved again on retries. Two unpriced instructions cannot match without a priced counterparty.

Within each asset latency step:

1. Process the next fixed message.
2. An arriving instruction matches normally; a nonmarketable limit posts, while a taking remainder stays pending.
3. Activate pending unpriced markets and bounded taking limits against newly posted liquidity.
4. Drain affected executable pending requests at the step end.
5. Expire orders due at that boundary.
6. At the asset's final rank, convert surviving GTC/future-DATE taking limits in original pending order, assigning fresh resting priority. Each conversion activates eligible pending instructions before the next conversion.

Pending requests preserve arrival order among those able to execute. An older request blocked by its own quotes does not block a later request that can trade with them. Under post-then-activate processing, the posted limit is maker and the activated market is taker.

TICK and current-DATE orders expire **before** conversion. Custom IOC orders never convert and remain taking until their next-step deadline, including rollover. A surviving converted order retains its ID, price, remaining quantity, expiry and reservation without readmission. Own-crossed remainders are canceled at passive admission; external fills remain valid. Conversions that enable an opposite pending order execute it, preventing an unmatched externally crossed book. Original and resting coordinates are exported separately.

## Asset-local lifetimes

For an accepted arrival at public tick `t`, asset rank `l`, and that asset's final rank `R`:

| Lifetime | Expiration boundary |
| --- | --- |
| `IOC()`, `l<R` | After `(t,l+1)` |
| `IOC()`, `l=R` | After `(t+1,1)` |
| `TICK()` | After `(t,R)` |
| `DATE(d)` | After `(d,R)` |
| `GTC()` | No scheduled expiration |

**IOC deliberately means next latency step in this project**, including rollover; it does not mean conventional immediate cancellation. Current-tick DATE is valid before that tick ends; past/invalid dates fail clearly. Orders can execute throughout their final step, including pending retries, before expiry. Expiry cancels only unfilled quantity. GTC and unexpired instructions survive public observation boundaries. Due-ID buckets are local to each book, so assets with fewer ranks expire at their own final rank.

At the terminal data horizon, live quantities, IDs, priority, commitments, and policy caches remain in the continuation state. There is no forced trade, liquidation, or administrative cleanup beyond available data.

## Fees and atomic individual fills

Fees use full floating-point monetary precision: `fee = rate*abs(price)*physical_quantity`. Defaults are maker `0.0005` and taker `0.001`. Money is not rounded to the instrument price tick; only display may round. Roles are assigned per fill. An incoming limit can pay taker fees initially and maker fees when its resting remainder is subsequently hit. Pending markets are takers.

Accounting prepares both participants' cash/inventory/reservation changes, fees, venue credit, and the fill record before mutation. Nonfinite monetary arithmetic or invalid resulting quantities abort that fill without partially settling either participant. The failed incoming remainder is canceled; any earlier valid fills remain valid. The same computed fee amounts debit participants and credit the venue. Numeric failures are surfaced, not silently resized.

Vector storage uses binary-search insertion positions, which still entails O(n) physical insertion. Sweeps use forward iteration and compact dead entries in batches. ID/owner indexes and pending counts are maintained through compaction. This is not a claim of O(1) physical vector deletion.
