# CARA/KL implementation and verification — 2026-12-10

> The results below predate the change to specialist repricing. The [current specialist policy](specialist_model.md) retains eligible orders only at the selected price. The historical comparisons used the earlier price-bound rule.

The authoritative source is the attached **Implement CARA Specialists and a KL-Adaptive Dynamic Cross-Asset Arbitrageur** specification, preserved at `.cache/cara_kl/specification.txt`. The user separately authorized using the last fully observed predictive state for missing-state risk-reducing valuation only, with no new convergence exposure.

The implementation is complete. The mathematical regression suite passes **90,353 assertions** on Julia1.12.7. Controlled comparisons use241 public decisions (ticks0–240), seed5010 and a frozen pre-edit configuration. They do not represent a completed long baseline run. The editable baseline was subsequently changed by the user to1440 ticks and correction inputs6072; those edits are preserved. The experiment DGP remains pinned to the saved earlier configuration, with corrections21024 at the525600-tick source horizon.

## Requirement-by-requirement audit

| Specification section | Implementation and verification |
| --- | --- |
| 1. Scope | CARA specialists, fee feasibility, independent customer valuations and active KL/entropic arbitrageur implemented. All five exchange files, all four price-generation files, informed strategy and time-unit implementation match the pre-change snapshot byte for byte. |
| 2. One pair | Baseline/single-pair examples use the existing first pair and all three common factors. Multi-pair exchange/runtime infrastructure is retained; `pair_index` chooses one arbitrageur pair. |
| 3. Parameters | Existing dealer capital/H/L/Q retained. Customer sigma=.005, rate100; arbitrageur defaults .1/1/100/1, L200 and grids17/5/21/9/21. Current user configuration edits are preserved. |
| 4. Customer valuation | Runtime-only named per-asset Gaussian streams supply current scalar Y; neither a path nor a generator reaches the policy. Arrival, direction, size and concession streams remain independently named. Buy/sell bounds and TICK marketable-limit semantics are preserved. |
| 5. Eligibility | Stable Gaussian-plus-exponential survival with exact zero-noise limit. Monte Carlo, extreme arguments, monotonicity, nested levels and quote-shift direction tested. |
| 6. CARA objective | U=1-exp(-Pi/KD), with fixed initial capital, preserved H and terminal inventory marking. No added holding penalty, discount, bankruptcy rule or forced liquidation. |
| 7. Wealth elimination | V=1-exp(-P/KD)*J; J0=1. Wealth coordinates/interpolation/config fields removed. Direct accumulated-P&L trees independently verify the reduced values. |
| 8. Dealer information | Current posterior scenarios use sigmaL conditionally; posterior variance is not added again. One common root action is checked against brute-force pair integration. Existing scalar filter and authorized paired midpoint remain. |
| 9. Dealer factorization | Log B integrates exact monetary carrying gains; maker execution gains and every capped size outcome feed reusable side arrays. Joint selection matches independent terminal-utility integration. |
| 10. Mandatory/fee spread | Root and continuation require every feasible side; rounded `(1-fm)*ask >= (1+fm)*bid` and strict bid<ask hold. Fee-compatible anchors/search preserve mandatory quoting. GTC eligibility, favorable-price retention, quantities and priority tested. |
| 11. Arbitrageur information | Public books, own state, static structural/demand/rank distributions only. No latent path, private observations, future flow/ranks, dealer state or indicative dealer marks. Recursive ownership tests and frozen-plan perturbations verify boundaries. |
| 12. Structural reference | phi0, stationary/innovation variances, centered spread and full R0 use analytical structural moments. Exact initialization and independent covariance quadrature tested. |
| 13. KL estimation | Recursive A/b/c/n and persistent reference implement the specified regularized mean and variance. Recursive versus batch agreement tested. No stale regression rows. |
| 14. Stability | Joint 2D convex quadratic solve checks interior, face minima and vertices with a documented interior margin. No independent coefficient clipping. Feasibility and local quadratic optimality tested. |
| 15. Missingness | Three consecutive valid public spreads are required for an update; gaps restart the chain. Same-cutoff calls are idempotent. User-authorized stale complete state can value current reductions/repairs only; it cannot permit new or reversed convergence exposure. |
| 16. Frozen prediction | Immutable theta/sigma snapshot throughout each solve. eta=theta2*v and specified transition used; exactly zero theta2 removes eta, every representable nonzero value keeps it. |
| 17. Joint returns | C0=C2*a+.5*k2*Qe*a²; structural residual variance checked for PSD. R2/R1 and independent five-node innovations implement the specified joint law. |
| 18. Preferences | KA fixed once at first valid public pair; effective physical L is used. Delayed first valid BBO delays initialization rather than resetting it. beta=exp(-kappa/multiplier). |
| 19. Entropic Bellman | Continuing discounted entropic recursion, independent of historical wealth. Tests check contraction, measured residuals and capped nonconvergence. |
| 20. Continuing trading | No liquidation phase, absorbing zero crossing, prescribed policy shape or extra penalty. Hold, flatten, reduce, repair and reverse targets remain available. A profitable synthetic state produces real independent orders. |
| 21. Targets | Scalar alpha maps through Amax into TWO physical target inventories, rounded toward zero. NoTrade retains actual holdings; alpha0 flattens. Unequal monetary capacities and inherited inventories are covered. |
| 22. Frozen execution | Current public marks/ladders/depth and demand/rank distributions freeze for a solve; modeled replenishment reuses this environment. This is an explicit subjective approximation. |
| 23. Competition | Full volume law and nested reservation-price prefixes yield discrete partial fills. Before probability is .5 for random per-asset ranks or configured fixed relative priority, without observing realized schedules. |
| 24. Submission | Worst needed visible price is fixed BEFORE modeled depletion. Actual legs are ordinary independent marketable TICK limits. A test removes one leg after planning and verifies the other still fills, leaving residual risk. |
| 25. Monetary accounting | Modeled execution costs use exact signed monetary slippage plus fees. Hypothetical continuation uses the specified linearization; root independently verifies all25 exact expm1 monetary scenarios. Venue settlement is unchanged. |
| 26. Reduced state | Only z, eta and two inventories enter the economic state. No wealth, individual price-scale, estimator-parameter or full-book state is added. |
| 27. Adaptive inventory | Exact unequal-capacity m/r bounds map to canonical physical ticks. Full rectangle corners, root, hedges and small residual anchors are retained. Nonnegative 2D barycentric interpolation reproduces affine inventory coordinates. Earlier-anchor protection fixes an audit finding. |
| 28. Signed prediction | Signed spread/momentum grids use current stable AR(2) stationary covariance and root coordinates; no symmetry of V/policy is assumed. |
| 29. Boundaries | Explicit constant-edge predictive extension is counted with maximum overshoot. It is not called an invariant domain. Physical inventory is never clipped by interpolation. Domain refinement is reported below. |
| 30. Five-scenario factorization | Actual discrete residual MGF, not continuous-normal MGF. Independent brute-force25-scenario linearized integration agrees to numerical precision; exact root remains25. |
| 31. Post-decision execution | Reuse price-integrated B and sparse execution kernels; aggregate equivalent outcomes only within the declared numerical interpolation. Both inventory coordinates remain present. |
| 32. Iteration | Warm starts use physical inventory and old/new eta mapping; current operator/tolerance always recomputed. Stop at residual <=(1-beta)*monetaryTolerance; explicit cap warnings/flags, no stale-convergence label. |
| 33. Performance | Preallocated iteration arrays, static scenario tuples, cached interpolation and sparse outcome kernels. Removed boxed generator residual calculations. Dealer cache version4 invalidates old action/wealth tables. Cross-policy parallelism is not enabled because shared dealer caches require coordination first. |
| 34. Verification | Full existing venue/DGP/horizon/frozen-timing regressions plus independent CARA, KL, return, partial-fill, mesh, contraction, warm/cold, risk-neutral, missingness and synthetic actual-execution tests. |
| 35. Experiments | Previous mandatory model; CARA only; fee spread; revised customer valuation; complete model. Identical latent and arrival/direction/size hashes checked. Historical candidate grids are preserved in the CARA-only control; extra fee-feasibility anchors belong to the fee stage. |
| 36. Outputs | Per-policy decisions, actual accounts/realizations, predicted versus actual inventory changes, gross/net P&L and fees, inventory/limit excursions, coverage/spreads/depth, latent/public log errors/MSE/persistence, estimator/solver/boundary statistics and additional PNGs. Sharpe remains evaluation only. |

