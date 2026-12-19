# A specialist owns only static parameters, a causal scalar belief, and hypothetical continuation tables.
mutable struct Dealer <: TradingAgent
    id::Symbol
    asset::Int
    spec::DealerSpec
    horizon::Float64
    problem::DealerProblem
    belief::DealerBeliefState
    cache::DealerContinuationCache
    fill_cache::DealerFillCache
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
        DealerContinuationCache(),DealerFillCache(problem),NamedTuple(),NamedTuple[])
end
agent_group(::Dealer)=:dealer
agent_assets(agent::Dealer,::Int)=agent.asset:agent.asset
agent_limit(agent::Dealer)=agent.spec.limit
policy_label(agent::Dealer)=agent.spec.model.policy===:dynamic ? "Dealer (finite-horizon CARA dynamic programming)" : "Dealer (legacy AS benchmark)"

# Evaluate all root prices against one continuation table with explicit price/posterior domains.
function dealer_root_candidate_integrals(agent::Dealer,q::Int,midpoint::Float64,bids,asks,bid_capacity::Int,ask_capacity::Int)
    problem,state=agent.problem,agent.belief
    table=dealer_continuation!(agent.cache,problem,q,state.log_price,state.deviation,state.variance)
    return dealer_action_integrals(problem,table,q,state.log_price,state.variance,state.deviation,midpoint,bids,asks;
        bid_capacity,ask_capacity)
end

# The live customer valuation is latent; screening uses the dealer's posterior, not the customer's signal.
function dealer_demand_valuation(agent::Dealer)
    agent.problem.demand.valuation_model===:fundamental && return exp(agent.belief.log_price)
    return isfinite(agent.belief.own_midpoint) ? agent.belief.own_midpoint : exp(agent.belief.log_price)
end

