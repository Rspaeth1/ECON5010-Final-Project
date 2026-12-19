# Frozen public ladders are strategy observations, not copies of live order books or trial matching states.
struct ArbitrageurLadder
    prices::Vector{Float64}
    depths::Vector{Int}
end
struct ArbitrageurExecutionEnvironment
    marks::NTuple{2,Float64}
    limits::NTuple{2,Int}
    quantity_tick::Float64
    hedge_ratio::Float64
    maximum_exposure::Float64
    bids::NTuple{2,ArbitrageurLadder}
    asks::NTuple{2,ArbitrageurLadder}
    demand::LiquidityDemandStatistics
    liquidity_before::NTuple{2,Float64}
    taker_fee::Float64
end
struct ArbitrageurLegFill
    ticks::Int
    cost::Float64
    probability::Float64
end
struct ArbitrageurJointFill
    ticks1::Int
    ticks2::Int
    cost::Float64
    probability::Float64
end

# Levels beyond the largest permitted request plus one competing request cannot affect this model.
function arbitrageur_ladder(view,side::Int,maximum_depth::Int)
    prices,depths=Float64[],Int[];remaining=maximum_depth
    for level in price_levels(view,side)
        remaining>0 || break
        depth=Int(min(level.ticks,remaining))
        push!(prices,level.price);push!(depths,depth);remaining-=depth
    end
    return ArbitrageurLadder(prices,depths)
end
function frozen_arbitrageur_environment(context::AgentContext,assets::NTuple{2,Int},marks::NTuple{2,Float64},
                                       limits::NTuple{2,Int},h::Float64,demand::LiquidityDemandStatistics,before::NTuple{2,Float64})
    all(x->isfinite(x)&&x>0,marks) || throw(ArgumentError("frozen arbitrage reference prices must be valid"))
    maxdepth=ntuple(i->Base.checked_add(2limits[i],maximum(demand.quantities)),2)
    bids=ntuple(i->arbitrageur_ladder(observed_book(context,assets[i]),1,maxdepth[i]),2)
    asks=ntuple(i->arbitrageur_ladder(observed_book(context,assets[i]),-1,maxdepth[i]),2)
    qt=context.own.quantity_tick
    exposure=min(limits[1]*qt*marks[1],limits[2]*qt*marks[2]/h)
    return ArbitrageurExecutionEnvironment(marks,limits,qt,h,exposure,bids,asks,demand,before,context.fees.taker_rate)
end

# Only the distribution of relative priority is known; no actual schedule/RNG is provided to the policy.
function arbitrageur_liquidity_before(config::RunConfig,asset::Int)
    spec=config.latency
    if haskey(spec.asset_orders,asset)
        order=spec.asset_orders[asset]
        customer=findfirst(==(Symbol("liquidity_$asset")),order);arb=findfirst(==(:arbitrageur),order)
        isnothing(customer) || isnothing(arb) || return customer<arb ? 1.0 : 0.0
        throw(ArgumentError("arbitrageur latency override omits a baseline participant"))
    end
    spec.mode===:random && return 0.5
    return findfirst(==(:liquidity),spec.group_order)<findfirst(==(:arbitrageur),spec.group_order) ? 1.0 : 0.0
end

# The immutable price bound is selected before competition; later missing depth never widens that bound.
function arbitrageur_bound_index(ladder::ArbitrageurLadder,requested::Int)
    requested>0 && !isempty(ladder.prices) || return 0
    total=0
    for i in eachindex(ladder.depths)
        total+=ladder.depths[i]
        total>=requested && return i
    end
    return length(ladder.prices)
end

# One customer reservation price admits a prefix of levels. Prefix events are nested, not independent.
function arbitrageur_competition_prefixes(environment::ArbitrageurExecutionEnvironment,leg::Int,side::Int)
    ladder=side>0 ? environment.asks[leg] : environment.bids[leg]
    isempty(ladder.prices) && return [(0,0,1.0)]
    law=environment.demand;direction=side>0 ? law.buy_probability : 1-law.buy_probability
    base=environment.liquidity_before[leg]*law.arrival_probability*direction
    survival=[liquidity_survival(side>0 ? log(p/environment.marks[leg]) : log(environment.marks[leg]/p),
        law.observation_std,law.rate) for p in ladder.prices]
    events=Tuple{Int,Int,Float64}[(0,0,1-base*first(survival))]
    for k in eachindex(survival)
        mass=base*max(0.0,survival[k]-(k==length(survival) ? 0.0 : survival[k+1]))
        mass>0 || continue
        for (quantity,probability) in zip(law.quantities,law.probabilities)
            push!(events,(k,quantity,mass*probability))
        end
    end
    abs(sum(event[3] for event in events)-1)<1e-12 || error("competing demand probability does not sum to one")
    return events
end

