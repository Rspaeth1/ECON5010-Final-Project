> Historical verification of the superseded extended-log implementation. Current CARA/KL equations and results are in [cara_kl_verification.md](cara_kl_verification.md).

# Dynamic specialist implementation and verification

Audit date: 2026-12-10. Specification: **Codex Implementation Specification — Dynamic Specialist Market Making and Exchange Refinements**, sections 0–57 and final delivery requirements. This supersedes the earlier dealer/liquidity descriptions in the historical [refactor verification](verification.md). Mathematical definitions, modeling approximations and research derivations are in [specialist_model.md](specialist_model.md).

The later [mandatory-quoting verification](mandatory_quoting_verification.md) supersedes the original optional-side controls and extends verification to a full matched 43200-interval one-pair comparison. Historical benchmark coverage below describes the original audit; the follow-up contains the completed full-run results and remaining economic problems.

## Preserved work and architecture

All four `src/price_series_generation/` files are byte-identical to the snapshot taken immediately before this implementation. The existing `time_units.jl` numerical conversion remains unchanged; reporting serialization adds effective policy settings without renormalizing DGP coefficients. DGP identity, current user run length **43200**, three factors/two pairs, substep, growth/jump parameters and random latency settings were checked against that snapshot. Historical outputs and reference datasets were not rewritten.

Exchange changes are restricted to the requested taking-limit lifecycle and resting-priority metadata. The executor still routes fixed messages; the matcher handles live admission, matching, pending execution, expiration and conversion; accounting settles/reserves; the book stores/returns neutral data; latency supplies ranks. A source sweep finds no dealer, informed, liquidity, forecast, utility or signal logic in `src/virtual_exchange/`. No copied-account/book trial execution, strategy forecast, paired-fill guarantee, strategy-driven exchange cancellation, or same-tick policy callback was added.

The new dealer files separately own beliefs, numerical control and persistent order management. Shared agent helpers still own generic planning/reconciliation. Runtime observation authorization is in `main/observations.jl`; researcher collection/FIFO attribution is in `main/research_diagnostics.jl`. The simulation composes these components. Runtime **observation seeds and RNG states are withheld from policy-facing dealer parameters**, including explicit seed overrides, so a dealer cannot recover a latent observation by reconstructing its noise. Research diagnostics and future inputs are also prohibited by recursive ownership tests.

## Requirement-by-requirement audit