# Every inventory-feasible side is compulsory. Probability eligibility is relaxed only after grid searches fail.
function dealer_root_quotes(agent::Dealer,q::Int;context::Union{Nothing,AgentContext}=nothing)
    problem,state=agent.problem,agent.belief
    empty_retention=(Set{Int}(),Set{Tuple{Int,Float64}}(),NamedTuple[])
    if problem.limit==0
        return (bid=nothing,ask=nothing,value=0.0,baseline=0.0,bid_value=0.0,ask_value=0.0,
            bid_fill_probability=NaN,ask_fill_probability=NaN,quote_expansions=0,boundary=false,
            bid_threshold_conflict=false,ask_threshold_conflict=false,retention=empty_retention,utility=0.0,log_loss=0.0,
            predicted_model_inventory_change=0.0,predicted_model_bid_probability=0.0,predicted_model_ask_probability=0.0)
    end
    problem.quote_ticks>0 || throw(ArgumentError("mandatory specialist quote quantity must be positive"))
    fill_cache=agent.fill_cache
    if fill_cache.time!=state.time || fill_cache.problem!==problem
        empty!(fill_cache.values)
        fill_cache.problem=problem
        fill_cache.time=state.time
    end
    midpoint=dealer_demand_valuation(agent)
    retention=isnothing(context) ? empty_retention :
        dealer_order_probabilities(context,problem,agent.asset,state.deviation,midpoint;posterior_variance=state.variance,fill_cache)
    own_ids=isnothing(context) ? () : Tuple(order.id for order in context.own.orders)
    old_probabilities=Dict(row.order_id=>row.cumulative_fill_probability for row in retention[3])
    bbo=isnothing(context) ? Quote(NaN,NaN) : best_bid_ask(observed_book(context,agent.asset))
    bid_capacity=min(problem.quote_ticks,capacity_room(q,0,0,problem.limit,1))
    ask_capacity=min(problem.quote_ticks,capacity_room(q,0,0,problem.limit,-1))
    bid_required,ask_required=bid_capacity>0,ask_capacity>0
    estimates=Dict{Tuple{Int,Float64},DealerQuoteFillEstimate}()
    bids,asks=Float64[],Float64[]
    result=nothing
    for expansion in 0:3
        new_bids,new_asks=dealer_quote_candidates(problem,state.log_price,state.deviation,problem.horizon;
            public_midpoint=midpoint,span_multiplier=2.0^expansion)
        append!(bids,new_bids);append!(asks,new_asks)
        sort!(unique!(bids));sort!(unique!(asks))
        for refinement in 0:1
            refinement==1 && dealer_adapt_quote_candidates!(bids,asks,problem,agent.asset,midpoint,bbo,context)
            dealer_fee_candidates!(bids,asks,problem)
            integrals=dealer_root_candidate_integrals(agent,q,midpoint,bids,asks,bid_capacity,ask_capacity)
            bv,av=copy(integrals.bid_values),copy(integrals.ask_values)
            qualified_bids,qualified_asks=copy(bv),copy(av)
            for (side,prices,values,qualified,capacity) in ((1,bids,bv,qualified_bids,bid_capacity),(-1,asks,av,qualified_asks,ask_capacity))
                for i in eachindex(prices)
                    price=prices[i]
                    passive=side>0 ? (!isfinite(bbo.ask) || price<bbo.ask) :
                        (!isfinite(bbo.bid) || price>bbo.bid)
                    if capacity==0 || !passive
                        values[i]=-Inf;qualified[i]=-Inf
                        continue
                    end
                    estimate=get!(estimates,(side,price)) do
                        dealer_quote_fill_estimate(context,problem,agent.asset,side,capacity,price,midpoint,
                            state.deviation,retention,own_ids,old_probabilities,state.variance;fill_cache)
                    end
                    eligible=estimate.covered_by_resting || estimate.probability>=problem.model.minimum_fill_probability && (side,price) ∉ retention[2]
                    eligible || (qualified[i]=-Inf)
                end
            end
            ib,ia,increment=dealer_best_pair(bids,qualified_bids,asks,qualified_asks;bid_required,ask_required,maker_fee=dealer_spread_fee(problem))
            qualified=isfinite(increment)
            if !qualified
                refinement==0 && continue
                # Both sides remain required even if every admissible increment is negative or unlikely.
                ib,ia,increment=dealer_threshold_fallback_pair(bids,bv,qualified_bids,asks,av,qualified_asks;
                    bid_required,ask_required,maker_fee=dealer_spread_fee(problem))
                isfinite(increment) || throw(ArgumentError("no representable joint mandatory specialist quote pair"))
            end
            loss=dealer_pair_log_loss(integrals,ib,ia)
            baseline_log=log_weighted_sum(integrals.base,integrals.weights)
            bid,ask=ib==0 ? nothing : bids[ib],ia==0 ? nothing : asks[ia]
            bid_estimate=ib==0 ? DealerQuoteFillEstimate(NaN,0,0,false) : estimates[(1,bid)]
            ask_estimate=ia==0 ? DealerQuoteFillEstimate(NaN,0,0,false) : estimates[(-1,ask)]
            bid_conflict=bid_required && !bid_estimate.covered_by_resting &&
                (bid_estimate.probability<problem.model.minimum_fill_probability || (1,bid) in retention[2])
            ask_conflict=ask_required && !ask_estimate.covered_by_resting &&
                (ask_estimate.probability<problem.model.minimum_fill_probability || (-1,ask) in retention[2])
            boundary=(ib>0 && (ib==1 || ib==length(bids))) || (ia>0 && (ia==1 || ia==length(asks)))
            result=(bid=bid,ask=ask,value=-problem.capital*loss,baseline=-problem.capital*baseline_log,
                utility=-expm1(loss),log_loss=loss,
                bid_value=ib==0 ? 0.0 : integrals.bid_values[ib]*exp(integrals.pivot),
                ask_value=ia==0 ? 0.0 : integrals.ask_values[ia]*exp(integrals.pivot),
                bid_fill_probability=bid_estimate.probability,ask_fill_probability=ask_estimate.probability,
                quote_expansions=expansion,boundary=boundary,bid_threshold_conflict=bid_conflict,
                ask_threshold_conflict=ask_conflict,retention=retention)
            pb=ib==0 ? 0.0 : sum(integrals.weights[l]*integrals.lb[l,ib] for l in eachindex(integrals.weights))
            pa=ia==0 ? 0.0 : sum(integrals.weights[l]*integrals.la[l,ia] for l in eachindex(integrals.weights))
            eb=sum(min(v,bid_capacity)*rho for (v,rho) in zip(problem.demand.quantities,problem.demand.probabilities))
            ea=sum(min(v,ask_capacity)*rho for (v,rho) in zip(problem.demand.quantities,problem.demand.probabilities))
            result=merge(result,(predicted_model_inventory_change=(pb*eb-pa*ea)*problem.quantity_tick,
                predicted_model_bid_probability=pb,predicted_model_ask_probability=pa))
            qualified && (!boundary || expansion==3) && return result
            break
        end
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
    midpoint=dealer_demand_valuation(agent)
    messages,order_diagnostics=dealer_reconcile(context,agent.problem,agent.asset,result.bid,result.ask,
        agent.belief.deviation,midpoint,result.retention;
        threshold_conflicts=(result.bid_threshold_conflict,result.ask_threshold_conflict),posterior_variance=agent.belief.variance,
        fill_cache=agent.fill_cache)
    reconciled=time_ns()
    agent.last_order_diagnostics=order_diagnostics
    agent.last_diagnostic=(time=context.time,agent=agent.id,asset=agent.asset,
        inventory=q*agent.problem.quantity_tick,risk_capital=agent.problem.capital,
        noisy_log_observation=agent.belief.observation,filtered_reference=exp(agent.belief.log_price),
        posterior_log_variance=agent.belief.variance,estimated_gap=agent.belief.gap,
        predicted_log_return=agent.belief.previous_drift,process_variance=agent.problem.moments.process_variances[agent.problem.leg],
        bid=isnothing(result.bid) ? NaN : result.bid,ask=isnothing(result.ask) ? NaN : result.ask,
        expected_utility=result.utility,certainty_equivalent=result.value,
        no_fill_value=agent.problem.capital>0 ? -expm1(-result.baseline/agent.problem.capital) : 0.0,no_fill_certainty_equivalent=result.baseline,
        bid_marginal=result.bid_value,ask_marginal=result.ask_value,
        predicted_model_inventory_change=result.predicted_model_inventory_change,
        predicted_model_bid_probability=result.predicted_model_bid_probability,
        predicted_model_ask_probability=result.predicted_model_ask_probability,
        fee_adjusted_desired_spread=isnothing(result.bid) || isnothing(result.ask) ? NaN :
            (1-agent.problem.maker_fee)*result.ask-(1+agent.problem.maker_fee)*result.bid,
        bid_fill_probability=result.bid_fill_probability,ask_fill_probability=result.ask_fill_probability,
        bid_threshold_conflict=result.bid_threshold_conflict || any(row->row.side>0 && row.threshold_conflict,order_diagnostics),
        ask_threshold_conflict=result.ask_threshold_conflict || any(row->row.side<0 && row.threshold_conflict,order_diagnostics),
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
