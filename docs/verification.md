> This file records the earlier exchange/agent-refactor verification. The subsequent authoritative dynamic-specialist changes, current tests, numerical convergence, performance and requirement-by-requirement audit are in [specialist_verification.md](specialist_verification.md). Earlier liquidity, dealer-information and immediate-remainder descriptions below are historical and superseded by [exchange.md](exchange.md), [agents.md](agents.md) and [specialist_model.md](specialist_model.md).
# Refactor verification, 9 December 2026

This records the implemented repository against `Codex_Exchange_Agents_Refactor_Prompt.md`, sections 0–17. The specification supersedes the old execution semantics. Trading results are intentionally different; DGP mathematics and the completed configurable log-horizon work remain unchanged. A later user request supersedes its once-per-run random-latency rule: random ranks now refresh independently for each asset at the beginning of every public tick. Fixed mode retains the configured order. See the current [runtime contract](runtime.md).

## Checks actually executed

Environment: Windows, Julia 1.12.7, one Julia thread, CPU target `znver3`. Local project dependencies resolved successfully in offline mode. Both local `include` and `using FinalProject` entry points loaded successfully. An existing Julia session must be restarted after these type changes.

| Check | Actual result |
| --- | --- |
| `julia --project=. test/runtests.jl` | **45,241/45,241 passed** after the per-tick random-latency revision, 51.0 s including test compilation |
| Independent comparison with the latest pre-refactor source snapshot | **96/96 passed**; baseline 480 ticks, single-pair 240, retention 240; all comparable primitive DGP arrays, public states, exact events, IV quantities and full substep traces identical |
| Initial refactor export integration, before the later PNG additions | **3,158/3,158 passed**: 3,140 across baseline reporting horizons 1440 and 525600, single-pair and retention cases; another 18 grid/missing-liquidity checks |
| Per-tick latency export integration | **666/666 passed** in random and fixed modes, including actual time/asset/rank/account/group rows, unequal asset participant counts and all eight normal PNGs |
| Independent fixed-mode comparison against the immediately preceding source | **126/126 passed** across baseline, single-pair and retention configs with three seeds each; reference paths, fills, prices, inventories, cash/fees, schedules, terminal orders and policy message totals match exactly |
| Actual six-case sensitivity entry point | **82/82 passed**; compatible reference cache reused, all five config/provenance TOMLs present per case, resolved configs reload, no Plots dependency loaded |
| Exact replay of the reported executable-quote spikes | **1,924/1,924 exported BBO rows reproduced exactly**, including missing sides; 2,429 fills, matching the baseline run |
| `final_project.jl` with a three-tick source config, initial implementation check | Completed, 19 fills; compatible reference data reused; all stage-start and elapsed-time messages appeared; CSVs and six figures written |
| Dependency resolution, initial implementation check | `Pkg.offline(true); Pkg.resolve()` succeeded; only required standard-library dependency declarations added |

The export cases use an explicit event at 0.5 to exercise exact-event informed information and persistent orders. Source text, per-tick resolved configs, physical/substep units, reporting-horizon scaling, metadata, terminal orders, unlimited-account labels, optional traces and automatic directory creation are checked. Changing only reporting horizon produces identical reference prices, fills, executable quotes and indicated closes. Additional exports check an effective inventory bound of 2.0 from a configured 2.4 with quantity tick 0.5, correct capacity-hit counts, and missing executable prices/zero quantities without replacing them by an indication. The existing price figure was visually inspected for distinct reference, executable and indicative series and missing-quote gaps.

The source files `time_units.jl`, `reporting_units.jl` and `variance.jl` also have identical SHA-256 hashes before and after the refactor. This complements, rather than replaces, the numerical and reporting-isolation regressions.

Reproduction scripts and logs from this implementation are in `.cache/exchange_refactor/`: `dgp_regression.jl`, `integration.jl`, `verify_sweep.jl`, `profile.jl`, their logs, the exact short source config, generated output folders, and the untouched `before/` source snapshot. These are task evidence, not runtime dependencies. The permanent behavioral regression suite lives in [test/](../test/runtests.jl).

## Requirement-by-requirement verification

