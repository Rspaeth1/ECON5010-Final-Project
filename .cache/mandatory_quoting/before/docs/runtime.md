# Runtime and reusable data

[simulation.jl](../src/main/simulation.jl) exposes `prepare_run`, `step!`, `simulation_result`, and `simulate`. [trading_inputs.jl](../src/main/trading_inputs.jl) owns flow/latency preparation. [reference_data.jl](../src/main/reference_data.jl) owns compatible exogenous data caching. The DGP recursion remains in `src/price_series_generation/`.

## Observe, plan, execute, close

Initialization opens accounts/books, prepares the asset rosters and dedicated latency RNG, and submits explicit bootstrap GTC quotes before the first common observation. Their priority is `(-1,0,sequence)`. Fixed mode assigns its asset-specific ranks once. Random mode draws its first ordinary ranks at public tick zero after bootstrap, then redraws at each subsequent public tick. Bootstrap is not repeated as an early dealer turn on ordinary ticks.

Both bootstrap and ordinary plans pass the shared owner/asset-routing validation before submission. A policy cannot submit opening quotes on another account or on an asset outside its assigned universe.

For each public timestamp `t` in `0:T`:

1. At logical latency zero, random mode draws a fresh uniform permutation for each asset. Prepare one independently seeded noisy dealer observation per asset and read the previous completed exchange state. Construct one immutable public snapshot tuple.
2. Construct each agent's own frozen tuples and role-specific authorized information from that cutoff.
3. Update permitted policy caches and build every agent's complete materialized plan across all its assets. No ordinary exchange mutation occurs until all plans exist.
4. Route fixed messages by that tick's asset-specific rank. Apply cancellations/reductions before additions in each plan. Actual arrival coordinates determine admission, priority and expiry.
5. Match each instruction, activate affected pending markets, finish that asset's latency step, then expire due IDs and convert eligible surviving taking limits at its final rank. Accounts update immediately across books; there is no physical DGP time between ranks.
6. Recompute read-only closing indications and collect actual executable quotes/quantities. Publish the close for a subsequent cutoff.

There is no submit/result/next-policy loop. Execution reports never generate revised same-tick actions. Frozen plans can become stale or miss a desired target; rejection/partial fills/late amendments follow the mechanical rules in [exchange.md](exchange.md). Numerical substeps, public ticks, and latency ranks remain separate clocks.

Randomization uses a persistent dedicated latency RNG, seeded from `latency.seed` when supplied, otherwise the existing flow latency seed. All participant permutations on an unoverridden asset are equally likely; separate per-asset shuffle seeds isolate explicit overrides from other assets' draws. Existing `latency.asset_orders` remain fixed exceptions. Neither group order nor prior tick rank gives random-mode priority. Draws do not consume DGP, flow or policy RNG streams, and the RNG is retained through `step!`/continuation. There is no extra random draw during bootstrap or reporting. Agent contexts continue to expose their permitted observations; no private schedule/world reference is added.

A fresh draw may happen to repeat the previous permutation. Repetition is permitted so every permutation remains equally likely on each tick.

Accepted orders retain original arrival coordinates. Resting priority remains fixed except that a taking-to-passive conversion receives fresh resting priority. New arrivals use current ranks. An IOC accepted at an asset's final rank still expires after rank one on the next public tick, whichever participant occupies that newly randomized rank. Rank counts remain asset-local.

Full collection records participant-by-tick integer rank matrices; fixed mode stores one reusable column. Exports stream the actual assignments as `time,asset,rank,agent,group` in `data/latency_ranks.csv`. `SimulationResult.latency_schedule` remains the most recently executed schedule; `latency_history` provides its full recorded timeline. Lightweight collection stores no rank history, but retains the current schedule, roster and RNG needed for identical continuation. Reporting never advances that RNG.

`prepare_run(config,path,flow)` initializes once and retains books, pending requests, expiry buckets, stable IDs, reservations, policy caches, allocation RNG state, previous published marks, and compact future-event information. `step!(prepared)` advances exactly one public tick and returns its close plus incremental venue fees and fill count. It returns `nothing` once available data end. `simulate(prepared)` composes this same transition. `simulation_result(prepared)` collects a report without rebuilding or mutating the economic state. The returned `continuation` preserves terminal live orders; no execution is invented beyond T.

## Terminal progress

