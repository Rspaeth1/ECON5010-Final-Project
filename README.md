# ECON 5010 Final Project

A Julia market simulation with a reference-price DGP, a persistent virtual exchange, and frozen-information agent plans. It includes mandatory CARA specialists and an active KL-adaptive cross-asset arbitrageur.

## Run

```powershell
julia final_project.jl
julia final_project.jl configs/single_pair.toml outputs/single_pair
julia --project=. test/runtests.jl
```

Use Julia 1.12. `include("final_project.jl")` also runs from the Julia REPL/VS Code. Local source loading needs no `Pkg.add("FinalProject")`: use `include("src/main/FinalProject.jl"); using .FinalProject`. Restore plotting dependencies once on a fresh installation with `julia --project=. -e 'using Pkg; Pkg.instantiate()'`. Restart an existing Julia session after the changed type definitions.

## Responsibilities

- `src/virtual_exchange/`: canonical grids/book storage, admission/matching/lifetimes, deterministic accounting, fixed-message execution, latency rank assignment.
- `src/agents/`: permitted policy interface, shared feasible actions/reconciliation, and each implemented policy.
- `src/main/`: configuration/units, compact flow and reference-data preparation, public-tick runtime, metrics and serialization.
- `src/price_series_generation/`: primitive DGP draws, provenance, reference equations and variance mathematics.

See [exchange rules](docs/exchange.md), [agent interfaces](docs/agents.md), [dynamic specialist mathematics](docs/specialist_model.md), [runtime/data contracts](docs/runtime.md), [DGP/horizon units](docs/model.md), and [specialist verification](docs/specialist_verification.md). See the [CARA/KL requirement audit and results](docs/cara_kl_verification.md).

## Dynamic program grids

Edit [dp_nodes.toml](configs/dp_nodes.toml) to change the specialist and arbitrageur grids. The baseline uses **33 base quote candidates per side** and **25 arbitrageur spread nodes**. Quote sizes stay in the market preset. Changing `scenario_count` from five changes the specialist's innovation distribution.

The bundled market presets specify `dp_nodes_file` relative to the preset. Each invocation reads the grids once for both runs. Inline settings take precedence for custom experiments. Existing single-file configs still load, and saved `config.toml` and `resolved_config.toml` files contain the effective grids so they can be replayed independently. The sensitivity runner accepts parameters such as `dealer.model.quote_nodes` and `arbitrageur.spread_nodes`.

In Julia, use `FinalProject.read_settings(path)` for a merged dictionary or `load_config(path)` for a validated configuration. If you supply a raw dictionary without a file path, relative links resolve from the project's `configs` directory.

## Current configuration and migration

The editable baseline retains the user's run length and uses **three factors and one pair**, with `max_substep=0.016667` (actual regular spacing 1/60 tick), log-growth input .03, and random latency. These user settings are preserved. Numerical substeps do not add agent decisions or evolve physical time between latency ranks. The dynamic policy is substantially more expensive than the legacy rule; benchmark a shorter run before a long experiment.

