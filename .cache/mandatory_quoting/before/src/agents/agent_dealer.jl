# A specialist owns only static parameters, a causal scalar belief, and hypothetical continuation tables.
mutable struct Dealer <: TradingAgent
    id::Symbol
    asset::Int
    spec::DealerSpec
    horizon::Float64
    problem::DealerProblem
    belief::DealerBeliefState
    cache::DealerContinuationCache
    last_diagnostic::NamedTuple
    last_order_diagnostics::Vector{NamedTuple}
end
function Dealer(config::RunConfig,asset::Int)
    problem=DealerProblem(config,asset)
    model=problem.model
    noise=(1-model.information_precision)*model.specialist_noise_std^2+model.information_precision*model.integrated_noise_std^2
    prior=steady_filter_variance(problem.moments.process_variances[problem.leg],noise)
    belief=DealerBeliefState(log(problem.initial_price),prior,problem.moments.unconditional_drifts[problem.leg],
        -1,NaN,NaN,problem.moments.equilibrium_gap,0.0,NaN)
    original=config.dealers[asset]
    spec=DealerSpec(original.gamma,original.sigma,original.k,original.limit,original.quote_quantity,problem.model)
    return Dealer(Symbol("dealer_$asset"),asset,spec,config.dealer_horizon,problem,belief,
        DealerContinuationCache(),NamedTuple(),NamedTuple[])
end
agent_group(::Dealer)=:dealer
agent_assets(agent::Dealer,::Int)=agent.asset:agent.asset
agent_limit(agent::Dealer)=agent.spec.limit
policy_label(agent::Dealer)=agent.spec.model.policy===:dynamic ? "Dealer (finite-horizon dynamic programming)" : "Dealer (legacy AS benchmark)"

# Optimize one common action before execution. The root uses the frozen public midpoint and book.
function dealer_root_quotes(agent::Dealer,q::Int;context::Union{Nothing,AgentContext}=nothing)
    problem,state=agent.problem,agent.belief
    if problem.limit==0 || problem.quote_ticks==0
        return (bid=nothing,ask=nothing,value=0.0,baseline=0.0,bid_value=0.0,ask_value=0.0,
            bid_fill_probability=NaN,ask_fill_probability=NaN,quote_expansions=0,
            boundary=false,retention=(Set{Int}(),Set{Tuple{Int,Float64}}(),NamedTuple[]))
    end
    midpoint=isfinite(state.own_midpoint) ? state.own_midpoint : exp(state.log_price)
    retention=isnothing(context) ? (Set{Int}(),Set{Tuple{Int,Float64}}(),NamedTuple[]) :
        dealer_order_probabilities(context,problem,agent.asset,state.deviation,midpoint)
    excluded=isnothing(context) ? () : Tuple(order.id for order in context.own.orders)
    bbo=isnothing(context) ? Quote(NaN,NaN) : best_bid_ask(observed_book(context,agent.asset))
    probability_cache=Dict{Tuple{Int,Float64},Float64}()
    bid_capacity=min(problem.quote_ticks,capacity_room(q,0,0,problem.limit,1))
    ask_capacity=min(problem.quote_ticks,capacity_room(q,0,0,problem.limit,-1))
    result=nothing
    for expansion in 0:3
        bids,asks=dealer_quote_candidates(problem,state.log_price,state.deviation,problem.horizon;
            public_midpoint=midpoint,span_multiplier=2.0^expansion)
        # Root cash states must fit even when observed public prices are displaced from filtered value.
        wealth_extent=1.2
        for node in problem.nodes
            S=exp(state.log_price+sqrt(state.variance)*node)
            for (side,prices,capacity) in ((1,bids,bid_capacity),(-1,asks,ask_capacity)),p in prices
                gain=capacity*problem.quantity_tick*(side>0 ? S-(1+problem.maker_fee)*p : (1-problem.maker_fee)*p-S)/problem.capital
                wealth_extent=max(wealth_extent,abs(gain)+0.05)
            end
        end
        table=dealer_continuation!(agent.cache,problem,q,state.log_price,state.deviation,state.variance;wealth_extent)
        baseline,bv,av=dealer_root_marginals(problem,table,q,state.log_price,state.variance,state.deviation,midpoint,bids,asks;
            bid_capacity,ask_capacity)
        for (side,prices,values,capacity) in ((1,bids,bv,bid_capacity),(-1,asks,av,ask_capacity))
            for i in eachindex(prices)
                price=prices[i]
                passive=side>0 ? (!isfinite(bbo.ask) || price<bbo.ask) : (!isfinite(bbo.bid) || price>bbo.bid)
                if capacity==0 || !passive || (side,price) in retention[2]
                    values[i]=-Inf
                    continue
                end
                probability=get!(probability_cache,(side,price)) do
                    ahead=isnothing(context) ? 0 : dealer_queue_ahead(context,agent.asset,side,price;exclude_ids=excluded)
                    dealer_cumulative_fill_probability(problem,side,price,midpoint,state.deviation,ahead)
                end
                probability>=problem.model.minimum_fill_probability || (values[i]=-Inf)
            end
        end
        ib,ia,increment=dealer_best_pair(bids,bv,asks,av)
        bid,ask=ib==0 ? nothing : bids[ib],ia==0 ? nothing : asks[ia]
        boundary=(ib>0 && (ib==1 || ib==length(bids))) || (ia>0 && (ia==1 || ia==length(asks)))
        result=(bid=bid,ask=ask,value=baseline+increment,baseline=baseline,
            bid_value=ib==0 ? 0.0 : bv[ib],ask_value=ia==0 ? 0.0 : av[ia],
            bid_fill_probability=ib==0 ? NaN : probability_cache[(1,bid)],
            ask_fill_probability=ia==0 ? NaN : probability_cache[(-1,ask)],
            quote_expansions=expansion,boundary=boundary,retention=retention)
        !boundary && return result
    end
    return result
