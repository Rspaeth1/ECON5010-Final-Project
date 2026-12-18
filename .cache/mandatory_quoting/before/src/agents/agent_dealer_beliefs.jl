# The dealer knows this law, not its liquidity trader's draws, cash, state or RNG.
struct LiquidityDemandStatistics
    arrival_probability::Float64
    buy_probability::Float64
    tolerance_mean::Float64
    quantities::Tuple{Vararg{Int}}
    probabilities::Tuple{Vararg{Float64}}
    quantity_tick::Float64
end
function liquidity_demand_statistics(config::RunConfig)
    ticks=Tuple(liquidity_size_ticks(config.flow,config.quantity_tick))
    probabilities=config.flow.liquidity_volume_distribution===:uniform ? fill(1/length(ticks),length(ticks)) :
        config.flow.liquidity_volume_weights ./ sum(config.flow.liquidity_volume_weights)
    return LiquidityDemandStatistics(config.flow.liquidity_probability,config.flow.liquidity_buy_probability,
        config.flow.liquidity_tolerance_mean,ticks,Tuple(probabilities),config.quantity_tick)
end

# These are mutually exclusive per-tick demand probabilities; side is the dealer's order side.
function eligible_demand_probability(law::LiquidityDemandStatistics,side::Int,price::Float64,midpoint::Float64)
    isfinite(price) && isfinite(midpoint) && price>0 && midpoint>0 || return 0.0
    direction=side>0 ? 1-law.buy_probability : law.buy_probability
    distance=side>0 ? log(midpoint/price) : log(price/midpoint)
    return law.arrival_probability*direction*exp(-max(0.0,distance)/law.tolerance_mean)
end

# Static continuous-time structural moments, independently of realized DGP states or dealer noise.
struct DealerPairMoments
    target::Float64
    hedge_ratio::Float64
    kappa::Float64
    chi::Float64
    market_drift::Float64
    market_variance::Float64
    factor_variances::Tuple{Vararg{Float64}}
    equilibrium_gap::Float64
    unconditional_drifts::NTuple{2,Float64}
    innovation_variances::NTuple{2,Float64}
    gap_variance::Float64
    asset_gap_covariances::NTuple{2,Float64}
    correction_coefficients::NTuple{2,Float64}
    process_variances::NTuple{2,Float64}
    phi::Float64
    integrated_decay::Float64
end

# Stable integrals of a(s) and a(s)^2, including the small-kappa limit.
function integrated_gap_loadings(kappa::Float64,delta::Float64=1.0)
    kappa>0 && delta>0 || throw(ArgumentError("positive mean reversion and tick interval required"))
    x=kappa*delta
    if abs(x)<1e-3
        first=delta^2*(1/2-x/6+x^2/24-x^3/120+x^4/720)
        second=delta^3*(1/3-x/4+7x^2/60-x^3/24+31x^4/2520)
    else
        first=(x+expm1(-x))/kappa^2
        second=(x+2expm1(-x)-expm1(-2x)/2)/kappa^3
    end
    return first,second
