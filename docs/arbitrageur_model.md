# KL-adaptive continuing arbitrageur

One selected pair is optimized using public BBOs/ladders, own account/orders, structural reference moments, and demand/latency distributions. Latent fundamentals, private signals, dealer beliefs/plans, future flow and realized ranks never enter the policy. Research-only latent diagnostics never return to a strategy.

## Causal statistical model

z=log(M1)-h*log(M2)-sStar, v=z-zPrevious, sStar=initialTarget+structuralEquilibriumGap. kappa=k1+h*k2, phi0=exp(-kappa), gamma0=Qe/(2*kappa), sigma0²=gamma0*(1-phi0²), R0=gamma0*[1 1-phi0;1-phi0 2(1-phi0)]. These use unchanged analytical structural moments, not realized DGP variances.

For X=(zPrevious,vPrevious), Y=z-phi0*zPrevious, update A=lambda*A+X*X', b=lambda*b+X*Y, c=lambda*c+Y², n=lambda*n+1. The KL reference is not forgotten. theta=(A+nu*R0)\b, constrained jointly by |theta2|<1, phi0+theta1<1, phi0+theta1+2*theta2>-1. The convex 2D quadratic solve checks feasible interior, face and vertex optima; it never clips coefficients separately. An explicit small interior margin preserves theta=0.

