# Dynamic specialist: information, control problem and numerical implementation

This document describes the implemented subjective model. It does not claim an optimal policy for the true stochastic-volatility, jump-driven DGP or for the complete persistent exchange. The dynamic dealer optimizes against **its one liquidity trader only**. Informed traders, arbitrageurs, adverse selection, queue evolution and other strategic counterparties are intentionally absent from its Bellman model. The real exchange continues to execute every participant under the same rules.

The default `dealer.policy="dynamic"` uses finite-horizon backward induction. `legacy_as` selects the isolated comparison rule in `agent_dealer_legacy_as.jl`; there is no AS fallback in the dynamic solver. The arbitrageur remains inactive. All time intervals below are public ticks, with Δ=1; numerical DGP substeps and asset latency ranks do not create additional strategy decisions. The completed input/reporting-horizon conversion is unchanged.

## Ownership and timing

| File | Responsibility |
| --- | --- |
| `agents/agent_dealer_beliefs.jl` | Static analytical moments, scalar filter, subjective price scenarios and capped demand-size distributions |
| `agents/agent_dealer_solver.jl` | Utility, interpolation, finite backward induction, side factorization and bounded continuation caches |
| `agents/agent_dealer_orders.jl` | Public queue-ahead approximation, cumulative fill probability and frozen dealer reconciliation |
| `agents/agent_dealer.jl` | Combine those resources into the dealer's one fixed order plan |
| `agents/agent_order_logic.jl` | Strategy-independent planning helpers, capacity and target reconciliation |
| `main/observations.jl` | Runtime authorization and independent private observation draws |
| `main/research_diagnostics.jl` | Research-only collection and actual-fill FIFO P&L attribution |
| `virtual_exchange/` | Neutral admission, storage, matching, priority, lifetimes, settlement and message routing |

At tick zero, bootstrap and the ordinary plan reuse the **same** noisy observation. Initialization supplies an explicitly authorized own-asset observation and configured benchmark, so missing public prices do not mechanically prevent dealer opening quotes. A dealer is nevertheless allowed to choose no bid or no ask on economic grounds. No quote is forced to guarantee trading.

At every subsequent public tick, the runtime prepares exactly one noisy observation per asset. At logical latency zero, all ordinary policies see the same completed exchange cutoff and materialize all their messages. Random latency draws a fresh independent uniform permutation per asset before those plans execute; fixed mode and explicit per-asset overrides retain their existing behavior. Neither rank changes nor intermediate fills redraw observations or replan a strategy. Closing indications use the frozen dealer belief and actual closing inventory, without observing another latent price or changing any book.

## Price-sensitive liquidity

The existing per-tick arrival probability pL and full physical quantity distribution are retained. A buy is drawn with configurable probability pBuy, default 1/2. Independently, U is exponential with **mean θ**, default .001 log-price units (about ten basis points); its rate is kL=1/θ. The realized size, direction, arrival and concession remain private to the liquidity trader.

For frozen valid public BBO midpoint M, a buy submits ceiling M exp(U), rounded down to the price grid; a sell submits floor M exp(−U), rounded up. Each is an explicitly marketable **TICK limit**, with its feasible fixed quantity rounded toward zero. There is at most one directional submission per asset/tick. It may sweep eligible levels or wait for later prices within its bound, then expires without becoming passive. It never observes a latent reference or an indicative dealer mark. If the current BBO is unavailable, it uses its own most recently observed valid public BBO midpoint; without one, it skips.

The dealer knows only the static law `(pL,pBuy,θ,{v,ρv})`. Its probabilities for a dealer bid pb and ask pa are

\[
\lambda_b=p_L(1-p_{Buy})\exp[-\max(0,\log(M/p_b))/\theta],\qquad
\lambda_a=p_Lp_{Buy}\exp[-\max(0,\log(p_a/M))/\theta].
\]

They are mutually exclusive per-tick probabilities, not independent Poisson intensities. Their sum is at most pL. The root uses the **fixed observed public midpoint** for every alternative action; hypothetical continuation uses M≈S. The dealer explicitly includes its own public quotes when reading this market midpoint. Its competing executable-price view still excludes its own orders.

## Noisy information and causal filtering

For asset i, the authorized current log observation is

