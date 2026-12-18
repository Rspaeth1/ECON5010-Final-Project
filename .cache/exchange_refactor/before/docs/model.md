# Reference DGP and exchange integration

The active model is a project-specific jump-aware GARCH–Itô extension. It uses squared cumulative continuous innovations, squared individual market-jump marks, and a separate squared Brownian variance driver. This equation distinguishes the implemented extension from the published Kim–Wang and realized GARCH–Itô models.

## Clock and numerical scheme

`run.periods = T` gives observations and agent decision times `0, 1, ..., T`. One tick equals one model-time unit. Julia column `time_index(t) = t + 1` stores public time `t`. The initial dealer ladder is submitted at time zero before that time's ranked turns. Agents act only at public ticks.

`fundamentals.max_substep` limits the numerical interval in tick units. The grid uses `max(1, ceil(1 / max_substep))` equal subdivisions per tick, with every market event inserted at its exact time. It depends on market settings and events independently of the pairs. Each pair must satisfy `kappa * grid_step <= 0.1` for the actual regular-grid spacing before events further split it. Invalid configurations report the required smaller step and leave that choice to the caller.

The integrator uses explicit Euler for continuous factor returns and asset logs. A step reads the same left-endpoint variance and pair gaps, generates factor returns, constructs one common market increment, and applies it to both legs of every pair. It then updates cumulative drivers and reconstructs variance algebraically. It processes all events at the endpoint in time/ID order before recording a public boundary. There are no zero-duration diffusion steps. Events in `(n, n+1]`, including an event exactly at `n+1`, belong to the ending tick.

## Configurable source and reporting horizons

`[time]` declares `parameter_horizon_ticks = H_p`, independent `reporting_horizon_ticks = H_r`, and optional `tick_duration_seconds`. The active configs use tick duration `60.0` and both horizons `525600.0`. Changing only H_r to `1440.0` displays daily rates with the annual-input experiment unchanged. Horizons and supplied tick duration must be positive finite real numbers excluding booleans; fractional horizons are allowed. Unknown time keys and unrepresentable conversions, including nonzero-to-zero underflow, are rejected. Without a time table, both horizons are one and physical duration is unspecified. A missing reporting horizon inherits the effective input horizon; a missing input horizon defaults to one.

`src/main/time_units.jl` holds the central dimensional field map. `load_config(file)` and `load_config(settings::AbstractDict)` share one pure normalization boundary before constructing the per-tick runtime:

| Source TOML field | Per-tick runtime value |
| --- | --- |
| `fundamentals.log_growth` | source / H_p |
| `fundamentals.jump_rate` | source / H_p |
| `fundamentals.factors[*].drift` | source / H_p |
| `fundamentals.factors[*].omega` | source / H_p |
| `fundamentals.factors[*].zeta` | source / H_p |
| Explicit `fundamentals.factors[*].initial_variance` | source / H_p |
| `pairs[*].correction_1`, `correction_2` | source / H_p |
| `pairs[*].residual_sigma_1`, `residual_sigma_2` | source / sqrt(H_p) |

Everything else stays numerically unchanged: alpha/beta/eta, factor weights, pair loadings/hedge ratios, jump scale/magnitude mean/sign probability, prices/gaps/targets, retention probability per event, substeps, periods, event timestamps, agent/exchange/funding/book/latency settings. In particular, `dealer.sigma` remains currency-price standard deviation per square root tick. Dealer horizon and informed lookahead remain tick counts; liquidity probability remains per tick. Direct `VarianceChannel`, `FactorSpec`, `FundamentalSpec`, `PairSpec`, and compatible `RunConfig` constructors take resolved per-tick inputs. No downstream conversion occurs, and researcher unit metadata is not added to agent configuration views.

The unchanged anchored equation below uses tick time. To express it in horizon-time notation, let H = H_p, V = H*v, Omega = H*omega, Xi = H*zeta, h = 1/H, and B_H = B/sqrt(H). At fraction u of the public tick, the same equation is

```math
V_(n+u) = (1-u)V_n + u(Omega + beta V_n)
          + alpha C_u^2/h + eta Q_u/h + Xi B_H,u^2/h.
```