sigma²=[c-2*theta'*b+theta'*A*theta+nu*(sigma0²+theta'*R0*theta)]/(n+nu). Initial theta=(0,0), sigma²=sigma0² exactly. Three consecutive valid pair observations are needed for an update. Gaps restart this chain; stale prices never become regression rows. Same-cutoff updates are idempotent.

When a current predictive coordinate is missing, the USER-AUTHORIZED convention uses the last fully observed predictive state only to value reductions/hedge repairs. New convergence exposure and sign-reversing entry are prohibited. Last observed per-asset prices can mark existing risk. This current action restriction does not assume future hypothetical observations are permanently missing.

## Frozen transition law

Freeze theta/sigma during a solve. eta=theta2*v,

zNext=(phi0+theta1)*z+eta+sigma*Z1; etaNext=theta2*(zNext-z).

C0=C2*aDelta+.5*k2*Qe*aDelta²; sigmaPerp²=asset2ProcessVariance-C0²/sigma0². Only floating-point roundoff can correct a negative residual; invalid covariance fails explicitly.

R2=mu2+k2*aDelta*z+(C0/sigma0²)*(zNext-phi0*z)+sigmaPerp*Z2,

R1=zNext-z+h*R2.

Independent Z1/Z2 have nodes (-2,-1,0,1,2), probabilities (1/12,1/6,1/2,1/6,1/12). Exactly zero theta2 removes eta; every representable nonzero coefficient retains it.

## Preferences, actions and execution

KA=.1*(L1*M1Initial+L2*M2Initial), gammaA=1/KA. The FIRST valid public pair initializes KA once, normally the bootstrap BBO at tick0. Delayed availability means delayed initialization, never a reset. beta=exp(-kappa/halfLifeMultiplier), default multiplier1.

V=max_a[-log E exp(-gammaA*(G+beta*VNext))/gammaA] is continuing. There is no liquidation phase, absorbing crossing, extra survival discount or holding penalty. NoTrade holds actual inventory; alpha=0 separately targets flat.

Amax=min(L1*M1,L2*M2/h), a=-sign(z)*alpha*Amax, q1Target=a/M1, q2Target=-h*a/M2, rounded toward zero to quantity ticks. Actual holdings remain two independent coordinates. Equilibrium crossings may close, repair or reverse positions.

### Depth-adaptive actions

The live decision and each continuation row build the same menu from the public book, the inventory pair and the sign of z. The parameter `action_nodes` limits the number of utilization targets (default 21, including zero). Hold is always evaluated first, separately from targeting zero inventory. A zero spread leaves just those choices.

For leg i with target sign s, write c = s q_i in quantity ticks. Let D_same be total visible depth available to trade in direction s (asks for a buy, bids for a sell), and D_opposite the depth for a trade in the opposite direction. As alpha increases, the magnitude of the target rises from zero to its size at alpha = 1. A target magnitude k can change the depth-limited request only for

    c - D_opposite < k <= c + D_same.

Intersect this interval with the reachable positive integer ticks. For each tick find the smallest representable alpha that reaches it using the policy's rounding rule. Merge the two legs' thresholds in increasing order, discard repeated executable requests and require executable depth on both legs for entry from flat. Missing-state reductions also consider the former uniform targets and apply the existing risk-reduction test before merging requests. The original signed target determines the submitted quantities and price limits. The frozen book may change before arrival.

When a leg has more thresholds than the budget, sample evenly across its tick ranks, including both endpoints. If the merged list still exceeds the budget, sample across the ordered distinct positive actions, retaining zero and the last reachable action. At budget two only zero and the last action remain when a positive action exists. This is a numerical approximation. Check sensitivity by raising `action_nodes` independently of the inventory triangulation.

Freeze marks, ladders, depth, demand and rank DISTRIBUTIONS. Each hypothetical tick replenishes that frozen execution environment. A customer's before-arbitrageur probability is .5 under independent per-asset random ranks or its configured fixed relative priority. The full size law and nested reservation-price survival intervals determine depletion. Public M proxies latent valuation for this subjective demand belief; customer Y/true S are unavailable.

Choose each leg's worst required visible price, or last available level, BEFORE competition. Depletion cannot widen it. Submit independent marketable TICK limits with those bounds. Flat entry requires executable depth on both required legs; inherited reductions/repairs can use one available leg. Forecast arithmetic never calls the matching engine or changes accounts/books. Actual stale arrivals may fill differently or be rejected under ordinary venue rules.

Cexec=sum signedFill*(price-M)+takerFees. Post-fill b=M1*q1Plus, u=M2*q2Plus+h*b. Hypothetical continuation gain is b*(zNext-z)+u*R2-Cexec. The root retains all25 scenarios and exact monetary gain b*expm1(R1)+(u-h*b)*expm1(R2)-Cexec. Venue settlement always uses exact actual fills and realized fee roles.

## Exact reductions versus numerical approximations

The MGF of the ACTUAL five-node Z2 distribution integrates independent residual risk exactly for linearized continuation. Five remaining transitions plus sparse post-decision execution kernels equal direct25-scenario integration. This factorization does not apply to the nonlinear root.

State=(z,eta,q1,q2). Adaptive m=(alpha1+alpha2)/2 and r=alpha1-alpha2 use alpha1=q1*M1/Amax, alpha2=-q2*M2/(h*Amax). Exact unequal-capacity bounds are rMin=max[-2*(C1+m),2*(m-C2)] and rMax=min[2*(C1-m),2*(m+C2)]. The inventory mesh concentrates near flat, residual fills, hedges and boundaries; explicit corner/hedge/root anchors supplement nominal counts. Canonical physical tick nodes are triangulated over the FULL feasible inventory rectangle. Nonnegative barycentric weights preserve both coordinates; there is no hedge-only/separable inventory state or inventory clipping.

Execution outcomes interpolate POSITIVE post-decision B onto this mesh before sparse aggregation. This is a numerical Markov projection, not an exact continuous-inventory reduction. Root calculations enumerate actual modeled fills and interpolate V at their physical post-fill inventories.

Signed predictive domains use the CURRENT stable AR(2) stationary covariance, root coordinates and configured width. They are not claimed invariant. Constant edge extension is an explicit approximation: operator hit counts and overshoot are recorded. Inventory interpolation is strictly physically feasible. Grid/domain refinement is separate from Bellman convergence; no symmetry or monotone policy is assumed.

Warm starts map physical inventory and etaOld=(theta2Old/theta2New)*etaNew. If the new coefficient is exactly zero, old eta=0 is only an initial guess. Every CURRENT operator is solved again. Stop when rB=||T(V)-V||Infinity <=(1-beta)*valueTolerance. The bound rB/(1-beta) applies to THIS numerical operator, not discretization error. A capped solve reports nonconvergence and uses its current iterate explicitly, never labels a stale cache converged.

Frozen replenishment, constant hypothetical public price scales, M-based demand beliefs, Gaussian structural forecasting and linearized continuation are subjective modeling approximations. Mesh/action/scenario discretization, B projection and predictive edge extension are numerical approximations. The [audit and measured sensitivity](cara_kl_verification.md) distinguish them from exact reductions.