## Mathematical and numerical evidence

The independent two-stage specialist tree retains accumulated prospective P&L explicitly. Absolute expected-utility errors at price resolutions21/41/81 are **3.4167e-7, 3.3485e-8, 3.0243e-8**. This small-state calculation verifies the CARA recursion; it does not establish convergence of all default H10 policies.

At the H10 diagnostic q10, median S100, d=.005 and posterior variance3.3851e-6, price/quote/gap refinement changes bid/ask and monetary CE:

| Grids | Bid | Ask | CE |
| --- | ---: | ---: | ---: |
| 21/9/5 | 99.16 | 100.72 | 5.62012 |
| 41/17/9 | 98.60 | 101.28 | 6.48922 |
| 61/25/13 | 98.76 | 101.03 | 6.49220 |

The local reference at starting grids gives99.16/100.72 and CE5.59721. Price/gap interpolation, action discretization and reusable-family approximation still matter.

For a frozen synthetic tight public book, q=(20,-19), z=.01, eta=.0001, theta=(.001,.015), KA4100 and the matched experiment's structural moments:

| Arbitrageur numerical change | Root monetary CE |
| --- | ---: |
| Starting17/5/21/9/21 | 9.74876 |
| Predictive domain width ×1.5 | 11.26978 |
| Spread nodes33 | 9.03476 |
| Momentum nodes9 | 9.74657 |
| Inventory utilization33/imbalance13 | 9.91784 |
| Action nodes41 | 9.75238 |