Alpha, beta, and eta therefore remain unchanged under normalized per-public-interval feedback. Omega and Xi are scales of the existing one-tick recursion expressed in horizon variance units, not coefficients for a new once-per-horizon GARCH recursion. Runtime C, B, Q, Brownian increments, and individual jump marks are unchanged. There is no drift correction, jump compensation, volatility calibration, cap, half-life conversion, calendar, or new integration law in this adapter.

For omitted v0, loading first normalizes jump intensity, derives `j2_tick = lambda_tick*jump_scale^2*(magnitude_mean+magnitude_mean^2)`, normalizes omega/zeta, and evaluates `(omega_tick + eta*j2_tick + zeta_tick)/(1-alpha-beta)`. Explicit v0 is divided by H_p exactly once. The equivalent source variance benchmark is `(Omega + eta*H*j2_tick + Xi)/(1-alpha-beta)`; it too must be divided by H before runtime use.

`rebase_settings(settings, new_H)` deep-copies source settings, multiplies linear fields by `new_H/old_H` and residual sigmas by `sqrt(new_H/old_H)`, and updates only the input horizon. It preserves omitted v0, physical tick duration, and the effective reporting horizon, materializing an implicit old reporting horizon before changing H_p. It writes no file. For example:

```julia
settings = TOML.parsefile("configs/baseline.toml")
daily_inputs = rebase_settings(settings, 1440.0)
daily_inputs["time"]["reporting_horizon_ticks"] = 1440.0  # Optional, independent display choice
config = load_config(daily_inputs)
```

Changing H_p alone while holding dimensional numbers fixed deliberately changes the DGP. The three active examples were migrated programmatically from their actual Float64 source values, serialized with round-trip precision: old growth `0.0001` becomes `52.56`, intensity `0.07` becomes `36792.0`, omega `4e-7` becomes approximately `0.21024`, zeta `1e-7` becomes approximately `0.05256`, correction `0.04` becomes `21024.0`, and residual sigma `0.0015` becomes approximately `1.0874741376235115`. These large horizon-unit inputs preserve the prior scale; they are not realistic annual calibration targets. Round-trip arithmetic can differ by a few ulps; it does not guarantee identical trading decisions for every seed arbitrarily close to a threshold.

Physical time does not enter integration. Elapsed ticks are T; seconds, when known, are `T*tick_duration_seconds`. Input/reporting physical horizons are their tick counts times tick duration. Actual regular spacing is `1/subdivisions_per_tick(max_substep)`, not necessarily the requested maximum; events may split it further. The baseline's `0.016667` request resolves to `1/60` tick = one second. An annual physical input has H_p `525600` at 60-second ticks or `31536000` at one-second ticks. In general H_p equals input-horizon seconds divided by tick seconds. Changing physical tick duration alone changes labels only, but no invariance of physical-time dynamics across different public intervals is promised: variance resets, alpha/beta/eta, decisions, arrival probabilities, dealer horizons, and lookaheads remain per public tick.

`src/main/reporting_units.jl` derives displays without Plots. For R = H_r, instantaneous factor, market, asset, spread, jump, and total log-variance rates multiply by R; diffusion standard deviations multiply by sqrt(R). Each of the four variance decomposition terms uses the same R. Derived price-level diffusion variance is currency squared per horizon and stays distinct from log variance and dealer sigma. CSVs keep every original column's units and append `_per_horizon` columns, including optional substep exports. All levels, spreads, targets, gaps, cumulative factor levels, C, B, Q, marks, timestamps, fills, fees, accounts, numerical tick IV, and conditional next-tick IV remain unchanged. IV comparisons still align the realized interval ending at n+1 with the forecast formed at n. Rate labels include the numeric horizon and physical duration if known, for example `Log variance per 1440 ticks (1 day)`. These instantaneous rate displays are not future integrated-variance forecasts. Existing extrema-preserving plot sampling is unchanged.

Both export pipelines save original source settings as `config.toml`, actual coefficients including inferred v0 as `resolved_config.toml` with H_p explicitly one, and provenance/convention plus actual mesh and physical durations as `unit_metadata.toml`. Ordinary runs retain the exact submitted source text and environment snapshots. Sensitivity cases use the same plot-free serialization helper. Raw dimensional sweep axes must match the source horizon: `[10512.0,31536.0]` for pair correction under H_p=525600 means `[0.02,0.06]` per tick. Rebase axes when rebasing inputs; reporting-only changes need no conversion. Historical outputs and archived snapshots retain their original metadata and units.

