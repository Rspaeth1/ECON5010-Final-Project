# Implemented agents and shared planning

The generic protocol is in [agent_interface.jl](../src/agents/agent_interface.jl); [agent_order_logic.jl](../src/agents/agent_order_logic.jl) holds feasible-action construction, fee-aware grid prices, and persistent-target reconciliation. The runtime calls each policy once per public tick and executes only its materialized plan afterward. The active dealer control problem and its approximations are documented in [specialist_model.md](specialist_model.md); the continuing arbitrageur is described in [arbitrageur_model.md](arbitrageur_model.md).

## Authorized observations

`AgentContext` contains the public tick, immutable public book snapshots, the agent's frozen own state, exchange fees, its role-specific current information, and already-published closing midpoints. It contains no Market, live Account, raw book, backing vectors, other policy object, full reference path, or complete primitive draws. Public order records contain public ID, price, quantity and arrival coordinates; they contain no owner-private reservations or account balances. Own state includes inventory, cash, effective limit, all accepted own outstanding quantities/IDs, and pending markets.

Use `observed_book(context, asset)` for owner-filtered BBO/levels. Own orders are available separately through `context.own.orders`; `include_own=true` explicitly includes them in book inspection. Frozen public snapshots are shared across agents, while own tuples contain only their authorized private values.

## Feasible actions and persistent reconciliation

Each policy obtains the shared feasible-action description before choosing its orders. Capacity arithmetic is the same deterministic rule as live admission. Shared reconciliation can release planned cancellations/reductions without mutating the exchange. A zero free-capacity observation therefore does not prevent a valid cancel/new plan.

Signed inventory targets account for current holdings and all outstanding commitments. Independent bid/ask targets specify desired total outstanding quantity, not new quantity to append every tick. Reconciliation cancels opposing or ineligible orders, reduces newer same-price excess first, and adds only the deficit. Dynamic specialists require a price match. For strategies that specify a price bound, the reconciler also accepts better prices within the bound. Reduction keeps priority; added quantity and repricing receive new priority. Lifetime changes require fresh orders. Removals across both sides precede additions. An invalid own-crossed requested pair exposes a policy error instead of producing a crossed plan.

Every message is fixed before execution. A stale cancel/reduce is harmless; a newly infeasible addition is rejected without resizing. An old passive can fill before its planned cancellation, so a later fixed replacement can miss the desired target while remaining inside the absolute limit. The next tick may reconsider the target; there is no same-tick conditional target order or replanning callback.

## Liquidity traders

The runtime supplies only current arrival, direction, requested size, exponential concession and the customer's own Gaussian log-price observation. Y=log(S)+epsilon uses an independent named per-asset observation stream, default sigma .005. U has exponential rate100. Buy/sell bounds are exp(Y+U)/exp(Y-U), rounded on the appropriate side. Arrival, direction and full quantity laws are unchanged. These are ordinary marketable TICK limits; bounded residuals expire without becoming persistent suppliers. No future or true latent path is passed to the policy. The old public-midpoint valuation mode exists solely for controlled historical comparisons.
## Informed trader

[agent_informed_trader.jl](../src/agents/agent_informed_trader.jl) selects the first nonzero market event in `(t,t+lookahead]`, bounded by available reference data, preserving time/ID ordering. Its signal contains that event's identity/time and **actual per-asset midpoint immediately after that event**, from compact `asset_logs_after` snapshots. It does not use the value at `ceil(event_time)`, reveal a future path, or forecast private dealer repricing.

At each authorized cutoff, a valid two-sided owner-filtered public BBO updates the cached full spread and its observation time. Missing sides leave the last observed spread unchanged. Current midpoint precedence is: valid current public BBO midpoint; most recent published indicative closing midpoint; previously observed valid public midpoint. Closing publication occurs after execution and cannot update a cache retrospectively. Bootstrap quotes can initialize the first cache. Without any authorized midpoint/spread, new entries requiring them are skipped. Liquidation after the hold requires neither estimate.

The default per-asset bound is 200 physical units, converted to effective ticks. With N pairs, gross capacity is `2N*effective_per_asset_limit`; it is not a signed net cap. All `2N` assets are considered together, regardless of their arrival ranks. The actual post-event midpoint relative to the observed public midpoint sets direction. Qualifying signals retain full-limit absolute targets, subject to valid entry prices and shared capacity. A zero signal needs no directional position. Thin or price-ineligible books do not cause redistribution of their entire intended allocation to other assets.