| Specification | Implemented behavior and evidence |
| --- | --- |
| 0. Authoritative scope | New frozen plans, GTC dealer quotes, TICK liquidity, DATE informed entries, full-precision fees and explicit unlimited-margin support replace prior semantics. No DP, alternative DGP or calibration introduced. |
| 1. Responsibilities | [order_book.jl](../src/virtual_exchange/order_book.jl) owns grids/storage/public queries; [matching_engine.jl](../src/virtual_exchange/matching_engine.jl) admission/matching/lifetimes; [accounting.jl](../src/virtual_exchange/accounting.jl) deterministic settlement/reservations; [execution.jl](../src/virtual_exchange/execution.jl) fixed-message routing; [latency.jl](../src/virtual_exchange/latency.jl) rank assignment. Policies and shared planning remain in `agents/`; runtime-only authorization is in [observations.jl](../src/main/observations.jl). `architecture.jl` checks actual ownership and reachable objects, rather than banning arbitrary helper names. |
| 2. Defaults and grids | All ordinary examples use dealer quantity 10/limit 200, informed and arbitrageur limit 200 per asset, unlimited liquidity and unlimited cash margin. Physical quantities truncate toward zero in builders; live admission validates canonical integer ticks without resizing. Finite effective limits and side-specific safe prices are tested at quantity ticks 1 and 0.5. Source `book.depth`, liquidity price-selection settings and `informed_size` fail with migration guidance; funded mode fails clearly. See `order_book.jl`, `simulation.jl`, and `time_units.jl` tests. |
| 3. Information and timing | Immutable public snapshots, filtered views and own tuples expose neither live world/accounts nor backing mutable queues, other policies or full future paths. Runtime authorizes only role-specific information. All full plans precede ordinary execution; tests vary later passive fills under the same cutoff and obtain identical fixed requests. Bootstrap priority is (-1,0,sequence); the later user-requested revision redraws random ranks at each tick, with no DGP time between them. See `book_views.jl`, `architecture.jl`, `simulation.jl`, `latency.jl`. |
| 4. Feasibility and stale plans | One mechanical capacity rule supplies both local feasibility and live admission. Buy/sell commitments do not net, planned removals can release local room, accepted requests reserve once, and stale additions reject whole. Fixed reductions clamp removal to the surviving remainder. No state-copy trial matching, affordability search or same-tick replanning. See `execution.jl`, `book_views.jl`, `exchange_invariants.jl`. |
| 5. Reconciliation | Shared target reconciliation preserves better prices and oldest equal-price quantities only up to desired totals; newer excess is reduced, added quantity receives new priority, repricing/lifetime changes cancel/new. Both-side removals precede additions. Inventory reversals can request 2L. See `book_views.jl`, `agent_policies.jl`, `simulation.jl`. |
| 6. Matching and fees | Unpriced markets sweep all eligible levels; limit marketability follows live prices even with flag false and never bypasses the bound. Own orders are skipped; own-crossed remainder cancellation retains valid external fills. Fees are unrounded proportional cash amounts with actual per-fill roles. Individual-fill arithmetic is prepared before mutation; numeric failure leaves that fill unsettled. See `order_book.jl`, `execution.jl`, `fees.jl`. |
| 7. IDs and lifetimes | Stable global IDs and price/tick/asset-rank/sequence priority survive partial fills and reductions. Custom IOC expires after the next asset latency step, including rollover; TICK and DATE expire after their asset's final rank; GTC persists. Final-step matching precedes expiry; terminal orders survive. Tests include unequal asset rank counts. See `execution.jl`, `simulation.jl`, randomized invariants. |
| 8. Pending markets | Separate FIFO unpriced queue preserves original ID, lifetime and reservation. New priced remainder posts before pending activation and the next message. Later worse-price fills, self-blocked older requests, no double reservation and no unpriced-to-unpriced invented execution are tested. Due-ID buckets and incremental pending counts remain consistent. See `execution.jl`, `exchange_invariants.jl`. |
| 9. Liquidity | Named arrival/direction/volume streams are separate compact runtime inputs. Liquidity plans fix feasible quantity at the cutoff, submit unpriced TICK requests, and are not capped by displayed liquidity. Explicit unlimited inventory and finite alternatives are tested, including volume beyond current depth. See `execution.jl`, `simulation.jl`, stream-isolation tests. |
| 10. Informed | First future nonzero event inside the window supplies exact event-time post-event midpoint tuples, not ceiling-tick prices or dealer forecasts. Cutoff-only public spread cache, midpoint fallback, no-history skip, strict fee inequalities on grid edges, full-universe per-asset limits, stable dedicated allocation RNG, whole-remainder/capacity handling, DATE maker remainders, reversals, configurable holding periods, immediate exits and partial TICK liquidation retries are tested. See `agent_policies.jl`, `specialist_integration.jl`, `reference_prices.jl` and `simulation.jl`. |
| 11. Dealer/arbitrageur | Existing AS price formula retained; GTC reconciliation treats ten as total desired outstanding side quantity and preserves favorable older levels without a depth cap. Price/size are fixed before arrival. Arbitrageur has per-asset capacity 200 and remains inactive. See `simulation.jl` and policy-object ownership tests. |
| 12. Closing/reporting | Read-only dealer indication uses actual closing inventory and current reference; one-tick positive floor is separately flagged. Executable BBO/size/missingness remain distinct. Publication is subsequent-cutoff information. Ordinary exports and sensitivity call the same finite-positive metric implementation; effective limits and unlimited labels are explicit. See `simulation.jl`, `reporting.jl`, export integration. |
| 13. DGP/reuse | Resolved process identity includes ordered named rows, parameters, seeds, resolution and schema, excludes unrelated agent/reporting settings, and governs saved data reuse. Flow provenance is separate. Forced inputs are labeled, completed paths own event/retention metadata, incompatible laws/rows reject reuse, and deliberate coarsening aggregates the same increments. Existing DGP equations and horizon tests plus independent snapshot comparison pass. See `architecture.jl`, `reference_prices.jl`, `time_units.jl`. |
| 14. Runtime/performance | Fine generation buffers are absent from prepared runtime and policy objects. Compact event records preserve authorized lookahead. Mesh validation is one pass. Full simulation composes the same `step!`; reporting between steps preserves accounts, orders, policy/RNG state and published marks. Lightweight collection avoids full histories/ledger while matching final economic state and fill count. Forward sweeps, batched vector compaction, owner/ID indexes and due-ID expiry are covered by randomized invariants. Fresh measurements are below. |
| 15. Documentation | [exchange.md](exchange.md), [agents.md](agents.md), [runtime.md](runtime.md), README and [model.md](model.md) describe current executable defaults and edge behavior. Historical measurements remain explicitly historical in [performance_history.md](performance_history.md). Detailed dealer/arbitrageur control policy remains deferred. |
| 16. Meaningful regression | Existing equation, simultaneous/boundary-event, conditional-IV moment, Brownian, named-stream, coupled-refinement and horizon tests retained. New tests cover timing/privacy, stale arrivals, all lifetimes, pending activation, conservation/atomic failures, allocation, grid limits, ownership and continuation equality. Four randomized seeds exercise 25 ticks, four ranks and two assets with mixed lifetimes and finite/unlimited accounts. Obsolete adaptive/selected-level/funded/forced-exit expectations were replaced deliberately. |
| 17. Completion | Code, integration, current documentation, requirement checklist and fresh measurements completed. Remaining supported scope and deferred work are explicit below. |