\[
y_{i,t}=\log S_{i,t}+\epsilon_{i,t},\quad
\epsilon_{i,t}\sim N(0,\tau_i^2),\quad
\tau_i^2=(1-a_i)\tau_{specialist,i}^2+a_i\tau_{integrated,i}^2.
\]

The precision coefficient is in [0,1], with `0 <= integrated_noise_std <= specialist_noise_std`. Defaults .002 and .0005 are illustrative log standard deviations, not calibrated errors. Each asset has its own named Xoshiro observation stream, separate from the DGP, liquidity, informed-allocation and latency streams. `observation_seed` can override the root seed; omission or `"run_seed"` uses the configured run seed. Noise is drawn once per tick even at zero variance, keeping named-stream timing unambiguous. Configured observation seeds are retained only by the runtime; policy-facing parameter objects replace them with nothing. A dealer therefore cannot reconstruct its noise and subtract it from y to obtain a latent price.

The dealer receives its own y, own account/order snapshot, own full public ladder, **only the paired public BBO midpoint**, and static parameters for its own pair and liquidity law. Other asset ladders are empty in its actual context. Published dealer indications are withheld from dealer and liquidity contexts. There are no paired latent prices, realized gaps, current factor/variance states, future observations, complete flow draws, other private policies, accounts or runtime references in the context/cache.

Let Q be the analytical one-tick process variance derived below. At t>0 the own-price scalar filter predicts using the **previously saved conditional drift**:

\[
\widehat x_{t|t-1}=\widehat x_{t-1|t-1}+\mu^D_{t-1,0},\quad
P_{t|t-1}=P_{t-1|t-1}+Q,
\quad K_t^{filter}=\frac{P_{t|t-1}}{P_{t|t-1}+\tau^2},
\]
\[
\widehat x_{t|t}=\widehat x_{t|t-1}+K_t^{filter}(y_t-\widehat x_{t|t-1}),\quad
P_{t|t}=(1-K_t^{filter})P_{t|t-1}.
\]

The current y never constructs its own prior. At initialization the prior mean is log of the configured own initial benchmark S0; the prior variance is the explicitly chosen steady posterior benchmark

\[
P_\infty=\frac{\sqrt{Q^2+4Q\tau^2}-Q}{2}
=\frac{2Q\tau^2}{\sqrt{Q^2+4Q\tau^2}+Q}.
\]

The implementation evaluates the rationalized identity using scaled square roots and hypot to avoid overflow as well as cancellation. Tick-zero y is then assimilated **once** against that prior (so the initial posterior is not asserted to equal P∞). If Q=0 this initialization gives zero prior variance. If τ=0, the posterior is exactly y with zero variance. The filter is an explicit reduced Gaussian approximation, not an exact nonlinear jump/stochastic-volatility filter. Reported `filtered_reference=exp(xhat)` is the posterior **median** price; current-price scenarios retain its posterior uncertainty.

## Analytical predictive moments

Keep the true DGP unchanged. Write its signed market jump Y=δ D N, with N Poisson(ν) and independent sign D, P(D=1)=pUp. Its arrival rate is λ. Then

\[
E Y=\delta(2p_{Up}-1)\nu,\qquad
E Y^2=\delta^2(\nu+\nu^2).
\]

For each common factor k, the specified GARCH–Itô long-run first-moment approximation is

\[
\bar v_k=\frac{\omega_k+\eta_k\lambda EY^2+\zeta_k}{1-\alpha_k-\beta_k},\quad
Q_M=\sum_k F_k^2\bar v_k+\lambda EY^2,\quad
b_M=g_M+\sum_kF_k\mu_k+\lambda EY.
\]

No realized volatility series or Monte Carlo fit is used. With pair loadings l1,l2, hedge h and correction k1,k2, define

\[
\kappa=k_1+hk_2,\quad\chi=l_1-hl_2,\quad
\bar e=\chi b_M/\kappa,
\quad\mu_1=l_1b_M-k_1\bar e,\quad\mu_2=l_2b_M+k_2\bar e.
\]

The dynamic model requires a fixed cointegrating intercept, `retention_probability=0`. A positive retention configuration fails clearly when constructing the dynamic dealer; the DGP still supports that configuration. The supplied retention example explicitly uses `legacy_as` as a comparison. It is not silently treated as a fixed-intercept dynamic model.

