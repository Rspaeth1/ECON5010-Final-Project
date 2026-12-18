# ECON 5010 Final Project

This project studies how specialist inventories and changing equilibrium targets affect quoted spreads. The baseline simulation generates reference prices, matches liquidity and informed orders against the book, and records where quoted spreads depart from their reference values. It provides a comparison for later runs with an arbitrageur.

## Run the baseline simulation

From this folder, run the main file with Julia 1.12.

```powershell
julia final_project.jl
```

In the Julia REPL or VS Code, run `include("final_project.jl")` from this folder. The main file loads the simulator from `src/FinalProject.jl` and activates the project environment for Plots. It reads `configs/baseline.toml` and writes the results to `outputs/garch_ito_baseline` by default. Pass a configuration path and an output folder as the first and second arguments to run a different setup.

On a fresh Julia installation, restore Plots and its dependencies from the manifest once with `julia --project=. -e 'using Pkg; Pkg.instantiate()'`.

To load just the simulator in a Julia session, run `include("src/FinalProject.jl")` followed by `using .FinalProject`. This uses Julia's standard libraries. Run the checks with `julia --project=. test/runtests.jl`.

## Change the run settings

Public simulation timestamps run from `0` through `run.periods`, advancing by `1` per tick. Internal numerical substeps produce no additional agent actions. The price models, order processing, and forecasts use that same clock. Set `run.periods` for the number of elapsed ticks and `dealer.horizon` for the dealer's risk horizon in steps. Jump rates count expected events per step.

- `margin.unlimited` defaults to `true`. Set it to `false` for cash-funded purchases and fully funded short collateral. Set starting cash in `[margin.bankrolls]` using account names such as `dealer_1`, `liquidity_1`, `informed`, and `arbitrageur`. Inventory limits apply in either mode.
- `flow.informed_lookahead` sets how many future timestamps the informed trader scans. It sees the timestamp and signed size of the first market-wide jump in that window. The default window is one step. The optional `flow.informed_size` caps the position taken in each asset for one shock.
- `fundamentals.model = "project_garch_ito"` selects the active project-specific GARCH–Itô extension. Each named factor configures its weight, constant drift, `omega`, `alpha`, `beta`, `eta`, `zeta`, and optional initial variance.
- `fundamentals.max_substep` sets numerical accuracy within the fixed one-tick interpolation interval. With a one-minute public tick, `1/60` models at one-second intervals, further split at exact market-event times.
- `jump_rate` controls compound-Poisson arrivals. Independent event signs use `jump_up_probability`, and Poisson magnitudes use `jump_magnitude_mean` and log scale `jump_scale`.
- Each named pair sets positive initial prices, its independent fixed log-price hedge ratio, immediate market exposures, error-correction coefficients, constant residual diffusion scales, and retention probability. Retention defaults to zero.

The baseline has two pairs. Reproducible alternatives are `configs/single_pair.toml` and the event-study configuration `configs/retention.toml`. Full equations, units, update order, RNG isolation, interface migration, and numerical limitations are documented in the [model notes](docs/model.md).

## Change agent latency

Each participant gets a rank from 1 through the number of participants on that asset. All ranks act at the same timestamp. The default order is dealer, liquidity trader, informed trader, then the reserved arbitrageur turn. Set `latency.mode = "random"` to draw an order once per asset for the run. Set `latency.seed` to vary those draws while holding the price and order-flow draws fixed.

For an individual asset, list every participant in rank order. This example lets the first liquidity trader reach the dealer's resting quote before the dealer replaces it.

```toml
[[latency.asset_orders]]
asset = 1
agents = ["liquidity_1", "dealer_1", "informed", "arbitrageur"]
```

The explicit order also applies in random mode. In fixed mode, list each participating group in `latency.group_order` in the order you want them to act. Agents in the same group keep their registration order.

## Set book depth and liquidity orders

- `book.depth` sets how many adjacent price levels the specialist can post per side and defaults to one. `book.price_tick` defaults to 0.01 and `book.quantity_tick` defaults to 1. The engine rounds buy prices down, sell prices up, and quantity magnitudes down on both sides.
- `flow.liquidity_price_distribution = "uniform"` draws uniformly across all distinct populated bid and ask levels. The selected quote sets the trade direction. `"weighted"` uses `liquidity_price_weights` by rank on each side, best first. `"market"` draws a side and uses its best level.
- Liquidity order sizes are uniform across quantity ticks from `flow.liquidity_min_size` through `flow.liquidity_max_size`. The baseline uses 1 through 3. For custom probabilities, set `liquidity_volume_distribution = "weighted"` and give one `liquidity_volume_weights` entry per permitted size, smallest first.

Liquidity traders submit market orders that can fill only at their selected level. They request the smaller of the random size and the total quantity resting at that price. Informed traders default to best-level market orders. Dealers post firm limit orders and cancel and replace them on their scheduled turn. Any unfilled resting quantity keeps its reservation until it fills or the owner cancels it. The matching engine handles limit-order price priority, with equal-price resting orders filling in posting order.

The agent files are `src/agent_dealer.jl` for pricing and requesting replacement limits, `src/agent_liquidity_trader.jl` for sampling and submitting market orders, `src/agent_informed_trader.jl` for the jump signal and entry and exit decisions, and `src/agent_arbitrageur.jl` for the reserved arbitrageur participant.