## Second audit: frozen decision timing

Re-read the authoritative specification and followed the current runtime from bootstrap through `plan_tick!`, fixed-message execution, expiry and closing publication. `step!` obtains the complete materialized plan vector before its first execution call. Execution never receives a policy object or calls a policy. There is no arrival-time quote closure, live account field on an agent, fill-driven replan or second same-tick informed decision.

[timing_boundaries.jl](../test/timing_boundaries.jl) adds direct tests beyond the earlier generic timing probe. Liquidity and informed arrivals precede dealers. At the common cutoff the dealer already has its desired bootstrap quantity, so its fixed ordinary plan is empty. Earlier arrivals then exhaust the opening asks and change its inventory; the dealer still does not replenish that tick. The informed plan remains a four-asset plan of fixed 200-unit requests even though only seven units per asset remain after the earlier three-unit liquidity buys. Reusing the original frozen context after execution yields the same decisions; computing from the changed state would differ.

The recorder test verifies that bootstrap observes the shared empty pre-submission book, has no unauthorized private information or closing publication, and runs only during initialization. Ordinary tick zero sees completed bootstrap quotes but no future closing mark. Tick one receives the preceding published close. A new intra-tick BBO does not refresh the informed spread cache: missing asks at the cutoff preserve the previously observed spread/time even when the book gains asks later that tick. Existing tests retain custom IOC rollover, unequal asset rank counts, frozen stale replacements, and full/step/light continuation equality.

## Second audit: agent information boundaries

The callback boundary consists of immutable `AgentContext`, `BookView`/`PublicBook`/`PublicOrder`, `OwnState`/`OwnOrder`, fee values and authorized role information. Public snapshots are shared; private snapshots contain only that owner's state. The actual reachable graph, including the view's backing book, is traversed in tests. It contains no mutable queues, account, market, prepared runtime, full reference path, primitive drivers or other policy. Separate policy-cache ownership checks exclude aliases to private runtime arrays. Matching later changes live inventory, reservations and queues without changing a previously delivered context.