## Market and primitive factors

For market log price `L = log(P_market)` and fixed factor weights `F_k`,

```math
dZ_k = mu_k dt + sqrt(v_k) dW^r_k
\qquad
dL = g_M dt + sum_k F_k dZ_k + dJ_M.
```

`log_growth` and factor `drift` are constant log-return rates per tick. The previous implementation supplied no conditional-mean predictor. Factor levels accumulate their own continuous increments. A market jump enters `L` once and affects factor variance through squared-jump feedback. All primitive return Brownian drivers, primitive variance Brownian drivers, and asset residual Brownian drivers are independent. Shared jump feedback creates dependence among variance states.

## Anchored variance extension

At public boundary `n`, each channel takes anchor `v_n` and resets `C`, `B`, and `Q` to zero. Throughout that tick,

```math
C_u = integral_n^(n+u) sqrt(v_s-) dW^r_s
\qquad B_u = W^v_(n+u) - W^v_n
\qquad Q_u = sum_(n < tau_j <= n+u) Y_j^2

v_(n+u) = (1-u)v_n + u(omega + beta v_n)
            + alpha C_u^2 + eta Q_u + zeta B_u^2.
```

The return innovation used in `C` excludes predictable drift. Both `C^2` and `B^2` square cumulative signed increments. They are distinct from numerical integrated variance and sums of squared substep increments. Variance uses the algebraic nonnegative expression with positive `omega` and initial variance, nonnegative `alpha`, `beta`, `eta`, and `zeta`, and `alpha + beta < 1`. There is no variance clipping or separate variance-SDE Euler step.

At a jump the variance change is `eta * Y^2`. At a public endpoint the variance is `omega + beta*v_n + alpha*C_1^2 + eta*Q_1 + zeta*B_1^2`. That variance becomes the next anchor. The extra Brownian term contributes its Itô mean correction `zeta` per tick.

When `initial_variance` is omitted, initialization uses

```math
v_bar = (omega + eta*j_2 + zeta) / (1-alpha-beta).
```

This deterministic finite-mean benchmark is distinct from a stationary draw. The examples use no warm-up.

For natural DGP history through `n`, excluding stored future drivers and insider signals,

```math
A = expm1(alpha)/alpha
D = (expm1(alpha)-alpha)/alpha^2
c = A + (beta-1)D
H_n = c*v_n + D*(omega + eta*j_2 + zeta).
```

At zero `alpha`, `A = 1` and `D = 1/2`. The implementation uses a series for small `alpha` to avoid cancellation. `H_n` is the continuous model's conditional next-tick integrated diffusion variance. Its recursion is

```math
H_(n+1) = A*omega + (1-beta)*D*(eta*j_2+zeta) + beta*H_n
          + alpha*c*C_1^2 + eta*c*Q_1 + zeta*c*B_1^2.
```

The numerical integral sums pre-step variance times interval length. Exact endpoint bookkeeping describes the numerical scheme. Continuous-model moments remain convergence benchmarks, and standardized full-tick returns need not be iid Gaussian.

## Shared signed compound-Poisson events

An arrival has intensity `jump_rate` per tick. Each independent event draws a Bernoulli sign with `jump_up_probability` and plain Poisson magnitude with `jump_magnitude_mean`. Its log mark is `Y = jump_scale * sign * magnitude`. Zero magnitudes are retained in the event records. Signs can have asymmetric probabilities and the jumps are left uncompensated.

The jump variance rate is derived from this law,

```math
j_2 = lambda * delta^2 * (nu + nu^2).
```

`Q` sums squared individual marks. Opposite jumps can cancel in net market return while both increase `Q`. One shared event schedule supplies identical event times and marks to all pairs. Metadata and pre/post event states are persisted for replay and event studies.

## Asset logs, spreads and retention

Pair `p` has independent configured hedge ratio `h`, market exposures `ell_1, ell_2`, and nonnegative correction coefficients `k_1, k_2` with `kappa = k_1 + h*k_2 > 0`.