end
function dealer_pair_moments(config::RunConfig,pair::PairSpec;require_fixed_intercept::Bool=true)
    require_fixed_intercept && pair.retention_probability!=0 && throw(ArgumentError(
        "dynamic dealer beliefs require retention_probability=0 (fixed intercept); the true DGP still supports retention; select legacy_as explicitly for that benchmark"))
    market=config.fundamentals
    ey=market.jump_scale*(2market.jump_up_probability-1)*market.jump_magnitude_mean
    ey2=market.jump_scale^2*(market.jump_magnitude_mean+market.jump_magnitude_mean^2)
    bars=Tuple(begin
        channel=factor.variance
        denominator=1-channel.alpha-channel.beta
        denominator>0 || throw(ArgumentError("dealer long-run variance needs alpha+beta<1"))
        (channel.omega+channel.eta*market.jump_rate*ey2+channel.zeta)/denominator
    end for factor in market.factors)
    qm=sum(factor.weight^2*bars[index] for (index,factor) in enumerate(market.factors))+market.jump_rate*ey2
    bm=market.log_growth+sum(factor.weight*factor.drift for factor in market.factors)+market.jump_rate*ey
    h=pair.hedge_ratio
    kappa=pair.correction_1+h*pair.correction_2
    chi=pair.loading_1-h*pair.loading_2
    ebar=chi*bm/kappa
    residual1,residual2=pair.residual_sigma_1^2,pair.residual_sigma_2^2
    qi=(pair.loading_1^2*qm+residual1,pair.loading_2^2*qm+residual2)
    qe=chi^2*qm+residual1+h^2*residual2
    ci=(pair.loading_1*chi*qm+residual1,pair.loading_2*chi*qm-h*residual2)
    c=(-pair.correction_1,pair.correction_2)
    mu=(pair.loading_1*bm-pair.correction_1*ebar,pair.loading_2*bm+pair.correction_2*ebar)
    i1,i2=integrated_gap_loadings(kappa)
    process=ntuple(2) do leg
        variance=qi[leg]+2c[leg]*ci[leg]*i1+c[leg]^2*qe*i2
        variance >= -64eps(max(qi[leg],qe,eps())) || throw(ArgumentError("negative dealer process variance"))
        max(0.0,variance)
    end
    all(isfinite,(bm,qm,ebar,qi...,qe,ci...,process...)) || throw(ArgumentError("nonfinite analytical dealer moments"))
    return DealerPairMoments(pair.initial_target,h,kappa,chi,bm,qm,bars,ebar,mu,qi,qe,ci,c,process,exp(-kappa),-expm1(-kappa)/kappa)
end

# The five-node default is exactly the specified moment-matched distribution, not fitted to a realized path.
function dealer_price_scenarios(count::Int=5)
    count>=3 || throw(ArgumentError("at least three price scenarios required"))
    count==5 && return ((-2.0,-1.0,0.0,1.0,2.0),(1/12,1/6,1/2,1/6,1/12))
    decomposition=eigen(SymTridiagonal(zeros(count),sqrt.(Float64.(1:count-1))))
    return Tuple(decomposition.values),Tuple(vec(decomposition.vectors[1,:].^2))
end

# Only a scalar own-price filter is retained. Public midpoint caches hold values the dealer actually saw.
mutable struct DealerBeliefState
    log_price::Float64
    variance::Float64
    previous_drift::Float64
    time::Int
    own_midpoint::Float64
    paired_midpoint::Float64
    gap::Float64
    deviation::Float64
    observation::Float64
end
function steady_filter_variance(process::Float64,noise::Float64)
    isfinite(process) && isfinite(noise) && process>=0 && noise>=0 || throw(ArgumentError("invalid filter variance"))
    process==0 && return 0.0
    # Scale square roots before multiplying, avoiding overflow/cancellation at very different scales.
    root=sqrt(process)
    return (2root/(hypot(root,2sqrt(noise))+root))*noise
end
function update_scalar_filter(mean::Float64,prior_variance::Float64,observation::Float64,noise::Float64)
    noise==0 && return (observation,0.0,1.0)
    gain=prior_variance/(prior_variance+noise)
    return (mean+gain*(observation-mean),(1-gain)*prior_variance,gain)
end

# Aggregate the full volume distribution only where inventory capacity makes fill outcomes identical.
struct DealerFillDistribution
    ticks::Vector{Int}
    probabilities::Vector{Float64}
end
function capped_fill_distribution(law::LiquidityDemandStatistics,capacity::Int)
    ticks,probabilities=Int[],Float64[]
    for (quantity,probability) in zip(law.quantities,law.probabilities)
        fill=min(quantity,capacity)
        if !isempty(ticks) && last(ticks)==fill
            probabilities[end]+=probability
        else
            push!(ticks,fill);push!(probabilities,probability)
        end
    end
    return DealerFillDistribution(ticks,probabilities)
end