end

# The public tick's observation is filtered once; all actions and cancellations are materialized now.
function agent_plan(agent::Dealer,context::AgentContext)
    update_dealer_belief!(agent.belief,agent.problem,context,agent.asset)
    agent.spec.model.policy===:legacy_as && return legacy_dealer_plan(agent,context)
    started=time_ns()
    q=context.own.inventory[agent.asset]
    result=dealer_root_quotes(agent,q;context)
    optimized=time_ns()
    midpoint=isfinite(agent.belief.own_midpoint) ? agent.belief.own_midpoint : exp(agent.belief.log_price)
    messages,order_diagnostics=dealer_reconcile(context,agent.problem,agent.asset,result.bid,result.ask,
        agent.belief.deviation,midpoint,result.retention)
    reconciled=time_ns()
    agent.last_order_diagnostics=order_diagnostics
    agent.last_diagnostic=(time=context.time,agent=agent.id,asset=agent.asset,
        inventory=q*agent.problem.quantity_tick,risk_capital=agent.problem.capital,
        noisy_log_observation=agent.belief.observation,filtered_reference=exp(agent.belief.log_price),
        posterior_log_variance=agent.belief.variance,estimated_gap=agent.belief.gap,
        predicted_log_return=agent.belief.previous_drift,process_variance=agent.problem.moments.process_variances[agent.problem.leg],
        bid=isnothing(result.bid) ? NaN : result.bid,ask=isnothing(result.ask) ? NaN : result.ask,
        expected_utility=result.value,no_fill_value=result.baseline,bid_marginal=result.bid_value,ask_marginal=result.ask_value,
        bid_fill_probability=result.bid_fill_probability,ask_fill_probability=result.ask_fill_probability,
        desired_quote_quantity=agent.spec.quote_quantity,feasible_bid_quantity=min(agent.problem.quote_ticks,
            capacity_room(q,0,0,agent.problem.limit,1))*agent.problem.quantity_tick,
        feasible_ask_quantity=min(agent.problem.quote_ticks,capacity_room(q,0,0,agent.problem.limit,-1))*agent.problem.quantity_tick,
        quote_grid_boundary=result.boundary,quote_range_expansions=result.quote_expansions,
        boundary_expansions=agent.cache.boundary_expansions,
        cache_hits=agent.cache.hits,cache_misses=agent.cache.misses,
        optimization_seconds=(optimized-started)/1e9,reconciliation_seconds=(reconciled-optimized)/1e9,
        solver_seconds=(reconciled-started)/1e9)
    return materialize_plan(agent.id,messages)
end
bootstrap_plan(agent::Dealer,context::AgentContext)=agent_plan(agent,context)

# Closing marks use the frozen belief and actual closing inventory. No true latent price or new observation enters.
function dealer_indication(agent::Dealer,inventory_ticks::Int,quantity_tick::Float64,price_tick::Float64)
    if agent.spec.model.policy===:legacy_as
        quotes=legacy_as_quote(agent.spec,LegacyASObservation(exp(agent.belief.log_price),inventory_ticks*quantity_tick),agent.horizon)
        midpoint=quotes.bid/2+quotes.ask/2
    else
        quotes=dealer_root_quotes(agent,inventory_ticks)
        midpoint=isnothing(quotes.bid) ? (isnothing(quotes.ask) ? exp(agent.belief.log_price) : quotes.ask) :
            (isnothing(quotes.ask) ? quotes.bid : quotes.bid/2+quotes.ask/2)
    end
    isfinite(midpoint) || throw(ArgumentError("nonfinite dealer indication"))
    return (midpoint=max(price_tick,midpoint),boundary_adjusted=midpoint<price_tick)
end
