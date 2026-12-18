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
    return problem.demand.arrival_probability*direction*exp(-max(0.0,distance)/problem.demand.tolerance_mean)*tail
end

# Distance support expands backward by the finite return support. No dense transition matrix is built.
function dealer_cumulative_fill_probability(problem::DealerProblem,side::Int,price::Float64,midpoint::Float64,
                                             deviation::Float64,ahead::Int=0;horizon::Int=problem.horizon)
    horizon>=0 || throw(ArgumentError("negative fill horizon"))
    horizon==0 && return 0.0
    price>0 && midpoint>0 || return 0.0
    ahead>=maximum(problem.demand.quantities) && return 0.0
    distance=side>0 ? log(midpoint/price) : log(price/midpoint)
    mu=problem.moments.unconditional_drifts[problem.leg]
    correction=problem.moments.correction_coefficients[problem.leg]*problem.moments.integrated_decay
    sigma=sqrt(problem.moments.process_variances[problem.leg])
    if sigma==0 && mu==0 && correction*deviation==0
        probability=dealer_positive_fill_probability(problem,side,distance,ahead)
        return -expm1(horizon*log1p(-probability))
    end
    theta=problem.demand.tolerance_mean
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
            survival[i]=(1-base_probability*exp(-max(0.0,grid[i])/theta))*expected
        end
        previous_grid,previous=grid,survival
    end
    index,weight=dealer_grid_bracket(previous_grid,distance)
    return clamp(1-((1-weight)*previous[index]+weight*previous[index+1]),0.0,1.0)
end

# Filter candidate orders at the frozen cutoff, then use the shared target/commitment reconciler.
function dealer_order_probabilities(context::AgentContext,problem::DealerProblem,asset::Int,deviation::Float64,midpoint::Float64)
    eligible=Set{Int}()
    low_prices=Set{Tuple{Int,Float64}}()
    diagnostics=NamedTuple[]
    for order in context.own.orders
        order.asset==asset && !isnothing(order.price) || continue
        ahead=dealer_queue_ahead(context,asset,order.side,order.price;order)
        probability=dealer_cumulative_fill_probability(problem,order.side,order.price,midpoint,deviation,ahead)
        allowed=probability>=problem.model.minimum_fill_probability
        allowed ? push!(eligible,order.id) : push!(low_prices,(order.side,order.price))
        push!(diagnostics,(order_id=order.id,side=order.side,price=order.price,queue_ahead=ahead,
            cumulative_fill_probability=probability,reason=allowed ? :eligible : :low_fill_probability))
    end
    return eligible,low_prices,diagnostics
end

# Existing low-probability orders are removed even when economically favorable; replacement uses the same test.
function dealer_reconcile(context::AgentContext,problem::DealerProblem,asset::Int,bid,ask,deviation::Float64,midpoint::Float64,retention)
    eligible,low_prices,diagnostics=retention
    messages=reconcile_sides(context,asset,isnothing(bid) ? 0 : problem.quote_ticks,
        isnothing(ask) ? 0 : problem.quote_ticks,bid,ask,GTC();retain_order_ids=eligible)
    removed=Set(message.order_id for message in messages if message isa CancelOrder)
    reductions=Dict(message.order_id=>message.ticks_to_remove for message in messages if message isa ReduceOrder)
    for i in eachindex(diagnostics)
        row=diagnostics[i]
        action=row.order_id in removed ? :cancel : haskey(reductions,row.order_id) ? :reduce : :retain
        desired=row.side>0 ? bid : ask
        reason=action===:retain ? :none : row.reason===:low_fill_probability ? :low_fill_probability :
            isnothing(desired) ? :no_desired_side : action===:reduce ? :excess_quantity : :economic_price_or_lifetime
        diagnostics[i]=merge(row,(action=action,cancel_reason=reason))
    end
    retained=ExchangeMessage[]
    for message in messages
        if message isa NewOrder
            side=message.order.signed_quantity>0 ? 1 : -1
            ahead=dealer_queue_ahead(context,asset,side,message.order.price;exclude_ids=removed,reductions)
            probability=dealer_cumulative_fill_probability(problem,side,message.order.price,midpoint,deviation,ahead)
            if (side,message.order.price) in low_prices || probability<problem.model.minimum_fill_probability
                push!(diagnostics,(order_id=0,side=side,price=message.order.price,queue_ahead=ahead,
                    cumulative_fill_probability=probability,reason=:replacement_below_fill_threshold,
                    action=:omit_replacement,cancel_reason=:low_fill_probability))
                continue
            end
        end
        push!(retained,message)
    end
    return retained,diagnostics
end