# Every member is static economic/numerical information, never a live exchange or realized price path.
struct DealerProblem
    model::DealerModelSpec
    moments::DealerPairMoments
    leg::Int
    demand::LiquidityDemandStatistics
    limit::Int
    quote_ticks::Int
    quantity_tick::Float64
    price_tick::Float64
    initial_price::Float64
    capital::Float64
    maker_fee::Float64
    horizon::Int
    nodes::Tuple{Vararg{Float64}}
    weights::Tuple{Vararg{Float64}}
    bids::Vector{DealerFillDistribution}
    asks::Vector{DealerFillDistribution}
end
function DealerProblem(config::RunConfig,asset::Int)
    pair=config.pairs[cld(asset,2)]
    leg=isodd(asset) ? 1 : 2
    spec=config.dealers[asset]
    # Generation seeds stay with the runtime: knowing observation noise could reveal the latent price.
    model=DealerModelSpec((field===:observation_seed ? nothing : getfield(spec.model,field)
        for field in fieldnames(DealerModelSpec))...)
    moments=dealer_pair_moments(config,pair;require_fixed_intercept=spec.model.policy===:dynamic)
    demand=liquidity_demand_statistics(config)
    limit=tick_count(spec.limit,config.quantity_tick)
    quote_ticks=tick_count(spec.quote_quantity,config.quantity_tick)
    initial=leg==1 ? pair.initial_price_1 : pair.initial_price_2
    capital=spec.model.capital_coefficient*(limit*config.quantity_tick)*initial
    isfinite(capital) && (limit==0 || capital>0) || throw(ArgumentError("fixed dealer risk capital is not representable"))
    nodes,weights=dealer_price_scenarios(spec.model.scenario_count)
    bids=[capped_fill_distribution(demand,min(quote_ticks,capacity_room(q,0,0,limit,1))) for q in -limit:limit]
    asks=[capped_fill_distribution(demand,min(quote_ticks,capacity_room(q,0,0,limit,-1))) for q in -limit:limit]
    return DealerProblem(model,moments,leg,demand,limit,quote_ticks,config.quantity_tick,config.price_tick,
        initial,capital,config.exchange_fees.maker_rate,ceil(Int,config.dealer_horizon),nodes,weights,bids,asks)
end

# Observation prediction uses the previous tick's saved conditional drift, before seeing today's noisy value.
function update_dealer_belief!(state::DealerBeliefState,problem::DealerProblem,context::AgentContext,asset::Int)
    noise=(1-problem.model.information_precision)*problem.model.specialist_noise_std^2+
        problem.model.information_precision*problem.model.integrated_noise_std^2
    if context.time!=state.time
        context.time==state.time+1 || throw(ArgumentError("dealer filter must advance causally one tick at a time"))
        prior_mean=context.time==0 ? state.log_price : state.log_price+state.previous_drift
        prior_variance=context.time==0 ? state.variance : state.variance+problem.moments.process_variances[problem.leg]
        state.observation=context.information.log_price_observation
        state.log_price,state.variance,_=update_scalar_filter(prior_mean,prior_variance,state.observation,noise)
        state.time=context.time
    end
    # The market's public midpoint includes our quotes; competing executable prices still exclude them.
    own=valid_midpoint(best_bid_ask(observed_book(context,asset;include_own=true)))
    paired=context.information.paired_public_midpoint
    isfinite(own) && (state.own_midpoint=own)
    isfinite(paired) && (state.paired_midpoint=paired)
    moments=problem.moments
    state.gap=isfinite(state.paired_midpoint) ? (problem.leg==1 ?
        state.log_price-moments.hedge_ratio*log(state.paired_midpoint)-moments.target :
        log(state.paired_midpoint)-moments.hedge_ratio*state.log_price-moments.target) : moments.equilibrium_gap
    state.deviation=state.gap-moments.equilibrium_gap
    state.previous_drift=moments.unconditional_drifts[problem.leg]+moments.correction_coefficients[problem.leg]*moments.integrated_decay*state.deviation
    return nothing
end
