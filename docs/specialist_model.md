# CARA specialist

The current CARA/KL specification replaces the former extended-log objective. The finite horizon H, structural moments, Gaussian scalar filter, deterministic gap forecast, exact inventory ticks, innovation distribution and GTC reconciliation remain. Earlier verification documents describe historical code.

## Information and customer demand

One public tick is one unit. At the common beginning-of-tick cutoff a dealer receives its own noisy log fundamental observation, own account/orders, own public ladder and the paired public BBO midpoint. It receives neither true fundamentals nor realized customer noise, future draws, other dealer beliefs or execution ranks. All plans are materialized before any ordinary arrival. The scalar filter predicts with the previously saved drift and structural one-tick variance, then applies today's observation. The paired public midpoint estimates the cointegration gap.

`agent_structural_moments.jl` contains the unchanged long-run factor/jump moments, integrated error-correction loadings and innovation scenarios. This subjective dynamic model assumes a fixed intercept; retention examples explicitly use the legacy comparison policy.

The customer observes Y=log(S)+epsilon, epsilon~N(0,sigmaL²), and independent U~Exp(rate k). Buy ceiling exp(Y+U), sell floor exp(Y-U); default sigmaL=.005 and k=100. Arrival, direction and the complete discrete quantity distribution remain exogenous. Submission applies side-aware price ticks.

H(c)=Phi(-c/sigmaL)+exp(-k*c+k²*sigmaL²/2)*Phi(c/sigmaL-k*sigmaL).

The zero-noise limit is exp(-k*max(c,0)); normal-tail products are evaluated stably. Bid eligibility is arrival*(1-pBuy)*H(log(S/bid)); ask eligibility is arrival*pBuy*H(log(ask/S)). Higher quotes increase selling and decrease buying relative to fixed S.

At the actual root integrate over the dealer's current latent-price posterior scenarios, conditional on each S, and select ONE common quote pair. Use sigmaL in H; adding posterior variance again would double-count uncertainty. At future hypothetical states S is the state, without an additional posterior dimension.

## Exact CARA reduction and Bellman equation

KD=cD*L*S0 is fixed at initialization using effective physical capacity and configured initial own fundamental. gammaD=1/KD; U(Pi)=1-exp(-gammaD*Pi). Historical cash/P&L and inventory do not change KD. No holding penalty, funding penalty, temporal discount or terminal liquidation is introduced.

Vh(q,P,S)=1-exp(-gammaD*P)*Jh(q,S) eliminates accumulated prospective P&L EXACTLY. J0=1. The post-decision function is

Bh(q,S)=sum_j pi_j exp[-gammaD*q*(S'_j-S)]*J(h-1)(q,S'_j).

All q/f in these equations are physical units; code inventories are exact quantity ticks. Maker gains are Gb=f*[S-(1+fm)*bid] and Ga=f*[(1-fm)*ask-S]. Each side integrates every size outcome after capping desired quantity to inventory capacity:

Db=lb*sum_f rho_f*[exp(-gammaD*Gb)*Bh(q+f,S)-Bh(q,S)],

Da=la*sum_f rho_f*[exp(-gammaD*Ga)*Bh(q-f,S)-Bh(q,S)].

Jh=Bh(q,S)+min_feasible_pairs(Db+Da). Customer directional events are mutually exclusive. Side integrations are reused; joint selection enforces rounded bid<ask and (1-fm)*ask-(1+fm)*bid>=0. Monetary certainty equivalent is -KD*log(J); expected utility is 1-J. Neither is Sharpe.

## Mandatory liquidity and persistent orders

Root and all hypothetical states require ten desired units per side, capped to remaining physical room. Only q=L removes the bid; only q=-L removes the ask. Negative marginal value cannot cause withdrawal. A nonexistent opposite side imposes no joint price constraint.

Candidates include forecast-centered ranges, valuation-adjacent ticks and fee-compatible anchors. Searches refine/expand where needed. An unattainable H-tick positive-fill threshold causes a recorded mandatory-quote fallback, never a no-quote action.

The dynamic specialist targets one price per feasible side. During candidate evaluation, only eligible GTC orders at that price count toward the desired quantity. The same rule applies when generating messages. An order at any other price is canceled even if it passes the fill threshold. At the selected price, the oldest eligible quantity retains priority, excess is reduced and only the deficit is submitted. An unavoidable threshold conflict can preserve an identical quote to avoid losing priority.

The decision uses the frozen book. Earlier arrivals can fill an old order before cancellation or change the depth available to a replacement. The venue applies its usual capacity and matching rules, so the closing book can differ from the plan.

## Numerical representation and limitations

Contiguous three-dimensional tables store log B/log J over exact reachable inventory ticks, log price and predictive gap. Positive linear interpolation of B/J uses log-sum-exp. There is NO wealth grid/interpolation. Backward price domains expand for finite innovation support and root posterior support; material excursions fail explicitly. Inventory blocks and bounded compatible caches retain reachability optimization. Cache version4 invalidates every old wealth-state continuation.

Default price21/gap5/quote9/five-innovation grids are starting resolutions. Constant analytical moments, scalar filtering, future hypothetical known S, deterministic gap evolution, omitted other counterparties and static queue screening are subjective approximations. Finite scenarios, interpolation, price candidates and capped searches are numerical approximations. The [current audit](cara_kl_verification.md) records measured errors and limitations.

`valuation_model="public_midpoint"` and `minimum_fee_spread=false` isolate historical mechanisms in controlled experiments. Active examples use fundamental valuations and fee feasibility.