```math
s = x_1 - h*x_2
\qquad e = s-m

dx_1 = ell_1*dL - k_1*e*dt + sigma_I1*dW_I1
dx_2 = ell_2*dL + k_2*e*dt + sigma_I2*dW_I2.
```

The existing residual model was constant, so `residual_model = "constant"` uses configured nonnegative residual diffusion scales. The old extra pair random walk, independent spread Brownian shock, idiosyncratic jumps, and independent spread-jump response are replaced by these equations. Spreads and gaps are derived from the asset logs and target at every point.

`loading_1` and `loading_2` are the two assets' scalar coefficients on the aggregate market increment `dL`. An asset's effective coefficient on primitive factor `k` is `loading_i * F_k`. The two loading keys identify assets within a pair. Factor weights are separately configured in `fundamentals.factors`.

`chi = ell_1 - h*ell_2` is the immediate common-market exposure of the spread. The hedge ratio is supplied independently. With nonzero expected market log-return rate `a_M = g_M + sum(F_k*mu_k) + lambda*delta*(2*p_up-1)*nu`, fixed-equilibrium first-moment balance is `E[e] = chi*a_M/kappa` when the required moments exist. Thus the error-correction target need not equal the stationary statistical center under mean forcing.

Initialization computes `m_0 = log(P1_0) - h*log(P2_0) - initial_gap`. The default gap is zero. Redundant `initial_target` values must agree with this identity.

Each pair/event draws an independent Bernoulli retention mark `R`. At a market event,

```math
Delta x_1 = ell_1*Y
Delta x_2 = ell_2*Y
Delta s = chi*Y
Delta m = R*chi*Y
Delta e = (1-R)*chi*Y.
```

A retained change adds permanently to the existing target and produces no second asset-price jump. Retention has no effect on the event's variance feedback. The baseline probability is zero. With retention enabled, the pair has local/piecewise cointegration around accumulating equilibrium shifts. Its unadjusted full-sample spread is not globally stationary.

## Variance units and policy interfaces

`market_diffusion_variance = sum(F_k^2*v_k)` is an instantaneous log-variance rate. Adding `jump_variance_rate` gives the instantaneous total market log-return variance rate. Numerical realized tick IV and analytic conditional next-tick IV have distinct output columns. For fixed weights the market's conditional diffusion IV is `sum(F_k^2*H_k)`.

Asset and spread instantaneous diffusion log-variance rates are

```math
V_xi = ell_i^2 * V_market_diff + sigma_Ii^2
V_s = chi^2 * V_market_diff + sigma_I1^2 + h^2*sigma_I2^2.
```

An asset's direct jump contribution to instantaneous total log-return variance is `ell_i^2*j_2`. Its instantaneous price-level diffusion variance is `P_i^2*V_xi`. That conversion is distinct from exact finite-horizon price variance and from converting an additive log jump into a price change.

The existing dealer approximation retains its configured `dealer.sigma`, a currency-price standard deviation per square root tick. It is an independent quote-risk assumption and receives no latent DGP variance. A specialist receives only its current own-asset reference midpoint. Reference logs are exponentiated to positive currency prices before entering this interface.

The informed signal provides the first nonzero market event in `(t, t+lookahead]`, its exact event time and signed log mark, and the first public tick when an exit can be attempted. A known log mark becomes an own-asset price effect through `current_reference * expm1(ell_i*Y)`. The signal contains no future Brownian return or variance innovations. Its strategy compares projected entry and exit cash after the venue's actual rounded execution fees, including any passive fills implied by its forecast of dealer repricing.

`AgentContext` contains owner-filtered books, the existing exchange, authorized information, and strategy-specific settings. It has no latent reference-path or primitive-draw field. Its configuration view omits initial latent means, gaps, and factor-variance settings. Arbitrageur information remains empty beyond its existing book observations and configured hedge ratios. Researcher diagnostics are stored separately in `ReferencePath`. Its full numerical trace is optional and is never an input to simulation or strategies.