| Section | Implementation and evidence |
| --- | --- |
| 0, scope | Active finite-horizon dealer, exchange refinements, integration, examples, diagnostics, mathematics, tests and measured benchmarks completed. Arbitrageur remains inactive. |
| 1, exchange boundaries | Neutral frozen-message venue preserved. Existing account/reservation, self-skip, atomicity and randomized invariant tests retained. |
| 2, taking limits | Explicit taking status works with an empty opposite book; ordinary externally crossing limits also take. Bounded residuals stay pending through the tick. GTC/future-DATE conversion follows expiry. TICK/current-DATE expire; IOC never converts. `limit_conversion.jl`, `execution.jl`, `fees.jl`. |
| 3, priority | Original pending arrival and fresh resting priority are separate. Stable IDs/reservations remain. Conversion versus later-arrived same-price passives and activation of opposite pending requests are tested. Public/terminal records expose the correct coordinates. |
| 4, liquidity | Existing arrival/size laws plus configurable buy probability and independent exponential concession. One side-aware, grid-rounded explicitly marketable TICK limit per asset/tick. Tests exercise actual requests, direction endpoints and empirical bounded eligibility. |
| 5, missing midpoint | Liquidity uses its last valid public BBO midpoint; without one it skips even if an indicative mark exists. Dealer opening uses only configured benchmark/noisy own observation. The later mandatory-quoting revision requires every inventory-feasible dealer side. |
| 6, known law | Immutable static demand probabilities, theta and full quantity PMF; no realized flow/RNG. Analytical side probabilities and simulated frequencies checked. |
| 7, noisy signal | Specified variance interpolation, named independent streams, configurable precision/noise/seed. Bootstrap and tick0 share one y. Seed overrides remain runtime-only. |
| 8, cross-asset information | Dealer context has own ladder and paired BBO midpoint scalar; other ladders empty, indicative vectors sanitized, no paired latent/current gap/variance. Actual contexts and cache graphs tested. |
| 9, counterparty beliefs | Bellman probabilities include only the configured liquidity trader. Other actual participants still execute normally. No informed/adverse-selection model or policy added. |
| 10, reduced model | Static analytical structural moments, no realized-path fit or Monte Carlo calibration. Conditional independence/expected gap path documented. |
| 11, moments | Jump first/second moments; factor long-run variance; aggregate drift/variance; kappa, chi, mean gap; both leg drifts/variances/covariances. Equation checks plus independent quadrature of loading integrals. Positive retention explicitly unsupported by the dynamic belief, with true DGP support preserved. |
| 12, filter | Scalar prediction uses the previous drift. Authorized benchmark/P-infinity initial prior, one current assimilation, correct zero noise and stable extreme-scale P-infinity calculation. Causal update/noise independence tests. |
| 13, gap | Both signed public-proxy equations, last valid authorized paired midpoint, equilibrium fallback. Both error decompositions documented; public feedback is a hypothesis/limitation. |
| 14, mean path | Drift uses mu + c*a*d*phi^j. Previous conditional drift predicts the next observation. Direct outcome tests and mathematical audit check signs and deterministic decay. |
| 15, variance | Full covariance/loading expression retained; stable small-kappa integrals checked against numerical quadrature. Nonnegative analytical process variance is distinct from posterior P. |
| 16, scenarios | Exact prescribed five nodes/weights and four moments; configurable alternative normal quadrature. Monetary prices evolve exponentially. |
| 17, root uncertainty | Each fixed action averaged over hidden current-S scenarios before maximization; perfect-current-information upper bound tested. Future observed hypothetical price approximation documented. |
| 18, causal tables | Continuations use current static moments and deterministic d decay only. Actual future-runtime-price perturbation leaves cutoff plans/beliefs unchanged. |
| 19, active policy | Dynamic DP selected by default. Legacy AS isolated and explicitly selected; changing even otherwise-invalid unused AS parameters leaves dynamic decisions unchanged. No AS fallback. |
| 20, capital | Fixed coefficient × effective physical L × configured S0. Unlimited cash margin unchanged. Historical cash/P&L independence tested; invalid unrepresentable KD fails. |
| 21, utility | Exact globally increasing concave C1 tangent extension, including negative wealth. Join/derivative/concavity tests. No loss clipping. |
| 22, horizon | Integer H default10, discount1, shared with survival/cancellation. No agent or DGP time rescaling introduced. |
| 23, state | Exact q ticks plus w, monetary S, deterministic d and stage. No order configurations, other inventories, historical cash, order ages or cancellation control in Bellman state. |
| 24, actions | The later mandatory-quoting revision supersedes optional no-side controls: desired10 physical units per feasible side, exact inventory cap/full size law, positive grid prices and noncrossed own pair. Entire interval can shift. Root intended passivity checked on frozen external prices; live exchange remains unrestricted. |
| 25, money | Exact fill cash gains and post-fill inventory price gains, physical quantity ticks and maker fee. Independently enumerated direct cash/marked-inventory outcomes agree. |
| 26, fills | Mutually exclusive directional demand with the entire volume distribution; only identical capped outcomes aggregated. No use of expected size in place of that distribution. |
| 27, terminal | V0=extended utility directly; no terminal liquidation/penalty. One-step terminal integration exact. |
| 28, post-decision | Price expectation computed before action integration; agrees with unfactorized direct enumeration in controlled tests. |
| 29, bid margin | Specified probability times full-volume increment relative to no fill, including fees/exposure. H1 joint enumeration covers all candidate bids. |
| 30, ask margin | Symmetric exact monetary ask increment with correct sign. H1 joint enumeration covers all candidate asks. |
| 31, factorization | Side arrays integrated once, then independent maxima or feasible pair selection. Revised maxima start at −∞ for required sides; negative/zero values still select prices. Joint/factorized action values agree. |
| 32, midpoint | Root observed public midpoint fixed across all alternatives; continuation M≈hypothetical S. Opening/last-observed fallback explicitly documented. |
| 33, common action | Root averages C/B/A over current posterior scenarios before selecting the pair. No scenario-dependent initial quote. |
| 34, algorithm | Finite backward induction/interpolation only. Active path has no recursive allocation tree, RL, infinite-horizon iteration, one-period substitute or frozen-inventory approximation. |
| 35, grids | Configurable wealth31, price21, quote9, innovation5 defaults; exact q, full volume distribution, gap5 default. Numerical sensitivity reported below. |
| 36, boundaries | Scenario-supported nested domains, explicit root expansions, direct terminal utility, errors outside domains, endpoint ULP tolerance only. Quote endpoints expand up to three doublings and remain flagged if unresolved. No silent clipping of price/wealth. |
| 37, reachability | Local q0±j*fmax clipped at L; reusable small root blocks. Stage tables do not blindly solve all401 inventories. Tested table inventory support and small exhaustive problem. |
| 38, reductions | Reachability, side factorization and post-decision integration all implemented. Contiguous arrays, precomputed capped distributions/price transition brackets; no dense state-action-transition tensor. |
| 39, reusable values | Bounded FIFO per-dealer families plus weak shared registry. Full economic/numerical/version/domain key. Local deterministic-d reference path, compatible reuse and incompatible-capital invalidation tested; H10 comparison below. No realized future observation sequence. |
| 40, retention motivation | Economically better old prices can persist, with added fill-probability eligibility rather than arbitrary age cancellation. |
| 41, single-period F | Public better-price/earlier-equal queue volume, full P(QL>A), correct direction probability and log distance. Own orders explicitly requested where needed; planned removals/reductions recognized. |
| 42, cumulative F | Weighted-shift survival recursion, deterministic stage means, correct opposite distance signs, no dense matrix powers. H0/constant-distance/bounds/monotone-H and direct two-step comparisons tested. |
| 43, cancellations | Default .01 threshold applied to old and replacement orders, with adaptive price searches and a recorded compulsory-quote fallback under the later revision. Favorable eligible quantities/priority retained, deficits topped up, commitments released. An identical unavoidable-conflict GTC may retain priority instead of cancel/recreate. Reasons/actions/conflicts exported. |
| 44, composition | Persistent reconciliation separate from the Bellman state; documented approximation with no joint full-order optimality claim. All cancellations frozen before execution. |
| 45, configuration | Baseline defaults, full resolved serialization and per-asset overrides. The small one-pair example retains its explicit H4 override; the baseline uses H10. kL/theta, cointegration kappa, risk-capital coefficient and legacy AS k distinguished. Existing baseline random mode preserved. Retention example explicit legacy benchmark. |
| 46, prices | True reference, noisy log signal, filtered median/P, estimated gap, indicative mark and executable BBO separated. None of the researcher truth exports feed policies. |
| 47, diagnostics | Sampled dealer decisions/old-order F/actions/reasons, chosen sides/margins/utility, sizes, boundaries, cache counters and optimization/reconciliation timings. No giant per-action default export. |
| 48, informed attribution | Research-only event/target/submission/status/rank records and actual physical-quantity FIFO entry/exit fee decomposition, partial lots/reversals/open marks. Sums reconcile to terminal marked P&L. |
| 49, event scenarios | Both signed isolated real DGP events under fixed/random latency; depth/earlier competitor/skewed entry/exit books/fees/partial exits/DATE conversion-expiry fixtures. Existing informed decision rule unchanged. |
| 50, tests | Full regression plus the new conversion, dealer mathematics, liquidity, privacy, persistence and event suites. Current result recorded below. |
| 51, measured cost | Four H10 dealers, two seeds,121/1001 decisions, initialization/allocations/cache memory and phase measurements; local and refined numerical solves; export/reporting/plot timings. No claim that a43200-tick run was completed. |
| 52, research doc | Self-contained [specialist_model.md](specialist_model.md), current README/agents/exchange/runtime/model docs, this audit and reproducible benchmark scripts. |
| 53, AS connection | Simplified holding indifference ratio, r(0), slope −Var(SH)/KD and effective gamma, with current-uncertainty covariance and full-policy caveats. |
| 54, retain DP | Future contingent inventory/trades remain a control problem under Gaussian approximation; one-period/fixed-inventory replacements rejected. |
| 55, risk/discount | Monetary Arrow–Pratt expression, tangent-branch distinction, fixed capital versus temporal discount1, rolling reset versus precommitted total-wealth optimality. |
| 56, Sharpe | Positive-mean terminal-P&L R/(1−R), auxiliary a>=0 identity/optimizer, sup formulation and local log/quadratic relationship derived. Reported tick Sharpe explicitly different. Active objective remains exact extended log. |
| 57, limitations | Negative-mean squaring, lack of guaranteed positive profits, scale invariance, zero/degenerate variance, Bernoulli gain cancellation, total-variance time inconsistency and precommitment limitations documented. No arbitrageur optimizer added. |

