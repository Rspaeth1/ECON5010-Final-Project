# Queue-ahead estimates use public price/priority records, including explicitly requested own orders.
# The static approximation deliberately omits future replenishment and depletion.
function dealer_queue_ahead(context::AgentContext,asset::Int,side::Int,price::Float64;
                            order::Union{Nothing,OwnOrder}=nothing,exclude_ids=(),reductions=Dict{Int,Int}())
    ahead=0
    priority=isnothing(order) ? nothing : something(order.resting_priority,(order.time,order.rank,order.sequence))
    for other in visible_orders(observed_book(context,asset;include_own=true),side)
        other.id in exclude_ids && continue
        !isnothing(order) && other.id==order.id && continue
        better=side>0 ? other.price>price : other.price<price
        earlier=other.price==price && (isnothing(priority) || (other.time,other.rank,other.sequence)<priority)
        better || earlier || continue
        ahead=Base.checked_add(ahead,max(0,other.quantity-get(reductions,other.id,0)))
    end
    return ahead
end

# Only the scalar probability is reusable. Queue priority, retained quantities and
# eligibility must still be evaluated against the current book for every decision.
mutable struct DealerFillCache
    problem::DealerProblem
    time::Int
    values::Dict{Tuple{Int,Float64,Float64,Float64,Int,Int,Float64},Float64}
end
DealerFillCache(problem::DealerProblem)=DealerFillCache(problem,-1,Dict{Tuple{Int,Float64,Float64,Float64,Int,Int,Float64},Float64}())

# Estimate a replacement after the same read-only retention calculation used by final reconciliation.
# Only eligible quantity at this exact price can cover the candidate without a new queue entry.
struct DealerQuoteFillEstimate
    probability::Float64
    queue_ahead::Int
    replacement_ticks::Int
    covered_by_resting::Bool
end
function dealer_quote_fill_estimate(context,problem::DealerProblem,asset::Int,side::Int,target::Int,price::Float64,
                                    midpoint::Float64,deviation::Float64,retention,own_ids,old_probabilities,posterior_variance::Float64=0.0;
                                    fill_cache=nothing)
    if isnothing(context)
        probability=dealer_cumulative_fill_probability(problem,side,price,midpoint,deviation,0;posterior_variance,fill_cache)
        return DealerQuoteFillEstimate(probability,0,target,false)
    end
    orders,quantities=retained_side_orders(context,asset,side,target,price,GTC();
                                           retain_order_ids=retention[1],exact_price=true)
    retained=sum(quantities)
    ahead=dealer_queue_ahead(context,asset,side,price;exclude_ids=own_ids)
    minimum_old_probability=1.0
    for (order,quantity) in zip(orders,quantities)
        quantity>0 || continue
        !isnothing(order.resting_priority) && order.price==price && (ahead+=quantity)
        minimum_old_probability=min(minimum_old_probability,old_probabilities[order.id])
    end
    covered=retained>=target
    probability=covered ? minimum_old_probability : dealer_cumulative_fill_probability(problem,side,price,midpoint,deviation,ahead;posterior_variance,fill_cache)
    return DealerQuoteFillEstimate(probability,ahead,max(0,target-retained),covered)
end

# Conflict searches add nearby public/retained price ticks and the most competitive passive touch.
# Existing numerical candidates remain available; this refines the price action set without changing utility.
function dealer_adapt_quote_candidates!(bids,asks,problem::DealerProblem,asset::Int,midpoint::Float64,bbo::Quote,context)
    step=problem.price_tick
    center=max(1,tick_count(midpoint,step))
    for ticks in max(1,center-2):center+2
        push!(bids,ticks*step);push!(asks,ticks*step)
    end
    if isfinite(bbo.ask)
        ticks=max(1,canonical_ticks(bbo.ask,step)-1)
        # Also search in front of an external ask queue, with room for a nonlocked own bid.
        push!(asks,ticks*step)
        for candidate in max(1,ticks-1):ticks
            push!(bids,candidate*step)
        end
    end
    if isfinite(bbo.bid)
        ticks=Base.checked_add(canonical_ticks(bbo.bid,step),1)
        # A one-sided external book can be far from the cached midpoint. Search its queue front.
        push!(bids,ticks*step)
        for candidate in ticks:Base.checked_add(ticks,1)
            push!(asks,candidate*step)
        end
    end
    if !isnothing(context)
        for order in context.own.orders
            order.asset==asset || continue
            isnothing(order.price) && continue
            ticks=canonical_ticks(order.price,step)
            for candidate in max(1,ticks-1):ticks+1
                order.side>0 ? push!(bids,candidate*step) : push!(asks,candidate*step)
            end
        end
    end
    sort!(unique!(bids));sort!(unique!(asks))
    return nothing
end