Custom policy callbacks formerly annotated with `TradingContext` now accept `AgentContext`. The researcher-facing `load_config`, `draw_primitives`, `reference_path`, and `simulate` sequence is preserved. Direct `PairSpec`, variance, and primitive-path constructors follow the revised model definitions. Old discrete-model configuration fields are replaced explicitly by the example configurations.

Venue fees are configured in `[exchange]`: `maker_fee_rate = 0.0005` and `taker_fee_rate = 0.001` by default. For each fill, the fee is `floor_to_price_tick(abs(price) * quantity * rate)`, separately for its maker and taker. Liquidity role follows the execution: an incoming limit is a taker when it crosses, and its later resting remainder is a maker. Fees do not depend on agent identity. Books store gross prices; shared agent order helpers forecast fee-inclusive cash without invoking the matcher or mutating exchange state. Dealer net quote targets are converted into gross limits that cover the expected execution role. Funded passive orders reserve the remaining order's rounded fee and release reservations consistently as partial fills occur.

## RNG isolation and refinement

Each primitive draw call obtains one UInt64 root from the supplied RNG. FNV-1a-64 over UTF-8 stream names, initialized by XOR with that root, seeds separate Xoshiro streams. Names distinguish market arrivals/marks, each factor's return/variance driver, each pair's retention marks, each asset residual driver, and liquidity/latency draws. Stable configured factor/pair IDs determine names. Array positions do not determine stream names.

Adding valid pairs, changing retention probabilities, and changing agent behavior leave market events and primitive market/variance paths fixed. Existing pair residual paths also stay fixed when unrelated pairs are added. Configurations, actual primitive root, model identity, Julia/Plots versions, and environment manifests are recorded with output.

`coarsen_primitives(fine, coarse_config)` sums fine Brownian increments on a nested shared mesh and retains the same events. This supplies coupled refinement comparisons. Calling the generator with the same seed and a different mesh independently does not supply a coupled Brownian path. Non-nested coarsening is rejected, requiring a common fine grid or Brownian-bridge construction by the caller.

The explicit scheme has finite-mesh bias. The Poisson magnitude sampler uses exact exponential waiting times and its cost grows with the magnitude mean. No Gaussian approximation to Poisson magnitudes is used.

## Examples and validation

`configs/baseline.toml` is the editable research run; its current settings specify two pairs, three primitive factors, and 480 ticks. `configs/single_pair.toml` supplies a small one-pair example. Both use retention probability zero, positive jump intensity, positive `eta`, and positive `zeta`. `configs/retention.toml` sets retention probability one for a clearly labeled event-study run. The two small examples use seed 5010 and a 240-tick horizon, and example validation checks for actual nonzero and retained nonzero events.

The resolved per-tick factor defaults in the small examples are `(alpha, beta) = (0.05, 0.90)`, `omega = 4e-7` and `2e-7`, `eta = 0.01` and `0.005`, and `zeta = 0.25*omega`. Their TOML dimensional values now use the declared 525600-tick horizon. These log-variance simulation choices were introduced with the DGP; the horizon migration preserves them without calibration. Previous currency-level discrete GARCH coefficients are not migrated into this equation. Resolved market jumps use intensity 0.07 per tick, magnitude mean 2, scale 0.01, and up probability 0.5. The small examples use a maximum substep of 0.05 tick; choose the research run's substep in its configuration.

```powershell
julia final_project.jl
julia final_project.jl configs/single_pair.toml outputs/garch_ito_single_pair
julia final_project.jl configs/retention.toml outputs/garch_ito_retention
julia --project=. test/runtests.jl
```

Outputs distinguish market/reference paths, quotes, fills, and strategy accounts. Each run stores CSVs in `data/` and PNGs in `figures/`; its configuration, environment TOMLs, and `summary.txt` stay in the run's parent folder. CSVs contain shared events, retention records, factor variance/IV, and pair log spreads/targets/gaps. Normal generation advances rolling substep states and saves public-tick observations without allocating a full history; `path.trace` is `nothing`. Set `output.write_substep_csv = true` to retain and export the full numerical mesh and its variance contributions, or explicitly pass `retain_trace = true` to `reference_path` for an audit. These diagnostics are not simulation inputs. Figures show market/asset paths, factors and IV, spreads/targets/gaps, event markers, and the first factor's baseline, alpha-C-squared, eta-Q, and zeta-B-squared contributions. The contributions use public-tick values unless a full trace was requested. The default `output.plot_max_points = 5000` reduces only plotted line points, preserving bin extrema and missing-data boundaries. Zero plots every available point.