## Automated checks and exports

Run `julia --project=. test/runtests.jl`. The final acceptance run passed **107,843 assertions in 53.0 seconds**, with no failures or skipped tests. Its transcript is `.cache/dynamic_specialist/acceptance_tests.log`. The latest checks also ensure configured observation seeds are absent from actual dealer objects, and recursively reject runtime/noise/flow/research objects in policy state.

Earlier validation caught and corrected obsolete price-inelastic-flow fixture assumptions, a test requesting an unprepared next-tick observation, and a recursive test walker inspecting uninitialized dictionary capacity. The final walker inspects live dictionary entries. A measured optimization that introduced boxed temporary arithmetic was corrected before delivery; the retained implementation has concrete Float64 transition arrays. These were intermediate development/test issues, not accepted skipped cases.

The nine-close forced-event full export passed in a newly created `.cache/dynamic_specialist/export_verified/` tree: all **eight PNGs**, CSV subfolder, root TOMLs/summary/environment, policy diagnostics and resolved-config replay. It produced18 fills,8 informed submissions and4 FIFO rows; fee-inclusive informed marked P&L reconciled to **−57.3363**. That loss is a valid outcome and was not tuned away. Plotted missing executable sides remain gaps. Price/performance images were inspected, and the earlier requested performance figures remain intact.

