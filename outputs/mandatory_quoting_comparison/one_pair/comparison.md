# Mandatory specialist quoting: paired baseline comparison

Both runs use the same frozen baseline configuration: 43200 public intervals, decisions/closes at 0:T, seed 5010, 2 specialists, inventory bound 200, desired quantity 10 per side, horizon 10, and random latency.

The user authorized reducing the comparison to one cointegrated pair and edited the baseline log-growth input to 0.03. The frozen config captures that current setup, retaining pair_a and all three common factors. Both policies are rerun on this identical setup; their only policy difference is the requested quoting revision. The earlier four-asset run at log_growth=0.0769 is retained separately and is not used as the control in these tables.

Config SHA256: `17b65d2077ecdc7fa693f01e65372001434b89e9f9d8036e8b5f0010b6c34472`.

Common reference/flow input SHA256: `b24ef9368f48dbbdb5aa1c7f1e109a42aae89bd5a6ccde69ea86f1d72d79eedc`.

Continuation implementation version: 2 → 3. Both processes initialize their caches afresh.

## Inventory and executable availability

All entries below are **previous → mandatory**. Near-limit means |q| ≥ 95% of the unchanged limit. Fractions and excursion lengths use every public close. An excursion is a same-side uninterrupted sequence of qualifying closes; its length counts closes. Exact elapsed spans and endpoint censoring are provided in the excursion CSV. Intratick departures/reentries are not inferred.

Observed excursion duration runs from the first qualifying close to the first observed exit, or to T for a right-censored episode. Censored durations are lower bounds. One public tick is one minute in this configuration. The CSV includes both these durations and consecutive-close counts.

| Asset | Mean absolute q | RMS q | At limit % | Near limit % | Longest observed at-limit duration (ticks) | Public two-sided % |
|---|---:|---:|---:|---:|---:|---:|
| 1 | 170.644 → 151.699 | 184.387 → 159.376 | 84.341 → 3.664 | 84.422 → 22.851 | 25195 → 12 | 0.910 → 94.586 |
| 2 | 118.956 → 159.010 | 154.140 → 165.783 | 59.232 → 4.359 | 59.256 → 26.826 | 25588 → 27 | 1.495 → 93.563 |

## Desired quotes and performance

| Asset | Mean desired reservation − reference | Mean desired spread | Mean public spread | Desired two-sided % |
|---|---:|---:|---:|---:|
| 1 | 0.487 → 54.893 | 1.246 → 0.036 | 3.356 → 0.079 | 0.912 → 96.336 |
| 2 | -0.050 → 54.557 | 1.000 → 0.035 | 3.335 → 0.069 | 1.495 → 95.641 |

Reservation is (desired bid + desired ask)/2 and spread is ask − bid, evaluated only when both prices exist. These conditional means cover different ticks when availability differs. The matched-quote CSV compares the same two-sided timestamps. Reservation is an effective price summary, not a separate fitted state. Public BBOs include all actual resting liquidity; retained favorable orders can differ from the optimizer's desired prices. Missing sides remain gaps. The CSV also contains reservation RMSE, spread quantiles, negative margins, grid-boundary flags and threshold conflicts.

| Agent | Individual fills | Final marked P&L | Sharpe |
|---|---:|---:|---:|
| dealer_1 | 400 → 42258 | 24773.683 → -32837.080 | 0.004830 → -0.004732 |
| dealer_2 | 106 → 42769 | 26347.849 → -31140.071 | 0.006435 → -0.004664 |
| liquidity_1 | 398 → 42234 | -24690.075 → 9935.048 | -0.004814 → 0.001437 |
| liquidity_2 | 107 → 42746 | -26289.571 → 7838.488 | -0.006407 → 0.001179 |
| informed | 9 → 47 | -268.561 → -495.255 | -0.004903 → -0.000439 |
| arbitrageur | 0 → 0 | 0.000 → 0.000 | N/A → N/A |

P&L includes all recorded fees and open inventory marked to the same reference path. Sharpe is mean net P&L change per public close / sample standard deviation, risk-free rate zero, unannualized, using the established reporter. Zero-variance Sharpe is undefined (N/A). One fill counts once for each participating agent.