For residual standard deviations σ1,σ2:

\[
Q_i=l_i^2Q_M+\sigma_i^2,\quad
Q_e=\chi^2Q_M+\sigma_1^2+h^2\sigma_2^2,
\]
\[
C_1=l_1\chi Q_M+\sigma_1^2,\qquad
C_2=l_2\chi Q_M-h\sigma_2^2.
\]

Using only its filtered own log price and the paired public midpoint, the two dealers estimate

\[
\widehat e_1=\widehat x_1-h\log M_2-m,\qquad
\widehat e_2=\log M_1-h\widehat x_2-m,\qquad d_0=\widehat e-\bar e.
\]

The paired midpoint cache updates only on valid authorized BBO observations. If none has ever been seen, ehat=ebar. Let E be own filtering error and D the paired public-price distortion relative to its latent log price. The proxy errors are **E1−hD2** and **D1−hE2**, respectively. Public-price feedback can therefore contaminate the gap estimate. Whether improved information precision improves price discovery is a research hypothesis, not a guaranteed result.

Set φ=exp(−κΔ), aΔ=(1−φ)/κ, c1=−k1, c2=k2. The stage-j conditional log-return mean is

\[
\mu^D_{i,j}=\mu_i\Delta+c_i a_\Delta d_0\phi^j.
\]

The one-period process variance, separate from current posterior uncertainty, is

\[
v_i=Q_i\Delta+2c_iC_i I_1+c_i^2 Q_e I_2,
\quad I_1=\int_0^\Delta a(s)ds,
\quad I_2=\int_0^\Delta a(s)^2ds,
\quad a(s)=(1-e^{-\kappa s})/\kappa.
\]

For x=κΔ, I1=(x+expm1(−x))/κ² and I2=(x+2expm1(−x)−expm1(−2x)/2)/κ³. Small-x series avoid cancellation; their zero-κ limits are Δ²/2 and Δ³/3. The covariance term is retained with its sign. The future innovations are modeled independent conditional on the deterministic expected gap path; stochastic gap uncertainty, stochastic variance and serial dependence beyond that path are intentionally omitted.

## Finite price scenarios and current uncertainty

The exact default nodes/weights are

\[
z=(-2,-1,0,1,2),\quad\pi=(1/12,1/6,1/2,1/6,1/12).
\]

They have moments (1,0,1,0,3) through order four. Other configured counts ≥3 use standard-normal Gaussian quadrature. A hypothetical transition is **S′=S exp(μD+sqrt(v) z)**, not an arithmetic-return approximation.

At the root, hidden current prices are Sℓ=exp(xhat+sqrt(P)zℓ). The solver averages **each action's** continuation value over these scenarios before maximizing. It does not choose a different initial action for each hidden Sℓ. Future hypothetical S is treated as observed; the continuation is not a full belief-state POMDP. All future distributions come from current analytical parameters and expected d→φd, never a precomputed sequence fitted to realized future observations.

## Fixed capital and prospective objective

Unlimited exchange cash margin remains unchanged. Separately, the fixed economic risk scale is

\[
K_D=\kappa_D L S_0,
\]

where L is the **effective physical inventory limit**, S0 the configured own initial benchmark, and κD defaults to .10. It is computed once. Current cash, historical profits, current monetary price and the observation-noise realization do not redefine KD. Higher monetary prices at fixed KD therefore increase risk exposure. A zero effective limit/quote size simply produces no active quote; utility division by zero is avoided.

Every rolling decision resets prospective wealth to w=1 and maximizes E[Uε(1+Π/KD)] over H integer public ticks (default ten), with discount factor **one**. The same H is used for cumulative fill cancellation. Utility is globally increasing, concave and C1:

\[
U_\varepsilon(w)=\begin{cases}\log w&w\ge\varepsilon\\
\log\varepsilon+(w-\varepsilon)/\varepsilon&w<\varepsilon.\end{cases}
\]

The default ε=.10 is a demonstration preference. Negative reachable wealth and losses are retained; there is no clipping, bankruptcy penalty, artificial funding constraint or historical-P&L utility argument.