# Relax an unattainable side's threshold without discarding the other side's still-feasible criterion.
# Jointly incompatible eligibility falls back to utility maximization over the original price constraints.
function dealer_threshold_fallback_pair(bids,bid_values,qualified_bids,asks,ask_values,qualified_asks;
                                        bid_required::Bool,ask_required::Bool,maker_fee::Float64=0.0)
    bid_unattainable=bid_required && !any(isfinite,qualified_bids)
    ask_unattainable=ask_required && !any(isfinite,qualified_asks)
    if bid_unattainable || ask_unattainable
        selected=dealer_best_pair(bids,bid_unattainable ? bid_values : qualified_bids,
            asks,ask_unattainable ? ask_values : qualified_asks;bid_required,ask_required,maker_fee)
        isfinite(selected[3]) && return selected
    end
    return dealer_best_pair(bids,bid_values,asks,ask_values;bid_required,ask_required,maker_fee)
end

# One-period positive-fill probability uses the full quantity law, not the mean requested size.
function dealer_demand_tail_probability(law::LiquidityDemandStatistics,ahead::Int)
    probability=0.0
    for i in eachindex(law.quantities)
        law.quantities[i]>ahead && (probability+=law.probabilities[i])
    end
    return probability
end
function dealer_positive_fill_probability(problem::DealerProblem,side::Int,distance::Float64,ahead::Int)
    tail=dealer_demand_tail_probability(problem.demand,ahead)
    direction=side>0 ? 1-problem.demand.buy_probability : problem.demand.buy_probability
    return problem.demand.arrival_probability*direction*liquidity_survival(distance,problem.demand.observation_std,problem.demand.rate)*tail
end

# Distance support expands backward by the finite return support. No dense transition matrix is built.
function dealer_cumulative_fill_probability(problem::DealerProblem,side::Int,price::Float64,midpoint::Float64,
                                             deviation::Float64,ahead::Int=0;horizon::Int=problem.horizon,posterior_variance::Float64=0.0,
                                             fill_cache::Union{Nothing,DealerFillCache}=nothing)
    if !isnothing(fill_cache) && fill_cache.problem===problem
        # Cache the full posterior integral only. Tick zero can have different
        # midpoint and deviation at bootstrap and ordinary planning.
        key=(side,price,midpoint,deviation,ahead,horizon,posterior_variance)
        return get!(fill_cache.values,key) do
            dealer_cumulative_fill_probability(problem,side,price,midpoint,deviation,ahead;horizon,posterior_variance)
        end
    end
    horizon>=0 || throw(ArgumentError("negative fill horizon"))
    horizon==0 && return 0.0
    price>0 && midpoint>0 || return 0.0
    if posterior_variance>0 && problem.demand.valuation_model===:fundamental
        return sum(problem.weights[k]*dealer_cumulative_fill_probability(problem,side,price,
            midpoint*exp(sqrt(posterior_variance)*problem.nodes[k]),deviation,ahead;horizon) for k in eachindex(problem.nodes))
    end
    ahead>=maximum(problem.demand.quantities) && return 0.0
    distance=side>0 ? log(midpoint/price) : log(price/midpoint)
    mu=problem.moments.unconditional_drifts[problem.leg]
    correction=problem.moments.correction_coefficients[problem.leg]*problem.moments.integrated_decay
    sigma=sqrt(problem.moments.process_variances[problem.leg])
    if sigma==0 && mu==0 && correction*deviation==0
        probability=dealer_positive_fill_probability(problem,side,distance,ahead)
        return -expm1(horizon*log1p(-probability))
    end
    theta=max(inv(problem.demand.rate),problem.demand.observation_std,eps())
    direction=side>0 ? 1-problem.demand.buy_probability : problem.demand.buy_probability
    base_probability=problem.demand.arrival_probability*direction*dealer_demand_tail_probability(problem.demand,ahead)
    rootextent=abs(distance)+4theta
    support=abs(mu)+abs(correction*deviation)+sigma*maximum(abs,problem.nodes)
    previous_grid=Float64[]
    previous=Float64[]
    for remaining in 1:horizon
        stage=horizon-remaining
        extent=rootextent+stage*support+64eps(max(rootextent,1.0))
        grid=theta.*sinh.(range(asinh(-extent/theta),asinh(extent/theta);length=problem.model.distance_nodes))
        interior=2:length(grid)-1
        grid[interior[argmin(abs.(grid[interior].-distance))]]=distance
        sort!(grid)
        survival=similar(grid)
        mean=mu+correction*deviation*problem.moments.phi^stage
        for i in eachindex(grid)
            expected=1.0
            if remaining>1
                expected=0.0
                for k in eachindex(problem.nodes)
                    next_distance=grid[i]+side*(mean+sigma*problem.nodes[k])
                    index,weight=dealer_grid_bracket(previous_grid,next_distance)
                    expected+=problem.weights[k]*((1-weight)*previous[index]+weight*previous[index+1])
                end
            end
            survival[i]=(1-base_probability*liquidity_survival(grid[i],problem.demand.observation_std,problem.demand.rate))*expected
        end
        previous_grid,previous=grid,survival
    end
    index,weight=dealer_grid_bracket(previous_grid,distance)
    return clamp(1-((1-weight)*previous[index]+weight*previous[index+1]),0.0,1.0)