The terminal runner enables `simulate(...; progress=true)`. A helper in `simulation.jl` updates an exponential moving average after every completed public step: `EMA = alpha*step_seconds + (1-alpha)*previous_EMA`, initialized from the first sample. Estimated remaining calculation time is that average multiplied by the remaining number of steps, including the tick-zero step. Default alpha is .1; output appears after the first sample, approximately every five seconds of calculation, and at completion. It shows completed/total steps, elapsed calculation time, ETA and average seconds per step. Initialization, exports and printing are excluded from the estimate. Resuming a prepared run keeps its existing completed count and estimates only the remaining steps using new timing samples. API calls remain quiet by default; `progress_alpha`, `progress_interval` (seconds) and `progress_io` can override the reporting settings. Progress state does not enter agent/exchange state or random draws.

## Closing observations and metrics

Every close calls the dealer indication routine with **actual closing inventory and its frozen cutoff belief**. It does not pass a true reference price, draw another observation, update the filter or submit quotes. Dynamic indications re-evaluate the reduced root quote calculation; two sides give their midpoint, one side gives that indicated price, and no sides use the filtered median. The positive minimum-price display boundary is flagged. These are indicative policy marks, not executable liquidity. Dealers and liquidity traders cannot use those marks as a latent-price fallback.

Executable bid/ask prices, available quantities and side availability are separate. An empty side remains NaN/zero quantity; the indication is not advertised as executable liquidity. The published indicative midpoint can become the informed trader's fallback only on a later decision cutoff.

Ordinary reporting and sensitivity use `comparison_metrics` with one validity convention: finite positive midpoints support logarithms; unavailable executable observations remain gaps and are omitted from their RMSE. Main price/spread comparison metrics use indicated closes and are named accordingly. Outputs additionally distinguish executable midpoint error. Effective inventory-limit diagnostics use the quantity-grid effective bound; unlimited accounts are labeled `unlimited`, not as having a finite cap. Summary policy labels and message counts come from the registered policies, including the explicitly inactive arbitrageur.

## Exogenous datasets and provenance

`prepare_reference_data(config)` saves `reference_data/dgp-<key>.bin` and readable provenance TOML separately from `outputs/`. Keys compare the **resolved numerical DGP**, including ordered factor/pair/asset identities, periods/seed, parameters, and numerical resolution. They exclude dealer/agent settings, fees, exchange grids, physical labels and reporting horizon. Compatible strategy comparisons and sensitivity cases reuse reference data. Incompatible keys generate a separate dataset; an incompatible/corrupt same-key cache is rejected and regenerated with a warning. Dimensions alone never certify reuse.

Loading also checks the payload's primitive root, controlled-input flags, requested forced event/retention values, and trace mode. A same-process payload placed under an incompatible cache filename is regenerated instead of being relabeled as the requested experiment.

Provenance records model/schema version, actual primitive root, requested seed, resolved process, input-unit metadata, IDs and forced-event/retention flags. `draw_primitives(...; events=..., retention_marks=...)` is an explicit controlled experiment. `controlled_primitives(draws,"reason")` labels deliberately altered fine drivers. Caller-modified realized inputs must not be described as newly sampled. Completed reference paths independently own event and retention metadata, and trace timestamps are copied when tracing is explicitly requested.

`draw_trading_inputs(config; seed=UInt64(...))` can intentionally vary flow while retaining a fixed reference path. Flow provenance is separate: root/latency seeds, ordered assets, quantity grid, arrival and size laws, and an optional controlled-input description. Routine reuse after changing a generating law is rejected. Actual realized sizes/marks/flags remain realized data. Named stream isolation preserves the original DGP RNGs; allocation randomness uses a dedicated policy stream.

`PrimitivePaths` holds generation/replay/refinement inputs only: mesh, events, retention marks, three Brownian matrices, and provenance. DGP mathematics no longer calls a liquidity-policy sampler. Mesh intervals are validated in one pass. Deliberate coarsening checks named process/row identity, changes only resolution, and aggregates the same Brownian increments.

## Memory and collection

Fine generation drivers are local inside reference-data preparation. They are released after the reference path/optional diagnostics have been built. Runtime reference data contain only public-tick latent midpoint values and compact exact event midpoint tuples; the prepared run has no full `ReferencePath` or `PrimitivePaths` field. Retaining fine drivers explicitly for replay/refinement is a separate researcher choice.

Default `collection=:full` records the research histories and private ledger needed by exports. Observation history references the same quote/indication matrices as the result. `collection=:light` retains current continuation state, latest close, incremental fees and fill count without allocating full quote/inventory histories or retaining the fill/outcome ledger. Accounts, outstanding instructions and policy behavior remain the same. Full-ledger realized-PnL reconstruction is terminal/reporting work; it is not replayed at every step.