# Local price-priority arithmetic predicts a distribution; it never calls the live matching engine.
function arbitrageur_leg_fill_distribution(environment::ArbitrageurExecutionEnvironment,leg::Int,signed_request::Int)
    signed_request==0 && return [ArbitrageurLegFill(0,0.0,1.0)]
    side=sign(signed_request);requested=abs(signed_request)
    ladder=side>0 ? environment.asks[leg] : environment.bids[leg]
    bound=arbitrageur_bound_index(ladder,requested)
    bound==0 && return [ArbitrageurLegFill(0,0.0,1.0)]
    merged=Dict{Tuple{Int,Float64},Float64}()
    for (prefix,competing,probability) in arbitrageur_competition_prefixes(environment,leg,side)
        probability>0 || continue
        remaining=requested;consumption=competing;filled=0;cost=0.0
        for k in 1:bound
            consumed=k<=prefix ? min(consumption,ladder.depths[k]) : 0
            consumption-=consumed
            quantity=min(remaining,ladder.depths[k]-consumed)
            filled+=quantity;remaining-=quantity
            physical=quantity*environment.quantity_tick;price=ladder.prices[k]
            cost+=side*physical*(price-environment.marks[leg])+environment.taker_fee*physical*price
            remaining==0 && break
        end
        key=(side*filled,cost);merged[key]=get(merged,key,0.0)+probability
    end
    return [ArbitrageurLegFill(key[1],key[2],probability) for (key,probability) in sort!(collect(merged);by=first)]
end
function arbitrageur_joint_fills(environment::ArbitrageurExecutionEnvironment,request::NTuple{2,Int})
    first=arbitrageur_leg_fill_distribution(environment,1,request[1])
    second=arbitrageur_leg_fill_distribution(environment,2,request[2])
    return [ArbitrageurJointFill(a.ticks,b.ticks,a.cost+b.cost,a.probability*b.probability) for a in first for b in second]
end

# Both coordinates remain physical inventories. Rounding moves toward zero on each target leg.
function arbitrageur_target(environment::ArbitrageurExecutionEnvironment,z::Float64,alpha::Float64)
    monetary=-sign(z)*alpha*environment.maximum_exposure;qt=environment.quantity_tick
    first=sign(monetary)*tick_count(abs(monetary/environment.marks[1]),qt)
    second=-sign(monetary)*tick_count(abs(environment.hedge_ratio*monetary/environment.marks[2]),qt)
    return (clamp(Int(first),-environment.limits[1],environment.limits[1]),
        clamp(Int(second),-environment.limits[2],environment.limits[2]))
end

# Missing-data actions cannot add a new convergence position. Existing leg reductions and hedge repairs remain eligible.
function arbitrageur_risk_reducing(environment::ArbitrageurExecutionEnvironment,q::NTuple{2,Int},target::NTuple{2,Int})
    a=(q[1]*environment.quantity_tick*environment.marks[1],-q[2]*environment.quantity_tick*environment.marks[2]/environment.hedge_ratio)
    b=(target[1]*environment.quantity_tick*environment.marks[1],-target[2]*environment.quantity_tick*environment.marks[2]/environment.hedge_ratio)
    reductions=all(abs(target[i])<=abs(q[i]) && (target[i]==0 || sign(target[i])==sign(q[i])) for i in 1:2)
    preserves_orientation=all(q[i]==0 || target[i]==0 || sign(target[i])==sign(q[i]) for i in 1:2)
    repair=preserves_orientation && abs(b[1]-b[2])<abs(a[1]-a[2]) &&
        max(abs.(b)...)<=max(abs.(a)...)+32eps(max(abs.(a)...,1.0))
    return reductions || repair
end

# A target matters only when it changes the request that can reach visible
# liquidity. Cache each leg's quantity thresholds across inventory rows.
struct ArbitrageurActionGrid
    environment::ArbitrageurExecutionEnvironment
    buys::NTuple{2,Int}
    sells::NTuple{2,Int}
    maximum_ticks::NTuple{2,Int}
    thresholds::NTuple{2,Dict{Int,Float64}}
end
function ArbitrageurActionGrid(env::ArbitrageurExecutionEnvironment)
    return ArbitrageurActionGrid(env,ntuple(i->sum(env.asks[i].depths),2),
        ntuple(i->sum(env.bids[i].depths),2),abs.(arbitrageur_target(env,1.0,1.0)),
        (Dict{Int,Float64}(),Dict{Int,Float64}()))
end

# The venue's tick_count snaps a one-ULP rounding error. Invert the actual
# target rule so that a borderline quantity does not disappear on either leg.
function arbitrageur_threshold(grid::ArbitrageurActionGrid,leg::Int,k::Int)
    return get!(grid.thresholds[leg],k) do
        # Nonnegative Float64 bit patterns have the same order as their values.
        lo,hi=reinterpret(UInt64,0.0),reinterpret(UInt64,1.0)
        while hi-lo>1
            mid=lo+((hi-lo)>>1)
            target=arbitrageur_target(grid.environment,1.0,reinterpret(Float64,mid))
            if abs(target[leg])>=k
                hi=mid
            else
                lo=mid
            end
        end
        reinterpret(Float64,hi)
    end
end