Focused tests force signs, cancellation, zero marks, simultaneous events and boundary events. They verify variance positivity and endpoint identities, reversing variance-Brownian increments, retention identities, deterministic correction convergence, shared market transmission, Monte Carlo conditional-IV moments, coupled mesh refinement, stream isolation and runtime information boundaries. Exchange/accounting/latency regression tests continue through their ordinary entry points.

The extension's equation is specified by the project instructions. Published context is provided by Kim and Wang (2016), Song et al. (2021), and the author package documentation. [Kim and Wang](https://doi.org/10.1016/j.jeconom.2016.05.003), [Song et al.](https://doi.org/10.1016/j.jeconom.2020.07.007), [GARCHIto documentation](https://cran.rstudio.com/web/packages/GARCHIto/vignettes/GARCHIto.html)


## Equation audit against the supplied specification

The audit compares each defining expression and update rule with `Codex_DGP_GARCH_Ito_Instructions.md`. The independent substep tests evaluate the right-hand sides directly from stored left states and primitive increments, including nonzero drifts, off-grid events, simultaneous events, retention, and a boundary event.

| Specification | Implementation and check |
| --- | --- |
| 4.1, `dZ_k = mu_k dt + sqrt(v_k) dW^r_k` | `reference_path` advances each factor from its own left variance and return Brownian increment. The continuous accumulator excludes the drift. |
| 4.1, `dL = g_M dt + sum F_k dZ_k + dJ_M` | The market sums weighted increments and adds each shared event mark once. Primitive factor levels receive continuous increments only. |
| 4.2, independent primitive return/variance and asset Brownian drivers | Separately named streams feed the joint recursion. Conditional on the common mesh, each increment has variance equal to its interval length. |
| 4.3, definitions of `C`, `B`, and `Q` | The audit checks cumulative continuous innovation, cumulative variance Brownian increments, and the sum of individual squared marks after every interval. |
| 4.3, full anchored variance formula | `channel_variance` uses the stated interpolation plus `alpha*C^2 + eta*Q + zeta*B^2`. Direct substep checks use the document's expression independently of this helper. |
| 4.3, explanatory variance SDE | The algebraic representation is implemented as instructed. Its Itô correction is reflected in the `zeta` term in mean-variance and conditional-IV expressions. |
| 4.3, `Delta v_k = eta_k Y^2` | Event snapshots check this change for each sign, zero marks, multiple factors and simultaneous events. |
| 4.3, endpoint variance and reset | Direct endpoint checks verify the recurrence. The next interval retains endpoint variance and resets the within-tick accumulators at the next integer left boundary. |
| 4.4, `V_market_diff = sum F_k^2 v_k` | The reported mixture uses squared weights and primitive diffusion variance rates. |
| 4.4, `j_2 = lambda*delta^2*(nu+nu^2)` | `jump_variance_rate` is derived from the specified law. The total market log-variance rate is separately exported as diffusion plus this jump rate. |
| 4.4, finite-mean initial variance | Omitted initial variance uses the specified deterministic benchmark. Explicit positive initial variance is supported. No warm-up is performed. |
| 4.5, `A`, `D`, `c`, `H_n` | Independent 256-bit calculations check the small-alpha implementation against the stated expressions. Monte Carlo checks the one-tick integrated-variance moment under natural DGP information. |
| 4.5, recursion for `H_(n+1)` | A direct check evaluates every term against the next `H` computed from the endpoint state. |
| 5, event arrivals and independent Bernoulli/Poisson marks | Exponential waiting times generate compound-Poisson arrivals. Separate marks allow zero magnitude and configurable asymmetric signs. Moment and forced-event tests check the law and event accounting. |
| 6, both asset log equations | Direct substep checks use the same aggregate market move, the same pre-step gap, the stated opposite correction signs, and each asset's own residual Brownian increment. |
| 6, `s`, `e`, `chi`, and `kappa` | Spreads and gaps are derived from asset logs and the target. The fixed hedge ratio is configured independently of immediate exposures. |
| 6, mean forcing `E[e] = chi*a_M/kappa` | A deterministic nonzero-growth case converges to the corresponding forced-gap solution and retains its configured target. The generator does not center the forcing. |
| 7, retained changes | Event tests separately check `Delta x_i`, `Delta s`, `Delta m = R*chi*Y`, and `Delta e = (1-R)*chi*Y`. Changes accumulate in the existing target. |
| 8, left-endpoint, event and boundary ordering | The same-step return uses pre-step variance. Events at an interval endpoint are processed before that ending tick is recorded. Simultaneous events are processed without a diffusion step between them. |
| 9, initial consistency and positive prices | Initialization computes the specified target from log prices, hedge ratio and initial gap. Inconsistent redundant inputs are rejected. Price-level interfaces receive exponentiated logs. |
| 9, asset and spread diffusion variance | Direct checks evaluate `ell_i^2*V_market_diff + sigma_Ii^2` and `chi^2*V_market_diff + sigma_I1^2 + h^2*sigma_I2^2`. |
| 9, asset total log variance and currency diffusion variance | `asset_variance_rates` exposes the additional `ell_i^2*j_2` jump contribution and `P_i^2*V_xi_diff` conversion in separate diagnostic columns. |
| 9, policy information | Runtime contexts expose authorized own-asset references, current liquidity draws, or the informed event signal. Arbitrageur settings contain fixed hedge ratios. Full latent paths and future primitive innovations remain researcher data. |
| 10, stream and pair isolation | Replay and pair-count/retention tests compare market events, market returns, factor variances and existing-pair noise paths. Agent replay tests check DGP exogeneity. |