On that small export, cold initial tables+figures took14.81s (including plotting compilation); pure metric/FIFO computation .035s, warm CSV writing .069s and warm generation of all eight figures .386s. These are short-output timings, not estimates of large CSV/plot cost.

## Numerical accuracy and limitations actually observed

An independent one-step enumerator computes cash plus marked post-fill inventory for every joint action, volume outcome, future return and hidden current-price scenario. It agrees with the factorized implementation to approximately2e−14. The initial action is common across hidden prices; its optimum does not exceed the separate-action perfect-information bound.

A tiny two-step problem enumerates future contingent quote decisions, with three return nodes and three quote candidates. Maximum action-value errors versus exhaustive enumeration were:

| Wealth × price nodes | Maximum absolute expected-utility error |
| --- | ---: |
| 31 ×21 | 2.918742e−4 |
| 61 ×41 | 9.306824e−5 |
| 121 ×81 | 2.613790e−5 |

The cached family and local path agree at the aligned zero-gap test state on the same grids. Cache incompatibility and explicit domain excursions are tested. This validates the controlled reductions, not global accuracy over every economic state.

The separate `scripts/check_specialist_numerics.jl` uses the actual H10 baseline analytical model at hypothetical q10, median S100, public M100, deviation .005 and P3.385064e−6:

| Wealth/price/quote/gap nodes | Bid | Ask | Expected utility | Measured solve seconds | Retained cache bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| 31/21/9/5 |99.25|100.01|−.0004400180|.824|445432|
| 61/41/17/9 |99.64|100.01|−.0003898891|9.616|3064408|
| 91/61/25/13 |99.72|100.01|−.0003711724|42.199|9817784|
| Local deterministic-d reference,31/21/9 |99.25|100.01|−.0005150225|.107|176 (table not retained)|

None selected a candidate-grid endpoint. The local and reusable starting grids chose the same action in this state, but their value levels differed by7.50e−5 and ask margins by7.79e−7. Refining the numerical controls moved the bid materially. **The requested starting resolutions are not converged.** Broader quote/gap/wealth/price refinement and calibration are required before economic interpretation; no optimality/precision claim is inferred from passing mechanical tests. The one-step root evaluates terminal utility directly; larger-horizon tables interpolate.