The role-specific assertions now check the actual information fields and values:

| Role | Additional information delivered |
| --- | --- |
| Dealer | Only its asset's current reference midpoint |
| Liquidity | Only its current arrival draw, direction and size |
| Informed | One qualifying event's ID/time, derived public jump tick and exact post-event midpoint tuple |
| Arbitrageur | No extra private signal; configured hedge ratios are its own immutable policy parameters |

Runtime-only [observations.jl](../src/main/observations.jl) selects these permissions; policies are never called with that selector's private reference/flow arguments. Published previous closes are public observations. Their later use as an informed fallback does not expose an unpublished current dealer reference.

## Second audit: file responsibilities and corrected gaps

| Component | Checked responsibility |
| --- | --- |
| Order book | Grids, ordered records, storage/indexes, frozen public feed, owner filtering and levels; no price-bound eligibility, forecast or target selection |
| Matching engine | Live admission, eligible counterparties, priority, self-skip, remainder/lifetime handling and accepted-order mutation; no agent dispatch, economic target, forecast or affordability search |
| Accounting | Shared deterministic capacity, fees, balances, reservations and prepared atomic settlement; no policy sizing or preferred replacement search |
| Execution | Route already-fixed new/cancel/reduce messages; no policy calls or special dealer/informed branches |
| Latency | Assign asset-local ranks from the supplied roster once; no strategy execution or DGP advancement |
| Shared agent infrastructure | Permitted observations, fixed request construction, read-only feasibility and target reconciliation; calls the same mechanical capacity/admission rule as execution, does not mutate the exchange |
| Individual policies | Economic signals, inventory/quote targets, fee-aware entry criteria and owned caches; no matching, settlement, reservation mutation or expiry processing |
| Simulation/runtime | Assembly, authorization, common cutoffs, plan staging/routing, stepping and collection; closing calls the dealer indication routine rather than reproducing its price formula |
| DGP/data | Numerical reference generation, named drivers, compact runtime inputs and provenance; no agent execution or exchange state |

Two gaps were corrected during this pass:

1. **Bootstrap routing:** ordinary plans checked their owner and assigned assets, but bootstrap plans bypassed those checks. Both now use the shared `validate_plan_routing` contract before submission. Invalid opening plans naming another account or an unassigned asset throw; focused tests reproduce both cases. The helper is in the agent interface, not the matcher.
2. **Cache payload compatibility:** the cache filename and effective DGP identity did not independently establish the payload's forced-input and trace-mode compatibility. Loading now checks primitive root, controlled/forced flags, supplied event and retention values, and trace presence. Tests deliberately place same-process payloads under incompatible keys and verify warning/regeneration instead of relabeling the realized experiment.

No strategy or DGP rule changed in this second audit. The complete numerical DGP comparison and export/unit checks were rerun. Second-audit logs and the quote replay are in `.cache/spec_reaudit/`; the implementation evidence/snapshot in `.cache/exchange_refactor/` remains intact.

## Executable quote spikes: exact replay diagnosis

The reported baseline chart was traced to the live order IDs and replayed against its saved source config. All 1,924 closing BBO rows match exactly. This is an effect of GTC retention and desired **total** side quantity, including old economically favorable quotes, after nearer-priced liquidity is consumed. The diagram is displaying actual remaining best prices, not prices of guaranteed executions at that time.

At tick 274 on Asset 3:

- Old dealer asks ID 226 (six units, arrived tick 23) and ID 252 (one unit, arrived tick 26) remain at **111.47**.
- Those seven units count toward the desired ten-unit total ask quantity. The dealer submits only **three** new units at **83.66**.
- The liquidity trader buys those three fresh units at 83.66. The remaining best ask is therefore **111.47**.
- Closing indication is approximately **83.23**, and reference is approximately **94.14**. The inventory-dependent indication is distinct from the old executable ask; dealer inventory is 71 units at the close.

The converse occurs for bids. At tick 375 Asset 1 has seven surviving bid units at **75.57** from tick 279 after nearer bids fill. At tick 414 Asset 2 has seven surviving bid units at **82.54** from tick 295. These old levels become visible at the touch when better-priced opposing execution opportunities are exhausted.

The higher-ask/lower-bid retention rule is explicitly prescribed by section 5 of the specification. Counting those retained quantities toward the side target and preserving them GTC explains the repeated plateaus/spikes. There was no matching-priority violation in the traced executions. Changing quote retention, aging, replacement or target interpretation would change policy behavior, so none was changed in response to the chart. The detailed replay is `.cache/spec_reaudit/spikes.log`, with cutoff/closing ladders in `spike_orders.csv`.