## Bellman equation and exact cash transitions

The reduced state is `(q,w,S;d,horizon_remaining)`; q is an exact integer number of quantity ticks. d is a deterministic predictive parameter. Full books, other inventories, order ages, pending configurations, retention actions and historical wealth are absent.

A control selects a bid on every inventory-feasible buying side and an ask on every inventory-feasible selling side, with default desired **ten physical units per side**, no size optimization. Bid quantity is min(QD,L−q), ask min(QD,L+q), in ticks. Only a zero capacity removes a side: q=L removes the bid and q=−L removes the ask. Both the actual root and every hypothetical continuation state obey this rule. Dynamic policies with positive effective inventory limits require at least one desired quantity tick. Shared root reconciliation accounts for outstanding commitments and planned removals independently on each side. A buy and sell reservation never net.

Candidate prices are positive canonical ticks. The range uses liquidity tolerance, predictive volatility, conditional horizon return and the frozen public midpoint, with configurable resolution/range multiplier. It may shift the whole quoting interval; there is no forced straddle of filtered value. Root candidates are intended passive against frozen **external** opposite quotes. That intention never constrains actual exchange matching if the book changes before arrival.

For physical fill f, maker rate fm and current hypothetical monetary S, the trade gains are

\[
G_b=f[S-(1+f_m)p_b],\qquad G_a=f[(1-f_m)p_a-S].
\]

For actual buy/sell quantities B,A (mutually exclusive under the subjective directional law),

\[
q'=q+B-A,\qquad w'=w+[G+q'(S'-S)]/K_D.
\]

In code, integer q/B/A are multiplied by the physical quantity tick. This is exactly cash change plus marked inventory change, not a price-ratio or first-order wealth approximation. Predictive fees are maker fees; the venue assigns actual per-fill maker/taker fees regardless of this belief. Every configured volume outcome is integrated; only outcomes capped to the identical fill are combined. The terminal value is **V0=Uε(w)**, with no forced liquidation or terminal inventory penalty.

The implementation first integrates the post-decision value