| Setting | Default/meaning |
| --- | --- |
| `dealer.quote_quantity` | 10 physical units of desired **total outstanding** quantity per side |
| `dealer.limit` | 200 physical units of absolute inventory on the dealer's asset |
| `dealer.policy`, `dealer.horizon` | `"dynamic"`, 10 integer public ticks; `"legacy_as"` is an explicit comparison only |
| `dealer.model.capital_coefficient` | .10; fixed risk capital = coefficient × effective physical inventory limit × configured initial own price |
| `dealer.model.minimum_fee_spread`, `minimum_fill_probability` | true: rounded maker roundtrip covers fees; .01 cumulative H-tick fill threshold |
| Dealer numerical grids | 21 log prices, 33 base quote candidates per side, 5 gaps, 81 fill distances and 5 innovations |
| `flow.informed_limit` | 200 physical units per asset; total gross capacity is `2N * effective_limit` |
| `flow.arbitrageur_limit` | 200 physical units per asset; selected-pair continuing entropic DP |
| `flow.liquidity_limit` | `"unlimited"`; a finite nonnegative bound is optional |
| `flow.informed_enabled` | `true`; false disables event entries while retaining target-zero liquidation |
| `flow.informed_lookahead` | 1 public tick, locating the first qualifying nonzero event anywhere inside the window |
| `flow.informed_hold_ticks` | `"lookahead"` or omitted follows `informed_lookahead`. Set a nonnegative integer for a fixed delay. Zero restores immediate liquidation. |
| `flow.liquidity_probability` | 1 arrival probability per asset/public tick |
| `flow.liquidity_buy_probability`, `price_tolerance_rate`, `observation_std` | .5 buy probability; exponential rate100; independent log-observation std .005 |
| Liquidity size | Uniform over quantity ticks in the physical range 1–3; weighted volumes remain configurable |
| `book.price_tick`, `book.quantity_tick` | 0.01 currency units and 1 physical asset unit |
| Exchange fees | Maker 0.0005, taker 0.001, using full-precision notional fees and realized per-fill roles |
| `margin.unlimited` | `true`; false is rejected because funded-mode development is deferred |
| Latency | Fixed mode uses dealer/liquidity/informed/arbitrageur group order; `mode="random"` draws a fresh uniform per-asset permutation at the start of every public tick; explicit per-asset overrides remain fixed |

The dynamic specialist must maintain positive desired liquidity on every inventory-feasible side. Only the corresponding inventory boundary removes a side; negative marginal utility does not. Only eligible GTC quantity at the selected price counts toward the ten-unit target. The specialist cancels orders at other prices and submits the remaining quantity at the selected price. Fill-probability conflicts trigger a candidate-price search and, when unavoidable, a recorded compulsory-quote fallback. Continuation cache version 4 invalidates all previous wealth-state and optional-action values. See the [current equations and reconciliation](docs/specialist_model.md) and [CARA/KL verification](docs/cara_kl_verification.md).

`book.depth`, old liquidity price-distribution/price-weight settings, and `flow.informed_size` are retired. Dynamic specialists target one bid and one ask per asset. Unchanged eligible quotes keep their queue priority. The legacy AS comparison retains its price-bound rule. Liquidity now submits price-sensitive, explicitly marketable TICK limits. Informed event entries retain their DATE-limit strategy. Taking limit remainders stay pending for the public tick; only surviving GTC/future-DATE quantities become passive at tick end with fresh resting priority. TICK/current-DATE expire first; custom IOC never converts. IOC retains the project's next-asset-latency-step meaning.

Dealers now filter noisy own-price observations and use only their paired asset's public BBO midpoint. They do not receive true current references or realized volatility. The .002/.0005 noise defaults and all new preference/numerical defaults are demonstration choices. `gamma`, `sigma`, and `k` affect only `legacy_as`. Dynamic beliefs require fixed cointegration intercepts; the retention example explicitly selects the legacy comparison while preserving the DGP's retention support.

All ordinary plans use a common beginning-of-tick cutoff and are materialized before execution. Actual arrivals can reject stale infeasible requests without resizing/replanning. Outstanding orders, pending markets, priority and reservations persist until fills, amendments or their specified expiry.

In random mode, ranks are drawn at logical latency zero before any ordinary tick plans execute, including tick zero after bootstrap. A dedicated latency RNG advances across ticks and is reproducible from `latency.seed` or the flow's latency seed. Random rank changes do not reprioritize previously accepted orders or change price/flow draws. `data/latency_ranks.csv` records `time,asset,rank,agent,group` for each public tick in either mode. Lightweight collection retains the RNG/current schedule but omits rank history.

## Input and reporting horizons

The current examples preserve the completed unit migration and its prior numerical DGP scale. This is not annual volatility calibration. For annual-input coefficients with daily reports:

```toml
[time]
tick_duration_seconds = 60.0
parameter_horizon_ticks = 525600.0
reporting_horizon_ticks = 1440.0
```

Changing only the reporting horizon leaves generated prices and trading unchanged. To re-express source coefficients themselves:

```julia
using TOML
settings = FinalProject.read_settings("configs/baseline.toml")
daily_inputs = rebase_settings(settings, 1440.0)
config = load_config(daily_inputs)
```

The pure helper preserves the effective reporting horizon and source object. Changing the input horizon without converting dimensional values changes the model. Only the listed DGP fields normalize at loading; legacy dealer currency sigma and all agent horizons remain per public tick. The [exact mapping and normalized GARCH–Ito convention](docs/model.md#configurable-source-and-reporting-horizons) remain authoritative. Missing time metadata defaults both horizons to one and physical duration to unspecified.

## Prepared transitions and reusable data

```julia
config = load_config("configs/baseline.toml")
reference = prepare_reference_data(config)  # reference_data/, separate from experiment output
flow = draw_trading_inputs(config)
state = prepare_run(config, reference.dataset.path, flow)
transition = step!(state)
result = simulate(state)  # continue the same state, preserving live orders and caches
```

Use `collection=:light` in `prepare_run`/`simulate` for repeated rollouts without research histories or fill-ledger retention. Full collection remains the export default. Fine drivers and full traces are explicit replay/refinement/diagnostic modes, not runtime requirements. For a different flow realization on the same compatible reference path, use `draw_trading_inputs(config; seed=UInt64(99))`.

## Sensitivity analysis

```powershell
julia scripts/run_sensitivity.jl configs/baseline.toml configs/sensitivity.toml outputs/sensitivity
```

Each `[[sweep]]` gives a parameter and either `values` or `start/stop/step`. Axes use raw source units: correction values `[10512.0,31536.0]` at the 525600-tick input horizon resolve to `[0.02,0.06]` per tick. Rebase dimensional axes too when rebasing inputs; reporting-only changes need no axis conversion. Compatible agent/exchange cases reuse cached DGP data. Every case saves source/resolved configs, unit metadata and separate flow provenance; sweep metrics use the same indicative-close validity convention as ordinary reporting.

## Paired market comparison

Running `final_project.jl` with the baseline executes one seed twice, first with the arbitrageur and then without. Both markets use the same reference path, trading inputs, and priority draws. The second market starts with fresh books, agents, and accounts. The inactive account retains its place in the arrival roster and sends no messages. An explicitly disabled configuration such as `configs/retention.toml` remains a standalone inactive run. Use a separate output directory for each seed or standalone experiment.

The active run keeps the existing layout in `outputs/garch_ito_baseline/` or the supplied output directory. The inactive run has its own full export in `without_arbitrageur/`. Configuration files on disk stay unchanged. Paired runs collect a decision record every tick for the entry statistics. Both runtime reports list the same one-time reference and trading-input preparation costs.

- `figures/asset_performance.png` and the companion PDF compare average executable bid-ask spread and midpoint RMSE in price units. Each asset uses its own valid two-sided closes in each market.
- `tables/paper_tables.md` displays both Section 6 tables. Each also has a full-precision CSV and a LaTeX minipage for the draft (`table_1.tex`, `table_2.tex`). The fragments use booktabs and tabularx. Dashes and CSV NaN indicate an undefined mean.
- Table 1 groups completed decisions from flat inventory by absolute pre-trade deviation and direction. Spread columns use pre-trade ask minus bid. Target and filled percentages condition on attempts, including one-sided fills as zero completed hedge.
- Table 2 reports active minus inactive. The three pricing errors are mean squared log errors in squared basis points on the intersection of valid two-sided closes for both assets in both markets. Average bid-ask spreads use the figure's samples. Coverage and specialist inventory use all closes.
- `tables/sample.csv` records the seed, sample sizes, skips, convergence failures, and numerical diagnostics. `tables/agent_pnl.csv` compares terminal net profits. A pair is one observation for a multi-seed study. For that study, average the within-seed differences across independent seeds.

## Outputs

Missing run, `data/`, and `figures/` directories are created. CSVs go in `data/`, PNGs in `figures/`; source `config.toml`, reloadable per-tick `resolved_config.toml`, unit/flow metadata, environment TOMLs and `summary.txt` stay in the run root. Historical results are not rewritten.

Executable BBO prices/quantities/availability remain distinct from positive indicative closes. Empty executable sides remain missing; plots preserve gaps. Existing price, spread and inventory panels identify the series used. Terminal orders and commitments are exported without forced cancellation or invented terminal fills.

Unsuffixed DGP variance-rate columns remain per tick. `_per_horizon` columns and rate/decomposition plots use the selected reporting horizon; standard deviations use its square root. Actual tick IV, conditional next-tick IV, C/B/Q, jumps and levels keep their original units. Scaled instantaneous rates are not forecasts of future integrated variance.

Substep CSVs/traces are disabled by default. Enable `output.write_substep_csv=true` only for inspection; normal simulation/strategies never read CSVs or require the full fine trace. `output.plot_max_points=5000` affects display sampling only; zero plots all available points.

Two additional summary PNGs are written with normal runs: `figures/agent_performance.png` (six agent panels) and `figures/asset_performance.png` (two asset panels). To add just these figures to an existing exported run without repeating its simulation:

```powershell
julia --project=. scripts/add_performance_figures.jl outputs/garch_ito_baseline
```

Agent P&L includes fees and unrealized inventory marked to reference midpoints. Sharpe is mean tick P&L change divided by its sample standard deviation, with risk-free rate zero and no annualization. Drawdown uses cumulative P&L; percentages require a positive running P&L peak, and the absolute drawdown is also shown. Final inventory and average signed holdings divided by the inventory limit are displayed per asset. Unlimited/zero limits and undefined risk metrics display N/A. Trade counts count each individual fill involving the agent; the venue is not an agent. Asset summaries use valid two-sided public BBOs, show observation counts, and omit missing quotes rather than substitute indicative prices. Exact definitions are in [runtime/reporting](docs/runtime.md#additional-performance-reporting).

New researcher-only tables include `dealer_decisions.csv`, `dealer_order_retention.csv`, `informed_decisions.csv`, `informed_orders.csv` and `informed_pnl_decomposition.csv`. Set `dealer.model.diagnostic_interval=0` to disable sampled dealer records. No diagnostic table is a strategy input. See the [requirement audit and measured runtime/convergence results](docs/specialist_verification.md), and run `scripts/benchmark_specialist.jl` / `scripts/check_specialist_numerics.jl` before a long refined-grid experiment.

The active arbitrageur uses a fixed capital coefficient of 0.1, KL reference weight of 100, forgetting factor of 1 and discount half-life multiplier of 1. The baseline grids have 25 spread nodes, 5 momentum nodes, 21 utilization nodes and 9 imbalance nodes. The default action budget is 21 targets plus hold. Each inventory and spread direction uses both legs' visible depth to select distinct executable sizes. Set [arbitrageur] enabled=false to isolate the specialist model. Bellman accuracy defaults to .01 currency units; residuals, boundary extensions and nonconvergence are exported. These starting grids are not numerically converged across resolutions. [Arbitrageur mathematics](docs/arbitrageur_model.md) distinguishes the exact reductions from the predictive and numerical approximations.

Additional outputs include arbitrageur decisions/realizations, liquidity valuations, closing account states, research performance tables, and arbitrageur/specialist execution PNGs. Calendar annualized Sharpe is an additional evaluation column when physical tick duration is given; it never enters the optimization. The main entry point saves initialization, simulation and allocation measurements in runtime_metadata.toml. Historical verification documents describe superseded versions and are labeled accordingly.
