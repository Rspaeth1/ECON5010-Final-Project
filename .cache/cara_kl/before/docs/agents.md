# Implemented agents and shared planning

The generic protocol is in [agent_interface.jl](../src/agents/agent_interface.jl); [agent_order_logic.jl](../src/agents/agent_order_logic.jl) holds feasible-action construction, fee-aware grid prices, and persistent-target reconciliation. The runtime calls each policy once per public tick and executes only its materialized plan afterward. The active dealer control problem and its approximations are documented in [specialist_model.md](specialist_model.md); the arbitrageur policy remains deferred.

## Authorized observations

`AgentContext` contains the public tick, immutable public book snapshots, the agent's frozen own state, exchange fees, its role-specific current information, and already-published closing midpoints. It contains no Market, live Account, raw book, backing vectors, other policy object, full reference path, or complete primitive draws. Public order records contain public ID, price, quantity and arrival coordinates; they contain no owner-private reservations or account balances. Own state includes inventory, cash, effective limit, all accepted own outstanding quantities/IDs, and pending markets.

Use `observed_book(context, asset)` for owner-filtered BBO/levels. Own orders are available separately through `context.own.orders`; `include_own=true` explicitly includes them in book inspection. Frozen public snapshots are shared across agents, while own tuples contain only their authorized private values.

## Feasible actions and persistent reconciliation

Each policy obtains the shared feasible-action description before choosing its orders. Capacity arithmetic is the same deterministic rule as live admission. Shared reconciliation can release planned cancellations/reductions without mutating the exchange. A zero free-capacity observation therefore does not prevent a valid cancel/new plan.

Signed inventory targets account for current holdings and all outstanding commitments. Independent bid/ask targets specify desired total outstanding quantity, not new quantity to append every tick. Reconciliation cancels opposing or price-ineligible orders, retains economically better prices only up to desired volume, reduces newer same-price excess first, and adds only the deficit. Reduction keeps priority; added quantity and repricing receive new priority. Lifetime changes require fresh orders. Removals across both sides precede additions. An invalid own-crossed requested pair exposes a policy error instead of producing a crossed plan.

Every message is fixed before execution. A stale cancel/reduce is harmless; a newly infeasible addition is rejected without resizing. An old passive can fill before its planned cancellation, so a later fixed replacement can miss the desired target while remaining inside the absolute limit. The next tick may reconsider the target; there is no same-tick conditional target order or replanning callback.

## Liquidity traders

[agent_liquidity_trader.jl](../src/agents/agent_liquidity_trader.jl) receives only its current arrival, direction, physical size and independent exponential log-price concession U. Arrival/volume laws are preserved; `liquidity_buy_probability` defaults to .5 and `liquidity_tolerance_mean` to .001. It fixes a feasible quantity and submits an explicitly marketable TICK limit: buy ceiling M*exp(U), sell floor M*exp(-U), with side-aware price rounding. M is the current valid public BBO midpoint, otherwise its last valid observed midpoint; without one the submission is skipped. Neither latent references nor indicative marks are used. The instruction can sweep bounded eligible prices and wait for later liquidity, expires at tick end and never becomes a persistent supplier. Capacity is unlimited by default or explicitly finite.
## Informed trader

[agent_informed_trader.jl](../src/agents/agent_informed_trader.jl) selects the first nonzero market event in `(t,t+lookahead]`, bounded by available reference data, preserving time/ID ordering. Its signal contains that event's identity/time and **actual per-asset midpoint immediately after that event**, from compact `asset_logs_after` snapshots. It does not use the value at `ceil(event_time)`, reveal a future path, or forecast private dealer repricing.

At each authorized cutoff, a valid two-sided owner-filtered public BBO updates the cached full spread and its observation time. Missing sides leave the last observed spread unchanged. Current midpoint precedence is: valid current public BBO midpoint; most recent published indicative closing midpoint; previously observed valid public midpoint. Closing publication occurs after execution and cannot update a cache retrospectively. Bootstrap quotes can initialize the first cache. Without any authorized midpoint/spread, new entries requiring them are skipped. No-event liquidation requires neither estimate.

The default per-asset bound is 200 physical units, converted to effective ticks. With N pairs, gross capacity is `2N*effective_per_asset_limit`; it is not a signed net cap. All `2N` assets are considered together, regardless of their arrival ranks. The actual post-event midpoint relative to the observed public midpoint sets direction. Qualifying signals retain full-limit absolute targets, subject to valid entry prices and shared capacity. A zero signal needs no directional position. Thin or price-ineligible books do not cause redistribution of their entire intended allocation to other assets.