end

# Filter candidate orders at the frozen cutoff, then use the shared target/commitment reconciler.
function dealer_order_probabilities(context::AgentContext,problem::DealerProblem,asset::Int,deviation::Float64,midpoint::Float64;
                                    posterior_variance::Float64=0.0,fill_cache=nothing)
    eligible=Set{Int}()
    low_prices=Set{Tuple{Int,Float64}}()
    diagnostics=NamedTuple[]
    for order in context.own.orders
        order.asset==asset && !isnothing(order.price) || continue
        ahead=dealer_queue_ahead(context,asset,order.side,order.price;order)
        probability=dealer_cumulative_fill_probability(problem,order.side,order.price,midpoint,deviation,ahead;posterior_variance,fill_cache)
        allowed=probability>=problem.model.minimum_fill_probability
        allowed ? push!(eligible,order.id) : push!(low_prices,(order.side,order.price))
        push!(diagnostics,(order_id=order.id,side=order.side,price=order.price,queue_ahead=ahead,
            cumulative_fill_probability=probability,reason=allowed ? :eligible : :low_fill_probability))
    end
    return eligible,low_prices,diagnostics
end

# Reconcile compulsory side targets; an unavoidable probability conflict cannot suppress their replacements.
function dealer_reconcile(context::AgentContext,problem::DealerProblem,asset::Int,bid,ask,deviation::Float64,midpoint::Float64,retention;
                          threshold_conflicts::Tuple{Bool,Bool}=(false,false),posterior_variance::Float64=0.0,fill_cache=nothing)
    !isnothing(bid) && !isnothing(ask) && !dealer_pair_feasible(bid,ask,dealer_spread_fee(problem)) &&
        throw(ArgumentError("dealer desired pair violates the rounded maker-fee spread"))
    eligible,low_prices,diagnostics=retention
    bid_target=min(problem.quote_ticks,capacity_room(context.own.inventory[asset],0,0,problem.limit,1))
    ask_target=min(problem.quote_ticks,capacity_room(context.own.inventory[asset],0,0,problem.limit,-1))
    bid_target>0 && isnothing(bid) && throw(ArgumentError("inventory-feasible specialist bid is mandatory"))
    ask_target>0 && isnothing(ask) && throw(ArgumentError("inventory-feasible specialist ask is mandatory"))
    # An unavoidable threshold conflict may keep an identical old quote, preserving its queue priority.
    # Cancel/recreate would satisfy neither probability nor quantity any better.
    keep=copy(eligible)
    for order in context.own.orders
        order.asset==asset && order.tif isa GTC || continue
        price=order.side>0 ? bid : ask
        conflict=threshold_conflicts[order.side>0 ? 1 : 2]
        conflict && order.price==price && order.kind===:limit && push!(keep,order.id)
    end
    messages=reconcile_sides(context,asset,bid_target,ask_target,bid,ask,GTC();
                             retain_order_ids=keep,exact_price=true)
    removed=Set(message.order_id for message in messages if message isa CancelOrder)
    reductions=Dict(message.order_id=>message.ticks_to_remove for message in messages if message isa ReduceOrder)
    for i in eachindex(diagnostics)
        row=diagnostics[i]
        action=row.order_id in removed ? :cancel : haskey(reductions,row.order_id) ? :reduce : :retain
        desired=row.side>0 ? bid : ask
        reason=action===:retain ? :none : row.reason===:low_fill_probability ? :low_fill_probability :
            isnothing(desired) ? :no_desired_side : action===:reduce ? :excess_quantity : :economic_price_or_lifetime
        conflict=row.reason===:low_fill_probability && action===:retain
        diagnostics[i]=merge(row,(action=action,cancel_reason=reason,threshold_conflict=conflict))
    end
    retained=ExchangeMessage[]
    for message in messages
        if message isa NewOrder
            side=message.order.signed_quantity>0 ? 1 : -1
            ahead=dealer_queue_ahead(context,asset,side,message.order.price;exclude_ids=removed,reductions)
            probability=dealer_cumulative_fill_probability(problem,side,message.order.price,midpoint,deviation,ahead;posterior_variance,fill_cache)
            if (side,message.order.price) in low_prices || probability<problem.model.minimum_fill_probability
                push!(diagnostics,(order_id=0,side=side,price=message.order.price,queue_ahead=ahead,
                    cumulative_fill_probability=probability,reason=:mandatory_threshold_conflict,
                    action=:submit_replacement,cancel_reason=:none,threshold_conflict=true))
            end
        end
        push!(retained,message)
    end
    return retained,diagnostics
end