The implementation corrections from this audit concern configuration validation and diagnostics. Accuracy validation now checks actual regular-grid spacing, and tick boundaries handle requested maximum steps above one. An initial-only run at time zero is allowed. The IV comparison plot aligns the conditional forecast formed at `n` with the realized integral ending at `n+1`. Additional variance-rate columns make the unit conversions explicit.

### Explicit example choices

The specification defines the equations while leaving several demonstration parameter values open. The following values were selected for the checked-in examples. Their role is to provide configurable, reproducible demonstration settings.

| Item | Current illustrative baseline |
| --- | --- |
| Factor count and weights | Two factors, weights `1.0` and `0.5` |
| Constant factor drifts | Both zero, because the previous model had no conditional-mean predictor |
| Market initial price and growth | `100.0` and `0.0001` log units per tick |
| Variance coefficients | Both use `alpha=0.05`, `beta=0.90`; `omega=(4e-7,2e-7)`, `eta=(0.01,0.005)`, `zeta=(1e-7,5e-8)` |
| Initial factor variances | The specified finite-mean benchmark, approximately `(1.84e-5,9.2e-6)` |
| Jump law | `lambda=0.07`, `p_up=0.5`, `nu=2`, `delta=0.01`; these remain configurable |
| Pair A | Initial prices `(100,105)`, `h=1`, loadings `(1,0.8)`, correction coefficients `(0.04,0.04)`, residual sigmas `(0.0015,0.0015)` |
| Pair B | Initial prices `(115,92)`, `h=1.5`, loadings `(0.9,0.5)`, correction coefficients `(0.06,0.04)`, residual sigmas `(0.002,0.0015)` |
| Initial gaps and retention | Zero initial gaps and zero retention in the baseline; the separate retention example uses probability one |
| Numerical grid | Maximum step `0.05`, equal regular subdivisions per tick, exact event-time insertion |
| Numerical tolerances | Initial target consistency uses absolute and relative tolerance `1e-12`; the small-alpha coefficient series is used below `alpha=1e-3` |
| Brownian refinement | Fine increments are summed onto nested coarse meshes; non-nested coarsening is explicitly rejected |
| Dealer volatility | The existing configured currency-price sigma remains the quote-risk input, independently of latent DGP variance |

Constant residual diffusion and constant factor drift are the documented branches used because their stochastic-residual and predictor alternatives were absent from the previous implementation. Euler returns and algebraic variance reconstruction are explicitly prescribed numerical choices. The specified factor-driven market, asset log equations, and nonnegative anchored variance supply the complete DGP.