Vector books remain intentional. Owner/ID indexes avoid copying/scanning the private world for every owner snapshot. Pending counts are incremental, retry work is triggered by affected books, and expiry visits due IDs. Physical vector insertion/compaction remains linear; no O(1) deletion claim or tree-based framework is made. Fresh measurements and verification are recorded in [verification.md](verification.md).

Funded execution, arbitrageur dynamic programming and calibration remain deferred. Active dealer DP and researcher-only diagnostics are described in [specialist_model.md](specialist_model.md). The subsequently requested agent/asset summary figures are reporting-only additions described below.

Practical legacy `RunConfig` constructor arities remain per-tick. Their reserved positional depth slot must be one and has no operational sizing/depth role; source `book.depth` is always rejected with migration guidance.

## Additional performance reporting

Each normal full export now includes two additional PNGs, without changing the existing six figures:

- `agent_performance.png`: all registered agents' Sharpe, maximum percentage drawdown (also annotated with absolute drawdown), final total P&L, final inventory by asset, average inventory/limit by asset, and number of individual fills. The venue fee account is excluded.
- `asset_performance.png`: each asset's mean executable full bid-ask spread and public BBO midpoint versus reference midpoint RMSE, with valid observation counts.

The pure calculations are in `main/reporting.jl`. `scripts/write_performance_figures.jl` only plots their results. `scripts/add_performance_figures.jl` reads existing accounting/quote/reference CSVs and writes only these two PNGs, so a long reference-generation or simulation job need not be repeated. No new exchange, strategy, accounting or DGP inputs are collected. Full ledger reconstruction assumes the initially flat accounts established by initialization. The saved-ledger reader requires the existing full fill history, terminal accounts/constraints, public quotes, reference prices and source config.

At each close t, net cumulative P&L is cumulative signed cash flow from fills minus recorded fees, plus inventory valued at the existing reference midpoint. Starting cash is excluded from P&L. Tick change is `r(t)=PnL(t)-PnL(t-1)`, with `PnL(-1)=0`, so time-zero trading/fees count. Reported Sharpe is `mean(r)/sample_std(r)`, risk-free rate zero, **per tick and unannualized**. No assumed bankroll or capital normalization is introduced. Fewer than two closes or zero P&L-change volatility makes Sharpe undefined (N/A).

Let `peak(t)=max(0,PnL(0),...,PnL(t))`. Absolute maximum drawdown is `max_t(peak(t)-PnL(t))`. Percentage drawdown is the maximum of `100*(peak(t)-PnL(t))/peak(t)` over closes with a **positive** peak. It can exceed 100% when P&L subsequently turns negative. A loss from a zero peak has no defined percentage; if P&L never has a positive peak and loses money, the percentage is N/A while the absolute drawdown is still shown. Flat zero P&L has zero drawdown. The percentage and absolute maxima need not occur at the same close.

Final inventory is signed physical holdings by asset. Average inventory/limit is the arithmetic average of signed holdings across the `0:T` post-trading closes divided by that account's effective physical per-asset limit. Holdings across different assets are not netted together. Unlimited or zero limits produce N/A. Each matching fill increments the buyer's and seller's trade count once, including partial fills and either fee role; pending/unfilled instructions do not count.

Asset spread is `ask-bid`, averaged across valid two-sided closes. Public midpoint is `(bid+ask)/2`; its RMSE uses aligned finite positive reference midpoints. Missing sides, nonpositive prices and crossed quotes do not become synthetic observations. Each panel displays its actual sample count, and entirely absent observations are N/A. Calculations use every available close regardless of the existing plot sampling budget. Reporting uses local accumulators and never changes orders, cash, positions, reservations, policies or continuation state.

## Specialist observation and research collection

`DealerObservationState` owns independent per-asset named RNGs and only the current y vector. Bootstrap and ordinary tick0 share y0. A dealer context contains only its own noisy log observation, a paired public midpoint scalar, its own ladder/own state and static own-pair/demand statistics. Other ladders and indicative-midpoint vectors are sanitized. The main runtime never computes a dealer strategy or forecasts another dealer's actions.

Full collection samples `dealer_decisions.csv`/`dealer_order_retention.csv` at `dealer.model.diagnostic_interval` (zero disables dealer samples). It also records informed decision/submission metadata and exports `informed_orders.csv` and actual FIFO `informed_pnl_decomposition.csv`. True references, noisy signals and private policy diagnostics are researcher outputs; they are not policy inputs. Open residual lots are marked to the final reference without invented execution or exit fees. Lightweight mode collects no research histories or fill/outcome ledger. `last_timings` reports observation, planning, exchange and closing wall seconds without changing economic state. The benchmark script separates these costs and reports cache memory/hits/misses.