## Measured performance

Julia1.12.7, CPU target `znver3`,12 available CPU threads, **one Julia thread**. Both runs used the user's current DGP scale/substep, four dealers, H10, full uniform1–3 liquidity-size distribution, current .001 tolerance and unchanged random latency. Initialization includes compilation; total allocated bytes measure allocation traffic, not retained or peak memory.

| Configuration |121 decisions, seed5010|1001 decisions, seed5011|
| --- | ---: | ---: |
| DGP generation seconds |.219|.168|
| Dynamic initialization seconds |7.544|5.259|
| Dynamic simulation seconds |13.782|43.268|
| Median tick seconds |.0130|.0163|
| 95th percentile tick seconds |.764|.0233|
| Planning seconds |12.895|35.784|
| Exchange seconds |.0249|.0319|
| Closing indication/collection seconds |.772|7.368|
| Simulation allocated bytes |985826567|5417584867|
| Cache bytes |7558672|16448424|
| Cache hits/misses |955/17|7975/37|
| Actual fills |0|0|
| Explicit legacy AS simulation seconds |.0210|.1206|

The121-decision run separately measured **10.782s dealer root optimization**, **.505s order reconciliation**,8,209,669 bytes reachable from the retained runtime, and700,297,216 bytes process peak resident memory (including compilation). The1001-decision run preceded the timing-only diagnostic split; its broader phase measurements remain comparable. The legacy comparison uses the same new information/flow/exchange conventions with the old quoting formula explicitly selected; this is not a historical identical-fill benchmark.

Profiling found repeated full-size-law generator allocation inside each survival-grid cell. The retained code calculates the tail probability once per survival solve. It also precomputes scenario monetary carries and price/gap interpolation coordinates outside the inventory/wealth loops. In the same121-decision harness, the initial dynamic implementation took26.10s and allocated5.270GB; an optimized measurement took15.62s/.986GB, and the later instrumented run13.78s/.986GB. These are actual measurements on these cases, not universal speedups.

The main cost is dealer numerical planning/table misses, followed by closing policy indications. Exchange routing/settlement is small in these **zero-fill** benchmark paths; this does not establish filled-market throughput. The forced-event export and controlled integration tests exercise fills/fees independently. The narrow concession law, endogenous public anchors and retained favorable quotes can generate sparse or absent flow; no spread/latency/economic parameter was altered to force profits or trades.

At this original audit the43200-tick baseline was **not run**. The later mandatory-quoting follow-up completes matched full one-pair runs. The original linear extrapolations from the two short cases were roughly82 minutes and31 minutes respectively, plus initialization/DGP/export. Their difference demonstrates changing cache locality; neither was a guaranteed duration. Inventory changes, larger price/gap domains, informative events, cache eviction and refinement can materially change cost. Reproduction of the original short probes:

```powershell
julia --project=. scripts/benchmark_specialist.jl 120 5010
julia --project=. scripts/benchmark_specialist.jl 1000 5011
julia --project=. scripts/check_specialist_numerics.jl
```

## Departures, unsupported branches and outstanding research

No unrequested trading strategy, fee rule, latency preference, guaranteed paired fill, altered DGP, forced profitability, full-state POMDP or AS fallback was introduced. Explicit numerical implementation choices permitted by the specification are the documented benchmark/P-infinity initial prior, illustrative noise values, cubic candidate spacing, asinh wealth/distance grids, bounded inventory blocks/FIFO families, deterministic tie rules and at most three quote-range doublings. They are exposed or documented, not calibrated claims.

Dynamic positive-retention beliefs fail explicitly; true retained-intercept generation remains available with the explicit legacy benchmark. Funded execution and arbitrageur control remain outside scope. The later mandatory-quoting audit supplies full43200-tick validation on the user's updated one-pair baseline. Broad convergence, queue-dynamics realism, empirical calibration and global full-exchange optimality remain unverified. These limitations are separate from the implemented requested mechanics and completed regression checks.