For a feasible gross allocation Q ticks over M assets, allocate `floor(Q/M)` per asset, then assign the whole remainder uniformly to one eligible asset able to receive it. If none can receive the entire remainder, choose an eligible recipient, fill its available capacity, and repeat. A dedicated named allocation RNG is isolated from DGP and flow streams. The allocation is retained while its event target remains active; repeated feasibility queries do not redraw it. The default equal per-asset full-limit target has no remainder. Existing inventory/commitments determine incremental orders; a reversal from -L to +L can request 2L.

For actual post-event midpoint `mJ`, frozen public full spread w, and conservative screening fee `f=max(maker,taker)`, forecast `bhat=mJ-w/2`, `ahat=mJ+w/2`. A new buy requires `(1-f)*bhat-(1+f)*p>0`; a sell requires `(1-f)*p-(1+f)*ahat>0`. For `f<1`, break-even bounds are `((1-f)/(1+f))*bhat` and `((1+f)/(1-f))*ahat`. The policy chooses a valid grid price strictly inside the appropriate region and rechecks the direct inequality. Invalid forecast sides or denominators produce no entry. Actual settlement uses realized maker/taker roles, not the screening assumption.

Event-related orders are ordinary `DATE(ceil(tau)-1)` limits. They may take on arrival and during later ranks. Surviving future-DATE remainders become passive only at tick end, after expiration, with fresh resting priority; current-DATE remainders expire before conversion. Expiry removes only the unfilled remainder. After the event, the next public decision can select another visible event and retain/reverse exposure accordingly; the event is not a mandatory forced execution date.

With no qualifying signal, the target is zero. Shared reconciliation cancels stale intentions and submits a fixed `TICK` market liquidation for the required outstanding adjustment. A remainder can take later liquidity that tick, expires at tick end, and remaining inventory is reconsidered next tick. This required liquidation does not use the entry positive-edge test. There are no exit-date arrays, overdue global exit blockage, one-level size checks, or full hypothetical exit guarantees.

## Dealer and inactive arbitrageur participation

The active dealer is finite-horizon dynamic programming over exact inventory ticks, prospective wealth, monetary price and a deterministic predictive gap parameter. It filters noisy own log-price observations; only the paired public BBO midpoint is authorized cross-asset information. It models its liquidity trader's static law and intentionally omits other counterparties. Defaults are desired ten physical units per side, absolute limit200, horizon10, fixed risk-capital coefficient .10, extended-log epsilon .10 and minimum H-tick positive-fill probability .01. All are demonstration settings. Every inventory-feasible side must quote, in both root and continuation optimization, even if its best marginal utility is negative. Shared reconciliation retains eligible economically better quantities/oldest priority and releases planned commitments. The dealer searches additional candidate prices if the fill threshold blocks a required side; an unavoidable conflict is recorded and the best feasible quote is maintained. Retained liquidity counts toward the desired total, so compulsory quoting does not require a new order every tick.

[Specialist mathematics](specialist_model.md) documents the analytical moments, scalar filter, exact P&L, Bellman factorization, local reference solver, reusable tables, explicit domains, queue approximation, diagnostics, theory and limitations. `legacy_as` explicitly selects the isolated old formula for comparisons; the dynamic policy never calls it. Current cash/historical P&L do not reset risk capital. Closing indications use the frozen own belief and actual closing inventory, without fresh latent information or exchange mutations.

The arbitrageur retains its configurable per-asset limit, static hedge ratios, public observations and own state. Its policy remains inactive. No arbitrageur optimization was added.
## Policy protocol

The policy API is deliberately smaller than the private runtime API:

| Method | Purpose |
| --- | --- |
| `agent_id(agent)` | Stable account identifier |
| `agent_group(agent)` | Configured latency group |
| `agent_assets(agent,n_assets)` | Assets on which fixed messages may arrive |
| `agent_limit(agent)` | Configured own inventory bound; assembly only |
| `agent_plan(agent,context::AgentContext)` | One complete ordinary tick plan from permitted frozen values |
| `bootstrap_plan(agent,context::AgentContext)` | Optional initial GTC quote plan before the first ordinary cutoff |
| `policy_label(agent)` | Reporting label derived from the implemented policy |

There is no policy callback accepting `Market` or `PreparedRun`, and no fill-result callback that can produce more current-tick orders. [observations.jl](../src/main/observations.jl) is the runtime-only authority that selects each role's private information and assembles own snapshots. A policy never receives those routines' private reference/flow inputs. Custom policies return an `OrderPlan` of fixed `NewOrder`, `CancelOrder`, and `ReduceOrder` messages. The runtime validates plan ownership and asset routing before execution.

The same `validate_plan_routing` contract applies to optional bootstrap plans. Their owner must match the policy's account and their assets must be assigned to that policy; initialization does not grant broader submission authority.