## Per-tick random-latency follow-up

The later user request replaces only the original once-per-run random-rank rule. `latency.mode="random"` now draws one fresh uniform participant permutation per unoverridden asset at logical latency zero on **every** public tick, including zero after bootstrap. Fixed mode retains its prior order; explicit asset overrides remain supported. A dedicated persistent latency RNG drives only these schedules. Existing order arrival priority and asset-local expiration coordinates are unchanged; an IOC rolling into the next tick is eligible through that tick's newly assigned rank one.

[latency.jl tests](../test/latency.jl) verify all six three-agent permutations, independent asset frequencies, override isolation, current-tick redraws, persistence of original GTC IDs/priority, frozen plans under changed execution outcomes, unequal rank counts, full/step/light reproducibility and no RNG advancement from reporting or stepping beyond the terminal horizon. Latency mode/seed changes leave DGP and flow draws unchanged. Rank history uses compact integer matrices in full mode, one stored column in fixed mode, and zero columns in lightweight mode. Exported rank rows now include the public timestamp.

The independent fixed-mode comparison loads an untouched source snapshot from immediately before this revision. Only the comparison module's qualified type-name prefix is normalized in policy labels; numerical data and message totals use exact comparisons. Logs, the snapshot and export artifacts are in `.cache/tick_latency/`. No long 43,200-tick research run or historical outputs were rewritten for this change.

## Refactor runtime, allocations and reachable memory

The following measurements were recorded during the earlier refactor audit, before the later reporting and per-tick latency additions. They are preserved as measurements of that version, not presented as a new benchmark of random mode.

Remeasured after the second audit on the current baseline: 480 public ticks (481 trading cutoffs including zero), three factors, two pairs/four assets, seed 5010, actual regular DGP spacing 1/60 tick. Both full and light runs produced 2,429 fills, identical terminal accounts and 21 live orders. The light result retained no fill ledger. The process first generated inputs/path and ran each simulation mode to compile them, then measured one warmed invocation of each. These are representative single samples, not a statistical benchmark or a forecast for 43,200 ticks. The fresh log is `.cache/spec_reaudit/profile.log`; initial implementation measurements remain in `.cache/exchange_refactor/profile.log`.

| Operation | First-call seconds | First-call allocated bytes | Warm seconds | Warm allocated bytes |
| --- | ---: | ---: | ---: | ---: |
| Fine DGP drivers | 1.6221 | 172,406,091 | 0.00186 | 3,433,236 |
| Reference path | 1.4750 | 190,107,583 | 0.00111 | 325,806 |
| Full simulation | 6.4917 | 632,769,510 | 0.04707 | 50,411,923 |
| Light simulation | Compiled separately before measurement | — | 0.05926 | 48,394,432 |

First-call measurements include JIT work and are not warmed execution rates. Allocation totals measure all allocations during the invocation, not memory retained afterward. The sampled light run was slightly slower; its demonstrated benefit here is smaller retained research state, not a claimed speedup.

| Object graph | Reachable bytes (`Base.summarysize`) |
| --- | ---: |
| Explicit fine drivers, retained by the profiling script only | 2,752,831 |
| Public/diagnostic reference path without full trace | 197,263 |
| Compact runtime reference | 18,525 |
| Compact trading inputs | 33,084 |
| Full result plus continuation state | 1,269,578 |
| Light result plus continuation state | 81,594 |

Reachable size is neither OS peak RSS nor a sum of independent simultaneous allocations; object graphs can share arrays. The profiler deliberately retains generation objects for measurement. Normal runtime does not keep their Brownian arrays/mesh alive. Plotting/export and process startup are excluded from warmed simulation timings; the actual CLI was tested separately. Vector insertion/compaction remains O(n). No tree-book redesign or long-horizon scaling claim is made.

## Supported scope and remaining limitations

The supported study path uses unlimited cash margin, explicit configured inventory constraints and finite representable tick quantities. Funded execution rejects clearly. A prepared run preserves all economic state through its available horizon but does not invent future reference data or terminal trades. Native serialized cache files are schema/model-versioned local research artifacts, not a portable dataset interchange format.

Dealer DP, arbitrageur DP, a new dealer sizing optimizer, calibration, new returns/variance models, and the separate portfolio/agent chart suite remain outside this implementation. No optimality or statistical calibration claim is made. Existing historical outputs were preserved. No unrelated issue requiring a separate change was identified.