Every solve satisfies the cent fixed-point error criterion for its OWN discrete operator, but domain/spread/inventory changes materially move value. All six select flattening alpha0 in this diagnostic; that does not imply policy convergence elsewhere. Starting mesh has196 physical inventory nodes,16660 states,98 iterations, residual.00071560 and error bound.00930758. Ten predictive operator transitions extend beyond the domain, with maximum overshoot.00194749 log units. **Starting grids are not established as numerically converged.** Full rows are in `outputs/cara_kl_verification/data/default_grid_sensitivity.csv`.

## Completed controlled comparison

All five cases have latent-path SHA256 `69541d71b1aea4085c9ca803fc34eeb05a0dc44c9c5d316f100667bf6e006fe9` and arrival/direction/size SHA256 `27017d60636028e67beefe67c04b9994c9883fec1357714cf48d021ac99448cd`. The changed concession rate deliberately rescales its independent draws; the new Gaussian stream does not shift any existing stream.

| Case, 240 ticks | Initialization seconds | Simulation seconds | Allocation traffic, GB | Retained runtime, MB | Fills |
| --- | ---: | ---: | ---: | ---: | ---: |
| Previous mandatory extended-log | 9.31 | 29.01 | 1.075 | 9.98 | 16 |
| CARA only, historical grid/demand | 6.10 | 16.98 | 1.781 | 1.24 | 16 |
| Add fee feasibility and its candidate anchors | 4.55 | 13.43 | 2.506 | 1.13 | 0 |
| Add noisy fundamental customer valuation/rate100 | 4.78 | 38.13 | 7.109 | 1.67 | 184 |
| Complete, final mesh/solver | 5.92 | 97.92 | 11.792 | 2.29 | 184 |

GB/MB are decimal. Retained runtime is `Base.summarysize`, not process peak RSS; allocation traffic includes garbage subsequently collected. CARA-only retained state is about88% smaller and observed simulation time is lower, while allocation traffic is higher. These cases include compilation and concurrent work, so neither ratio is an isolated hardware speedup claim.

The previous and CARA-only cases have identical actual inventory trajectories/fills on this short realization: dealer net P&L is -49.83/-30.50 and tick Sharpe -.1601/-.0959. Desired quotes differ slightly, but executed outcomes do not. The fee-only cohort has no trades: zero P&L and undefined Sharpe, not an invented zero Sharpe. Numerical anchors change admissible candidate choices along with fee feasibility, so that stage includes the necessary discretization adaptation.