# Uniform ranks in reachable quantity changes, including both endpoints.
# Bound work by the action budget even for large books or fractional lots.
function arbitrageur_sample_ticks!(alphas,grid,leg,lo,hi,budget)
    hi<=lo && return
    n=min(hi-lo,budget)
    for j in 0:n-1
        k=lo+1+Int(div(widemul(j,hi-lo-1),max(n-1,1)))
        push!(alphas,arbitrageur_threshold(grid,leg,k))
    end
end

function arbitrageur_action_alphas(grid::ArbitrageurActionGrid,q::NTuple{2,Int},z::Float64,
                                  spec::ArbitrageurSpec;reducing_only::Bool=false)
    # Hold is always evaluated separately before flattening (alpha=0).
    z==0 && return [0.0]
    env=grid.environment
    budget=spec.action_nodes
    alphas=Float64[]
    for leg in 1:2
        side=leg==1 ? -Int(sign(z)) : Int(sign(z))
        along=side>0 ? grid.buys[leg] : grid.sells[leg]
        opposite=side>0 ? grid.sells[leg] : grid.buys[leg]
        # In oriented coordinates the leg target increases from 0 to maximum.
        # Only (current-opposite,current+along] can change the clipped order.
        current=side*q[leg]
        limit=grid.maximum_ticks[leg]
        lo=Int(clamp(widen(current)-opposite,0,limit))
        hi=Int(clamp(widen(current)+along,0,limit))
        arbitrageur_sample_ticks!(alphas,grid,leg,lo,hi,budget)
    end
    # Admissibility with missing observations also depends on the raw target.
    # Check the original reduction candidates before collapsing equal fills.
    reducing_only && append!(alphas,range(0.0,1.0;length=budget))
    sort!(alphas)
    function executable(target)
        ntuple(i->clamp(target[i]-q[i],-grid.sells[i],grid.buys[i]),2)
    end
    previous=executable((0,0))
    result=[0.0]
    for alpha in alphas
        target=arbitrageur_target(env,z,alpha)
        reducing_only && !arbitrageur_risk_reducing(env,q,target) && continue
        request=executable(target)
        request==previous && continue
        previous=request
        request==(0,0) && continue
        q==(0,0) && (request[1]==0 || request[2]==0) && continue
        push!(result,alpha)
    end
    length(result)<=budget && return result
    # Keep flattening and the largest reachable action even at budget two.
    budget==2 && return [0.0,last(result)]
    return [0.0;[result[round(Int,i)] for i in range(2,length(result);length=budget-1)]]
end
arbitrageur_action_alphas(env::ArbitrageurExecutionEnvironment,q,z,spec;reducing_only=false)=
    arbitrageur_action_alphas(ArbitrageurActionGrid(env),q,z,spec;reducing_only)

# A no-trade action retains holdings; alpha=0 is a distinct flattening action.
function arbitrageur_action_distribution(environment::ArbitrageurExecutionEnvironment,q::NTuple{2,Int},z::Float64,
                                          alpha::Union{Nothing,Float64};reducing_only::Bool=false)
    isnothing(alpha) && return (target=q,request=(0,0),fills=[ArbitrageurJointFill(0,0,0.0,1.0)])
    target=arbitrageur_target(environment,z,alpha)
    reducing_only && !arbitrageur_risk_reducing(environment,q,target) && return nothing
    request=(target[1]-q[1],target[2]-q[2])
    fills=arbitrageur_joint_fills(environment,request)
    if q==(0,0) && target!=(0,0)
        # Missing entry depth is inadmissible; partial stochastic executions on either leg remain possible.
        all(request[i]!=0 && any(f->(i==1 ? f.ticks1 : f.ticks2)!=0,fills) for i in 1:2) || return nothing
    end
    return (target=target,request=request,fills=fills)
end

# Root intentions use ordinary independently matched TICK limits, with no simultaneous-fill guarantee.
function arbitrageur_order_plan(owner::Symbol,context::AgentContext,assets::NTuple{2,Int},
                                environment::ArbitrageurExecutionEnvironment,target::NTuple{2,Int},hold::Bool)
    messages=ExchangeMessage[]
    for i in 1:2
        asset=assets[i]
        if hold
            append!(messages,reconcile_sides(context,asset,0,0,nothing,nothing,TICK()))
            continue
        end
        request=target[i]-context.own.inventory[asset]
        side=sign(request);ladder=side>0 ? environment.asks[i] : environment.bids[i]
        index=arbitrageur_bound_index(ladder,abs(request))
        if request==0 || index==0
            append!(messages,reconcile_sides(context,asset,0,0,nothing,nothing,TICK()))
            continue
        end
        # Reconciliation applies current commitments and orders removals before additions.
        planned=reconcile_inventory(context,asset,target[i];price=ladder.prices[index],tif=TICK())
        for message in planned
            if message isa NewOrder
                order=message.order
                push!(messages,NewOrder(asset,LimitOrder(order.signed_quantity,order.price;tif=TICK(),marketable=true)))
            else
                push!(messages,message)
            end
        end
    end
    return materialize_plan(owner,messages)
end