\[
C_h(q,\widetilde w,S;d)=\sum_k\pi_kV_{h-1}
(q,\widetilde w+q(S'_k-S)/K_D,S'_k;\phi d).
\]

It then computes separate marginal action arrays

\[
B_h(p_b)=\lambda_b\sum_v\rho_v[C_h(q+f_b,w+G_b/K_D,S;d)-C_h(q,w,S;d)],
\]
\[
A_h(p_a)=\lambda_a\sum_v\rho_v[C_h(q-f_a,w+G_a/K_D,S;d)-C_h(q,w,S;d)].
\]

Thus Vh=C+maxfeasible(B+A), where every inventory-feasible side must select a positive-quantity price action. The no-fill C term is a post-decision baseline and the value of a possible no-execution outcome; it is **not an available no-quote action**. Side maxima start at −∞, so the best feasible quote is selected even when all marginal values are negative. Only an inventory-blocked side contributes a structural zero. With no coupling, the side maxima are independent; if selected prices would lock/cross, the solver selects the best feasible pair from the already computed arrays. No price/volume integrations are repeated across bid/ask combinations. Exact equal-value bid ties prefer a lower bid and ask ties a higher ask, including zero and negative values. Root margins are averaged across hidden current-S scenarios before this pair selection.

## Numerical representation, caches and boundaries

The active solution is interpolated finite backward induction, not recursion over allocation-heavy trees, reinforcement learning, value iteration, a frozen-inventory substitute, or an AS adjustment. Three reductions are explicit: reachable inventories, side marginal factorization, and reusable post-decision price integration.

The illustrative defaults are wealth31 × log-price21 × predictive-gap5, quote9 per side without omission, and five innovations; full size probabilities remain exact. Inventory is not interpolated. A local reference solve uses exact root q and the deterministic stage-specific gap sequence. At elapsed j its reachable q band is contained in q0±j*fmax, clipped at L. With maximum fill3 it contains at most 6j+1 states. Reusable families add a small root inventory block (default ten ticks) and a d grid, rather than computing all 401 inventories at every stage. Contiguous four-dimensional value arrays hold q,w,logS,d. Temporary prior-stage tables are released; only the final root C table is cached.

Wealth knots use an asinh concentration near one, with explicit one, epsilon-neighborhood and endpoint anchors. Negative wealth is included. Backward nested domains expand from finite innovation support, horizon, inventory limits, exact cash-gain bounds and carry bounds. Root posterior support and displaced public-price cash gains expand the root domain where necessary. Price is represented relative to the fixed S0; physical price/KD exposure is preserved.

Interpolation outside an explicit domain raises `DealerGridBoundary`; no material excursion is clamped. An endpoint tolerance of 32 floating-point ULPs handles representation only. Root domain expansion counts are diagnostic. Terminal utility and one-step root values are evaluated directly. Quote optima on endpoints trigger up to three further range doublings; unresolved endpoint optima remain explicitly flagged, without falling back to another economic policy. Starting grids are **not declared converged**. A two-step controlled test compares action values with exhaustive contingent trading and shows refinement error; broad convergence across states/parameters remains an empirical numerical task.

Each dealer has a bounded FIFO cache (default 32 families). A weak shared registry permits reuse across compatible dealers/rollouts/seeds without owning realized paths. Keys include implementation version; the entire policy-facing model/numerical configuration (generation seeds excluded); analytical moments/leg/demand law; fees; quantity/price ticks; effective inventory/quote sizes; fixed benchmark/KD; H; root inventory block; normalized-price window; gap/wealth/price domain controls; and exact d for the local reference path. Incompatible changes cannot reuse a table. The `local_reference` mode rebuilds each decision and is a verification route, not a silent runtime fallback. Cache hits/misses, explicit expansion counts, endpoint flags and solve seconds are sampled. Distinct observations do not select a realized-future cache.

Continuation version **3** replaces version 2's optional-side action space. Its keys cannot reuse optional-side values; a cache carrying the old version is cleared before regeneration. The numerical method, continuous-state grids, inventory representation, horizon and objective are unchanged.

## Persistent cancellation outside the Bellman state

Existing economically better GTC quotes may be retained under the shared oldest/quantity reconciliation. To prevent unconditional retention of implausible prices, the dealer additionally calculates an approximate H-tick positive-fill probability.

Public queue-ahead quantity A(p) includes better same-side prices and earlier equal-price priority; it may explicitly inspect its own orders. Planned cancellations and fixed reductions are removed when evaluating a replacement's queue. The positive-fill probability is

\[
\lambda_{fill}(d)=\lambda_{demand}(d)P(Q_L>A(p)).
\]

The static-queue approximation deliberately omits future depletion, replenishment, new competitors and priority changes. Distance is log(M/p) for a bid and log(p/M) for an ask. After a subjective log return r, **bid distance increases by r, ask distance decreases by r**. The starting anchor is the current/last valid public midpoint, not the candidate quote's valuation.

On a compact distance grid, weighted shifts/interpolation implement survival

\[
J_0(d)=1,\quad J_h(d)=(1-\lambda_{fill}(d))\sum_k\pi_kJ_{h-1}(d+side\,r_k),\quad F_H=1-J_H.
\]

Stage returns use μD at the corresponding decayed deviation. Nested supports cover all finite shifts; no dense transition matrix or matrix powers are built. Constant distance gives FH=1−(1−λfill)^H exactly; H=0 gives zero. Normally an old order with FH<.01 is canceled even if economically better. Surviving favorable GTC orders retain their priority and count toward the desired total; additions cover only the deficit. Candidate-specific read-only retention checks estimate the new deficit's queue after planned removals, including retained own quantity at the same price. A target already fully covered by eligible orders does not require another new-order probability test.

If the initial prices cannot supply a jointly feasible threshold-qualified pair, the root adds neighboring public-midpoint ticks, the most competitive passive external touches, and own-price neighboring ticks. It retains previously searched prices while applying the existing maximum of three range doublings. It first seeks a pair satisfying the probability criterion; if none is found, an unattainable side's threshold is relaxed while keeping the other side's eligibility whenever a joint pair permits it. If eligibility is itself jointly incompatible, it selects the utility-maximizing pair under the original price constraints. Required sides are **never dropped**, and affected sides record threshold conflicts. A fallback at an identical existing GTC price may keep that order despite the probability conflict, rather than destroy and recreate its priority for no improvement. Other economic-price, quantity, reduction and lifetime rules remain in force. Replacement quantities are submitted even when their final static-queue estimate fails the threshold, with the conflict recorded.

Positive prices, the own bid<ask constraint and the frozen external-passivity check remain in force. The adaptive search adds nearby competitive ticks; it does not add a remote minimum-price bid as an effective withdrawal alternative. An unrepresentable compulsory price pair raises an explicit infeasibility error rather than silently dropping a side or changing a feasibility constraint.

All decisions and cancellations remain frozen at the common cutoff, never supplied by exchange strategy logic between arrivals. Mandatory quoting maintains desired outstanding liquidity, rather than submitting fresh ten-unit orders each tick. Orders can still be completely consumed later in a tick, or stale instructions can fail live admission, before the next authorized decision; this change introduces no intratick replanning or guaranteed executable BBO at every instant.

This is a composition of a reduced optimal quote calculation and a persistent-order heuristic. It is **not** joint optimal control of order retention/queue age/the complete exchange. The root first evaluates fresh desired quantities with released own commitments; reconciliation may retain old quantities and change the actual additions. No full persistent-order optimality claim is made.

## Research diagnostics and actual informed P&L

`dealer.model.diagnostic_interval` samples dealer decisions (zero disables), plus the last data tick. `dealer_decisions.csv` separates true latent reference, noisy log y, filtered median/P, public/paired midpoints, gap/drift/process variance, inventory/KD, chosen prices, EU/no-fill/side margins, desired/feasible sizes, endpoints/expansions, cache counts and solve seconds. It also records bid/ask threshold conflicts. `dealer_order_retention.csv` records queue-ahead, cumulative F, actions, reasons and threshold conflicts. Sampling stores selected decisions/old-order diagnostics, not all candidate states/actions.

The existing informed entry rule is unchanged. Research-only records add event ID/time/exact post-event signal price, desired target, submitted bound/quantity, actual rank/order ID, admission, final status, filled and terminal remaining quantity. Actual-fill FIFO matching uses physical quantities, handles partial entries/exits and reversals, and allocates recorded fees proportionally. For direction d and matched quantity f:

\[
\Pi=d f(S_{exit}-S_{entry})+d f(S_{entry}-p_{entry})
+d f(p_{exit}-S_{exit})-fees.
\]

For this export Sentry/Sexit are **public-tick latent reference marks aligned to fill timestamps**, an explicit researcher valuation convention. They are not dealer inputs or invented executable prices. Open FIFO residuals are marked to the final reference with no hypothetical exit fee; rows identify `realized=false`. Closed and marked-open row sums reproduce fee-inclusive terminal marked P&L. Data tables do not alter entry screens, targets, orders, expirations or profit outcomes.

Controlled tests use both jump directions, thin/deeper and asymmetric availability, earlier competitors, fees, taking-to-resting transitions, expiry and partial exits. Information does not guarantee an executable profitable round trip. Actual default runs may have few/no fills when spreads, retained quotes and the .001 concession law make demand unlikely. Neither latency nor model preferences are changed to improve realized profit.

## Research connection to AS

Consider only a **simplified known-current-price holding problem**, abstracting from fees and future contingent trading, with prospective terminal marked wealth W=1+X/KD and an infinitesimal inventory change at reservation price r. For ordinary log utility throughout the support (W at least epsilon when using its extension), the first-order indifference condition is E[(SH−r)/W]=0, hence

\[
r(q)=\frac{E[S_H/W]}{E[1/W]}.
\]

At zero inventory/exposure W=1, r(0)=E[SH], and differentiating the ratio gives

\[
r'(0)=-\operatorname{Var}(S_H)/K_D.
\]

Thus local log-utility holding risk resembles an AS risk-aversion coefficient γeff=1/KD. This is an interpretation, **not the full dynamic bid/ask policy**: execution probabilities, fees, future contingent trades and persistence matter. If current S is uncertain and X=q(SH−S), the derivative involves covariance with SH−S, not simply the known-current-price variance above. Below the extension threshold the log marginal-utility expression must also be replaced by Uε′.

Dynamic programming remains necessary because future inventory/trades depend on intervening price outcomes. A Gaussian approximation to price innovations does not eliminate intertemporal control. A one-period certainty equivalent or fixed-inventory terminal-price calculation would solve a different problem.

## Risk capital, discounting and rolling decisions

For ordinary log utility above the extension, relative monetary payoff X gives absolute risk aversion

\[
-u''(X)/u'(X)=1/(K_D+X).
\]

KD is an economic scale, not an interest/discount rate or a funding cap. Temporal discounting stays one. In the tangent extension u″=0 and local absolute risk aversion is zero. Resetting w to one at each public decision implements a rolling prospective objective with fixed allocated capital; it is not a commitment to globally optimize one utility of full-simulation terminal wealth, and historical gains/losses do not alter subsequent KD.

## Expected utility and prospective maximum Sharpe

Let X be **prospective terminal monetary P&L** under a policy, μ=E[X]>0, m2=E[X²] and positive finite variance. This is distinct from the exported unannualized time-series statistic `mean(tick P&L changes)/sample_std(tick P&L changes)`.

Define R=μ²/m2. Then

\[
\mathcal S^2=\frac{\mu^2}{m_2-\mu^2}=\frac{R}{1-R}.
\]

For a fixed policy,

\[
\sup_{a\ge0} E[2aX-a^2X^2]=\frac{\mu^2}{m_2},
\qquad a^*=\mu/m_2.
\]

This follows by differentiating 2aμ−a²m2. Under those positivity/moment conditions, optimizing positive Sharpe is equivalent to the auxiliary **precommitment** problem

\[
\sup_\pi R(\pi)=\sup_{a\ge0}\sup_\pi E[2aX-a^2X^2].
\]

Near X/KD=0, ordinary expected log growth expands as

\[
E\log(1+X/K_D)=E[X]/K_D-E[X^2]/(2K_D^2)+O(E|X/K_D|^3).
\]

Twice this local approximation equals the auxiliary quadratic expression at a=1/KD. This is a local second-order connection only. The active solver evaluates extended-log utility exactly; it does not substitute a quadratic, jointly optimize a, or assert maximum Sharpe equivalence for large losses/returns.

Sharpe optimization has consequential limitations:

- A positive-mean admissible policy need not exist. Squaring Sharpe can incorrectly reward large negative means; positivity is essential to the equivalence above.
- Sharpe is invariant to positive scaling of X, so it alone cannot select economic risk capital/position scale. A no-trade or zero-variance distribution has undefined ordinary Sharpe. Deterministic positive payoff has infinite Sharpe in the limiting interpretation, not a regular finite optimum.
- For a simple Bernoulli gain X=g B, B~Bernoulli(p), g>0, Sharpe is `sqrt(p/(1−p))`: **g cancels**. Arbitrarily tiny gains/spreads can therefore rank like substantial gains, and p→1 creates a degeneracy. Fees, execution, constraints and a monetary economic objective cannot be discarded.
- The law of total variance is `Var(X)=E[Var(X|F)]+Var(E[X|F])`. Conditional mean/variance reoptimization does not generally preserve a precommitted terminal Sharpe optimum. The auxiliary a is a precommitment parameter, not a proof that independent rolling decisions solve the global ratio problem.
- Rolling extended-log control also has its stated reset/persistence approximations. No guaranteed positive profit, global Sharpe optimum, true-DGP optimality or optimal full-venue control is claimed.

Future arbitrageur work may use these relationships for robustness comparisons. This implementation does not add an arbitrageur strategy, a maximum-Sharpe optimizer, or an auxiliary-a policy.

## Reproduction and limitations

Run `julia --project=. test/runtests.jl` for mathematical, exchange, causal, integration and regression checks. Run `julia --project=. scripts/benchmark_specialist.jl 120` for measured initialization, allocation, cache memory, planning/exchange/closing times and an explicit AS comparison. See [specialist verification](specialist_verification.md) for the measured results and specification-by-specification coverage.

The demonstration settings require calibration and broader convergence analysis. Finite-node innovation tails, wealth/price/gap interpolation, finite price candidates, public midpoint proxies, long-run constant process moments, conditional innovation independence, observed future hypothetical S, static queues, ignored competing agents and persistent-order reconciliation all limit interpretation. No future realized path is used to make the numerical results look better.