With the revised customer law, dealer net P&L is62.75/156.95, fees8.71/6.98, tick Sharpe.02410/.12943 and inventory RMS24.6385/13.6859. Mean absolute holdings are18.7801/10.1162. Both dealers have100% two-sided closing availability and zero time at/above90% of inventory capacity; longest corresponding excursions are0 ticks. Average spreads are2.81593/3.65568, fee-adjusted2.71641/3.55095. Quote-center biases versus latent prices are.30555/.48355. Per-asset/public-spread MSE, persistence, volume, gross/net agent results and full trajectories are in the comparison CSVs/PNGs.

The arbitrageur chooses NoTrade on all241 decisions in the final controlled baseline. It has zero fills/P&L and undefined Sharpe. All241 Bellman solves converge,240 warm-start, with9673 total iterations,3315–17085 states and maximum fixed-point error bound.0099872. The public BBOs, specialist/customer outcomes and market-quality measures are identical with versus without the arbitrageur. Public/latent spread MSE is4.59418e-5, public spread persistence.59267 and volume309 units in both. **There is no measured arbitrageur price-discovery improvement in this experiment.** The profitable synthetic execution test separately verifies that the implementation can enter and experience an asymmetric actual fill.

These are short illustrative, uncalibrated results. Price-discovery comparisons require actual arbitrageur participation and longer matched-path experiments; faster modeled convergence alone is insufficient evidence.

## Interpretation and outstanding limitations

Exact reductions are CARA wealth-state elimination, dealer side integration under mutually exclusive directional demand, the eta reduction at exactly zero theta2, and the discrete residual-return MGF factorization. They are distinct from economic beliefs: constant structural moments, Gaussian prediction, dealer scalar filtering/deterministic gap and hypothetical known S, ignored dealer counterparties, frozen replenished public books, M-based customer valuation beliefs for the arbitrageur and linearized hypothetical monetary returns.

Numerical approximations include finite scenarios/actions, log-price/gap interpolation, the non-Cartesian inventory mesh and positive-B execution projection, predictive edge extension, finite domains and finite stopping tolerance. The contraction bound does not cover these discretization errors. Wider/refined-grid policy studies and longer economic experiments remain necessary before interpreting strategy performance.

The one-off allocation correction reduced a representative44-iteration warm solve from85.6MB to about0.42MB, preserving values/iteration count. This is allocation traffic, not peak resident memory. Removing the dealer wealth dimension theoretically removes a full grid factor; actual runtime and retained-state improvements must be measured rather than assumed. Timing includes Julia compilation and some cases ran concurrently, so comparisons below are observations, not isolated hardware speedup estimates.

Research outputs use true latent prices only after decisions. Tick Sharpe is mean/std of net tick P&L increments, risk-free0. An additional calendar annualization uses sqrt(365*86400/tickSeconds); undefined zero-variance cases are NaN. It is never optimized. Durations and histories refer to public ticks; sampled policy diagnostics should be interpreted at their configured recording interval.

The current1440-tick editable baseline and the earlier10080-tick baseline have not been run to completion here. Repeated current-operator Bellman solves dominate the active case. Actual completed comparisons are limited to240 ticks; no long-run execution, price-discovery improvement, global policy convergence or calibrated economic validity is claimed. No economic penalty, DGP adjustment or forced trade was added to improve results.

## Reproduction

```powershell
julia --project=. test/runtests.jl
julia --project=. scripts/check_specialist_numerics.jl
julia --project=. scripts/check_arbitrageur_numerics.jl outputs/cara_kl_verification/complete_optimized/config.toml
julia --project=. scripts/compare_cara_kl_case.jl . complete outputs/cara_kl_verification/complete_verified 240 outputs/cara_kl_verification/complete_optimized/config.toml
julia --project=. scripts/report_cara_kl_comparison.jl
```

The frozen config argument prevents live configuration edits from changing a comparison's DGP. Source snapshot `.cache/cara_kl/before` reproduces the previous model. Actual output tables, PNGs and identities reside under `outputs/cara_kl_verification/`; CSV and figures use separate `data/` and `figures/` folders. Existing historical outputs are preserved.
