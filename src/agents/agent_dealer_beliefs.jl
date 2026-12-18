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
    moments::StructuralPairMoments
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
    moments=structural_pair_moments(config,pair;require_fixed_intercept=spec.model.policy===:dynamic)
    demand=liquidity_demand_statistics(config)
    limit=tick_count(spec.limit,config.quantity_tick)
    quote_ticks=tick_count(spec.quote_quantity,config.quantity_tick)
    initial=leg==1 ? pair.initial_price_1 : pair.initial_price_2
    capital=spec.model.capital_coefficient*(limit*config.quantity_tick)*initial
    isfinite(capital) && (limit==0 || capital>0) || throw(ArgumentError("fixed dealer risk capital is not representable"))
    nodes,weights=innovation_scenarios(spec.model.scenario_count)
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