`src/execution.jl` defines the agent interface and routes its requests. At each rank, the executor asks the scheduled agent for an order, sends it to the matching engine, and gives the agent the result. A multi-asset strategy sends ordinary orders, one asset at a time, and can use each result to decide what to send next. Each order can fill in full, fill in part, or receive no fill.

`src/order_book.jl` defines order types and exposes resting prices and quantities. Any registered account can own a resting order. `src/matching_engine.jl` admits and matches orders using the live account and book. `src/accounting.jl` provides cash, position, and collateral calculations, holds reservations, and settles and records fills.

The executor gives every policy a live view of `context.books` that excludes its own orders. BBO, ladders, occupied levels, and displayed quantities all describe other accounts. Use `book_view(book, account.id; include_own = true)` for explicit inspection of your own orders alongside the full book. These views read the existing queues without copying them. Strategies avoid placing buy and sell limits with overlapping prices.

`src/latency.jl` assigns ranks and schedules policy turns. `src/random_draws.jl` coordinates the independent input streams, and `src/reference_prices.jl` builds the fundamental price series. `src/reporting.jl` defines closing records and the fallback marks for empty book sides. `src/simulation.jl` assembles these resources, runs the clock, and collects the outputs.

For experiments in Julia, `simulate(...; additional_agents = [agent])` registers a fresh agent with the baseline participants and schedules it on its chosen assets. Starting bankroll names are checked against the actual registered accounts.

## Run sensitivity analysis

```powershell
julia scripts/run_sensitivity.jl configs/baseline.toml configs/sensitivity.toml outputs/sensitivity
```

Use a `[[sweep]]` table for each setting you want to vary. Give it a path such as `"dealer.gamma"` or `"pairs.1.correction_1"`, then supply either a list of `values` or all three of `start`, `stop`, and `step`. The script runs every combination and keeps the base seed unless you sweep `run.seed` itself. Each sweep saves a comparison CSV and the exact configuration for every case in a new folder.

## Read the results

- `market_reference.csv` and `market_reference.png` show the nontraded market. Diffusion variance, jump variance rate, conditional IV, numerical tick IV, and realized jump variation have distinct columns.
- `reference_prices.csv` and `market_prices.png` show asset references and existing quote observations.
- `factor_variance.csv`, `factor_variances.png`, and `variance_contributions.png` show factor states and the separate variance contributions. Optional CSVs ending in `_substeps` retain the actual shared numerical mesh.
- `pair_spreads.csv` and `spreads_and_targets.png` show raw log spreads, latent targets, gaps, and quoted log spreads.
- `market_events.csv` and `retention_events.csv` persist individual event metadata and pair/event retention accounting.
- Existing fill-ledger, account, dealer-inventory, latency, and pricing-error outputs remain available. `summary.txt` records model/RNG metadata, seed, numerical step, package versions, event counts, fills, and fees. The output folder includes the input configuration and environment manifests.

The baseline destination is `outputs/garch_ito_baseline`. Earlier model outputs remain in their existing folders. The [roadmap](docs/roadmap.md) describes the separately deferred arbitrageur work.

## Keep long runs efficient

CSV files are inspection exports. The simulator, strategies, and sensitivity runner use in-memory objects and do not read these files. Full per-substep CSVs are disabled by default because they can be much larger than the public-tick tables. Enable them when inspecting the numerical mesh:

```toml
[output]
write_substep_csv = false
plot_max_points = 5000
```

`plot_max_points` limits display work per line by retaining endpoints and local minima and maxima within contiguous time bins. Missing-data boundaries are also retained, even if they exceed the budget. Set it to `0` to plot every point. Every existing panel and event marker remains present. Prices, forecasts, trading, statistics, and CSV contents always use the full numerical data.

Normal price generation uses rolling state vectors and retains only public-tick observations and event records. It does not allocate the full substep history, and `path.trace` is `nothing`. Simulation and strategies do not use that history. The main script requests full tracing only when `output.write_substep_csv = true`; an equation audit can request it directly with `reference_path(config, draws; retain_trace = true)`. The generator's default is always compact, including in sensitivity runs. The variance-contribution plot uses public-tick values in normal runs and the full mesh when tracing is requested. Primitive increments remain in `draws` for replay and refinement checks.

Existing substep CSVs are left untouched when export is disabled; `summary.txt` identifies these as older files and reports whether a full trace was retained. The main script prints separate times for primitive draws, reference prices, trading, and output so that slow exports are visible.

The December 9, 2026 comparison used three factors, two pairs, seed 5010, 43,200 ticks, and 60 regular subdivisions per tick: 2,594,963 numerical intervals. Rolling-state generation reduced the retained reference path from 841 MB to 17.6 MB. Counting shared objects once, primitive draws and the reference path together fell from 1.05 GB to 264 MB. Every public diagnostic and all 180,742 fills matched the previous implementation exactly; explicitly enabled full traces also matched every previous numerical state. The two substep CSVs alone occupied 1.86 GB in the earlier run. Measurements apply to this machine and configuration; future dynamic-programming work is not included.