For a feasible gross allocation Q ticks over M assets, allocate `floor(Q/M)` per asset, then assign the whole remainder uniformly to one eligible asset able to receive it. If none can receive the entire remainder, choose an eligible recipient, fill its available capacity, and repeat. A dedicated named allocation RNG is isolated from DGP and flow streams. The allocation is retained while its event target remains active; repeated feasibility queries do not redraw it. The default equal per-asset full-limit target has no remainder. Existing inventory/commitments determine incremental orders; a reversal from -L to +L can request 2L.

For actual post-event midpoint `mJ`, frozen public full spread w, and conservative screening fee `f=max(maker,taker)`, forecast `bhat=mJ-w/2`, `ahat=mJ+w/2`. A new buy requires `(1-f)*bhat-(1+f)*p>0`; a sell requires `(1-f)*p-(1+f)*ahat>0`. For `f<1`, break-even bounds are `((1-f)/(1+f))*bhat` and `((1+f)/(1-f))*ahat`. The policy chooses a valid grid price strictly inside the appropriate region and rechecks the direct inequality. Invalid forecast sides or denominators produce no entry. Actual settlement uses realized maker/taker roles, not the screening assumption.

Event-related orders are ordinary `DATE(ceil(tau)-1)` limits. They may take on arrival and during later ranks. Surviving future-DATE remainders become passive only at tick end, after expiration, with fresh resting priority; current-DATE remainders expire before conversion. Expiry removes only the unfilled remainder. After the event, the next public decision can select another visible event and retain/reverse exposure accordingly; the event is not a mandatory forced execution date.

Let `J = ceil(tau)` be the first public tick at or after the event. The policy waits `H = flow.informed_hold_ticks` public ticks before starting liquidation. Omitting the setting or using `"lookahead"` makes H follow `flow.informed_lookahead`. A nonnegative integer overrides it. With a jump at 593.268 and H = 1, the last entry tick is 593, the trader holds at 594 and starts liquidation at 595. H = 0 restores the previous exit at 594.

With no new signal, the trader targets its filled inventory at ticks `J <= t < J + H`. It cancels stale orders and keeps updating its public price observations. The `holding` column in `informed_decisions.csv` identifies positions under this rule. A new visible event takes priority and sets a new jump tick. If informed trading is disabled or no event was previously observed, the trader immediately targets zero.

From `J + H` onward, absent another signal, the target is zero. A `TICK` market order attempts to close the remaining inventory without a profit condition. Any unfilled remainder expires at tick end and is retried on the next decision. If the simulation ends during the hold or with an incomplete exit, the remaining inventory is marked at the final reference price.

## Dealer and arbitrageur

The mandatory dealer uses CARA utility with fixed allocated capital, eliminating accumulated prospective P&L exactly. Its remaining numerical coordinates are exact inventory, log price and a deterministic gap parameter. Default desired liquidity is ten units per feasible side, L=200 and H=10. Both root and all hypothetical continuation states enforce the rounded maker-fee minimum spread. The dealer counts eligible resting orders only at the exact candidate price during both fill estimation and final submission. Orders at other prices are canceled, and new orders at the selected price cover the remaining target. An unattainable fill-probability threshold is recorded without withdrawing a feasible side. [Specialist mathematics](specialist_model.md) describes the full control problem and numerical approximations.

The active arbitrageur uses one selected pair's public ladders/BBOs, own account/orders, structural moments and demand/latency distributions. It receives neither dealer estimates nor latent prices, customer noise, realized ranks or future draws. Causal KL sufficient statistics update only on consecutive valid public observations. A continuing entropic Bellman problem integrates full partial fills and both inventory coordinates, using adaptive inventory triangulation and signed spread/momentum grids. It submits independent marketable TICK limits with bounds chosen before predicted competition. No simultaneous-fill condition, absorbing crossing, forced liquidation phase or holding penalty is added. Missing predictive state uses the last complete state only for permitted risk reductions/repairs. See [arbitrageur_model.md](arbitrageur_model.md).

Shared helpers describe reusable feasibility/reconciliation or statistical mathematics. Dealer, liquidity, informed and arbitrageur strategies remain in their respective agent files. Matching, settlement, admission, lifetimes and random rank assignment remain in the unchanged virtual exchange. Simulation assembles inputs, freezes plans and orchestrates these components.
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