## Observed economic and numerical problems

The additional liquidity comes with material trading losses. Total venue fees rise from 126.675 to 46698.869. Per-agent fees and P&L before fees are included in the agent CSV; losses are not attributed entirely to fees.

- Asset 1: mean signed inventory -150.195, terminal inventory -120.000. Mean absolute inventory changes 170.644 → 151.699. Large short inventories persist despite the shorter exact-limit excursions.
- Asset 1: desired reservation exceeds the reference by 54.893 on average; public-midpoint RMSE is 60.619. On the same 393 two-sided timestamps, public RMSE changes 1.323 → 22.125. The pricing divergence remains after matching timestamps.
- Asset 1: median desired spread 0.020; 99.181% of two-sided desired spreads are below the same-size maker buy/sell fee benchmark fm*(bid+ask). That benchmark is a reporting calculation, not a paired execution guarantee or an added trading constraint.

- Asset 2: mean signed inventory -158.992, terminal inventory -154.000. Mean absolute inventory changes 118.956 → 159.010. Large short inventories persist despite the shorter exact-limit excursions.
- Asset 2: desired reservation exceeds the reference by 54.557 on average; public-midpoint RMSE is 59.526. On the same 583 two-sided timestamps, public RMSE changes 0.863 → 25.652. The pricing divergence remains after matching timestamps.
- Asset 2: median desired spread 0.020; 99.259% of two-sided desired spreads are below the same-size maker buy/sell fee benchmark fm*(bid+ask). That benchmark is a reporting calculation, not a paired execution guarantee or an added trading constraint.

Execution probabilities remain anchored to the public midpoint, and favorable GTC retention can preserve displaced prices. The reduced continuation assumes future public midpoint M≈hypothetical reference S; the actual persistent exchange exhibits a large, long-lived M−S gap. That observation exposes a limitation of the continuation approximation. The precise contributions of these mechanisms and the finite price grid to the drift require separate analysis. Zero endpoint flags do not establish convergence of the full ten-step solution. No forecast/filter change, holding penalty, capital adjustment, fee change or calibration change was applied to suppress these outcomes.

## Validation and remaining limitations

The revised full run has zero missing desired quotes on inventory-feasible sides and zero desired quotes on inventory-blocked sides. Continuation/root negative-value tests and direct multi-stage enumeration are separate from this realized-path check.

The previous/revised latency-rank CSVs have identical SHA256 hashes: `282bfc3c9638d8157d04a32c2752c9742864a453446be797d119ca727d89bddd`. Full regression output is retained in [regression_tests.txt](regression_tests.txt), and the independent saved-control execution replay is recorded in [execution_replay.txt](execution_replay.txt). The replay checks the final external-queue refinement's noninterference on this baseline; separate one-sided-book tests exercise that refinement's active branch.

- Asset 1: bid/ask threshold conflicts 0/0; negative selected bid/ask margins 42967/35; unresolved quote-grid endpoint fraction 0.000%.

- Asset 2: bid/ask threshold conflicts 0/0; negative selected bid/ask margins 43024/8; unresolved quote-grid endpoint fraction 0.000%.

Mandatory desired liquidity is checked at the frozen decision cutoff. Fills and stale admissions later in the public tick can exhaust a side before the next cutoff. No unrequested intratick replanning/replenishment or guarantee of continuous executable availability was introduced.

The subjective static-queue approximation still excludes depletion/replenishment, informed adverse selection and complete persistent-order control. At the threshold fallback a compulsory quote may have insufficient estimated execution probability. Finite grids, negative expected incremental utilities, inventory persistence, and any wide/shifted quotes remain economic/numerical outcomes, not silently corrected by a holding penalty or a changed calibration.

Initialization/simulation seconds: previous 3.916/441.020; mandatory 4.884/2501.607. These include first-use compilation and diagnostic collection and are descriptive timings, not an isolated speed benchmark.

Figures: [inventory](figures/inventory_trajectories.png), [desired quotes](figures/desired_quote_comparison.png), [executable quotes](figures/executable_quote_comparison.png), [agent performance](figures/agent_performance_comparison.png). Full standard outputs and cutoff-price CSVs are retained separately under `previous/` and `revised/`.
