# Mandatory specialist quoting: paired baseline comparison

Both runs use the unchanged `configs/baseline.toml`: 8 public intervals, decisions/closes at 0:T, seed 5010, four specialists, inventory bound 200, desired quantity 10 per side, horizon 10, and random latency.

Config SHA256: `57831e2dd3b3d15b26466de1fc3abfd604c393bbe373a6c68f6261261e8549e1`.

Common reference/flow input SHA256: `9f358c5539e4bfa7a2be75b9525d062627d0496acbfa2327b1bfded3f3859fec`.

Continuation implementation version: 2 → 3. Both processes initialize their caches afresh.

## Inventory and executable availability

All entries below are **previous → mandatory**. Near-limit means |q| ≥ 95% of the unchanged limit. Fractions and excursion lengths use every public close. An excursion is a same-side uninterrupted sequence of qualifying closes; its length counts closes. Exact elapsed spans and endpoint censoring are provided in the excursion CSV. Intratick departures/reentries are not inferred.

| Asset | Mean absolute q | RMS q | At limit % | Near limit % | Longest at-limit run (closes) | Public two-sided % |
|---|---:|---:|---:|---:|---:|---:|
| 1 | 0.000 → 0.000 | 0.000 → 0.000 | 0.000 → 0.000 | 0.000 → 0.000 | 0 → 0 | 100.000 → 100.000 |
| 2 | 0.000 → 0.000 | 0.000 → 0.000 | 0.000 → 0.000 | 0.000 → 0.000 | 0 → 0 | 100.000 → 100.000 |
| 3 | 0.000 → 0.000 | 0.000 → 0.000 | 0.000 → 0.000 | 0.000 → 0.000 | 0 → 0 | 100.000 → 100.000 |
| 4 | 0.000 → 0.000 | 0.000 → 0.000 | 0.000 → 0.000 | 0.000 → 0.000 | 0 → 0 | 100.000 → 100.000 |

## Desired quotes and performance

| Asset | Mean desired reservation − reference | Mean desired spread | Mean public spread | Desired two-sided % |
|---|---:|---:|---:|---:|
| 1 | 0.166 → 0.166 | 0.949 → 0.949 | 1.938 → 1.938 | 100.000 → 100.000 |
| 2 | 0.058 → 0.058 | 0.770 → 0.770 | 1.507 → 1.507 | 100.000 → 100.000 |
| 3 | 0.046 → 0.046 | 0.988 → 0.988 | 1.872 → 1.872 | 100.000 → 100.000 |
| 4 | 0.285 → 0.285 | 0.638 → 0.638 | 1.146 → 1.146 | 100.000 → 100.000 |

Reservation is (desired bid + desired ask)/2 and spread is ask − bid, evaluated only when both prices exist. These conditional means cover different ticks when availability differs. The matched-quote CSV compares the same two-sided timestamps. Reservation is an effective price summary, not a separate fitted state. Public BBOs include all actual resting liquidity; retained favorable orders can differ from the optimizer's desired prices. Missing sides remain gaps. The CSV also contains reservation RMSE, spread quantiles, negative margins, grid-boundary flags and threshold conflicts.

| Agent | Individual fills | Final marked P&L | Sharpe |
|---|---:|---:|---:|
| dealer_1 | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| dealer_2 | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| dealer_3 | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| dealer_4 | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| liquidity_1 | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| liquidity_2 | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| liquidity_3 | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| liquidity_4 | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| informed | 0 → 0 | 0.000 → 0.000 | N/A → N/A |
| arbitrageur | 0 → 0 | 0.000 → 0.000 | N/A → N/A |

P&L includes all recorded fees and open inventory marked to the same reference path. Sharpe is mean net P&L change per public close / sample standard deviation, risk-free rate zero, unannualized, using the established reporter. Zero-variance Sharpe is undefined (N/A). One fill counts once for each participating agent.

## Validation and remaining limitations

The revised full run has zero missing desired quotes on inventory-feasible sides and zero desired quotes on inventory-blocked sides. Continuation/root negative-value tests and direct multi-stage enumeration are separate from this realized-path check.

- Asset 1: bid/ask threshold conflicts 0/0; negative selected bid/ask margins 0/0; unresolved quote-grid endpoint fraction 0.000%.

- Asset 2: bid/ask threshold conflicts 0/0; negative selected bid/ask margins 0/0; unresolved quote-grid endpoint fraction 0.000%.

- Asset 3: bid/ask threshold conflicts 0/0; negative selected bid/ask margins 0/0; unresolved quote-grid endpoint fraction 0.000%.

- Asset 4: bid/ask threshold conflicts 0/0; negative selected bid/ask margins 0/0; unresolved quote-grid endpoint fraction 0.000%.

Mandatory desired liquidity is checked at the frozen decision cutoff. Fills and stale admissions later in the public tick can exhaust a side before the next cutoff. No unrequested intratick replanning/replenishment or guarantee of continuous executable availability was introduced.

The subjective static-queue approximation still excludes depletion/replenishment, informed adverse selection and complete persistent-order control. At the threshold fallback a compulsory quote may have insufficient estimated execution probability. Finite grids, negative expected incremental utilities, inventory persistence, and any wide/shifted quotes remain economic/numerical outcomes, not silently corrected by a holding penalty or a changed calibration.

Initialization/simulation seconds: previous 6.333/4.432; mandatory 7.267/5.040. Runs overlapped; these are descriptive timings, not an isolated speed benchmark.

Figures: [inventory](figures/inventory_trajectories.png), [desired quotes](figures/desired_quote_comparison.png), [executable quotes](figures/executable_quote_comparison.png), [agent performance](figures/agent_performance_comparison.png). Full standard outputs and cutoff-price CSVs are retained separately under `previous/` and `revised/`.
