# Prospective wealth utility is defined on the entire real line, with a concave tangent below epsilon.
function dealer_utility(wealth::Float64,epsilon::Float64)
    return wealth>=epsilon ? log(wealth) : log(epsilon)+(wealth-epsilon)/epsilon
end
dealer_utility_derivative(wealth::Float64,epsilon::Float64)=wealth>=epsilon ? inv(wealth) : inv(epsilon)

# Inventory remains exact; continuous wealth, log price and predictive deviation use linear interpolation.
struct DealerValueTable
    qmin::Int
    wealth::Vector{Float64}
    log_prices::Vector{Float64}
    deviations::Vector{Float64}
    values::Array{Float64,4}
end
struct DealerGridBoundary <: Exception
    value::Float64
    lower::Float64
    upper::Float64
end
Base.showerror(io::IO,error::DealerGridBoundary)=print(io,"dealer interpolation outside explicit domain: ",error.value," not in [",error.lower,", ",error.upper,"]")

# Excursions are errors, not silent clamping. Only floating-point endpoint representation is tolerated.
@inline function dealer_grid_bracket(grid::Vector{Float64},value::Float64)
    tolerance=32eps(max(abs(first(grid)),abs(last(grid)),1.0))
    first(grid)-tolerance<=value<=last(grid)+tolerance || throw(DealerGridBoundary(value,first(grid),last(grid)))
    length(grid)==1 && return (1,0.0)
    index=clamp(searchsortedlast(grid,value),1,length(grid)-1)
    return index,(clamp(value,first(grid),last(grid))-grid[index])/(grid[index+1]-grid[index])
end
@inline function dealer_value(table::DealerValueTable,q::Int,wealth::Float64,log_price::Float64,deviation::Float64)
    si,st=dealer_grid_bracket(table.log_prices,log_price)
    di,dt=dealer_grid_bracket(table.deviations,deviation)
    return dealer_value_at_price_gap(table,q,wealth,si,st,di,dt)
end

# A price/gap transition is shared by every q/w state; its interpolation brackets are computed once.
@inline function dealer_value_at_price_gap(table::DealerValueTable,q::Int,wealth::Float64,si::Int,st::Float64,di::Int,dt::Float64)
    qi=q-table.qmin+1
    1<=qi<=size(table.values,1) || throw(ArgumentError("dealer inventory interpolation is prohibited"))
    wi,wt=dealer_grid_bracket(table.wealth,wealth)
    total=0.0
    @inbounds for dd in 0:(length(table.deviations)>1 ? 1 : 0),ss in 0:1,ww in 0:1
        weight=(dd==0 ? 1-dt : dt)*(ss==0 ? 1-st : st)*(ww==0 ? 1-wt : wt)
        total+=weight*table.values[qi,wi+ww,si+ss,di+dd]
    end
    return total
end
@inline function dealer_wealth_value(table::DealerValueTable,q::Int,wealth::Float64,si::Int,di::Int)
    wi,weight=dealer_grid_bracket(table.wealth,wealth)
    qi=q-table.qmin+1
    @inbounds return (1-weight)*table.values[qi,wi,si,di]+weight*table.values[qi,wi+1,si,di]
end

# Dense knots near prospective wealth one and epsilon, with explicit negative and positive endpoints.
function dealer_wealth_grid(extent::Float64,count::Int,epsilon::Float64)
    transformed=range(asinh(-extent/0.05),asinh(extent/0.05);length=count)
    grid=1 .+ 0.05 .* sinh.(transformed)
    occupied=Set([1,count])
    for anchor in (1.0,epsilon,max(1-extent,epsilon-0.02),min(1+extent,epsilon+0.02))
        first(grid)<anchor<last(grid) || continue
        candidates=[i for i in 2:count-1 if i ∉ occupied]
        index=candidates[argmin(abs.(grid[candidates].-anchor))]
        grid[index]=anchor
        push!(occupied,index)
    end
    sort!(grid)
    all(diff(grid).>0) || throw(ArgumentError("duplicate dealer wealth knots"))
    return grid
end

# Price candidates are shifted by conditional drift, span both sides, and include the public midpoint.
# They are not AS quotes. Cubic spacing resolves the narrow price-sensitive-demand region near valuation.
function dealer_quote_candidates(problem::DealerProblem,log_price::Float64,deviation::Float64,horizon::Int;
                                 public_midpoint::Float64=exp(log_price),span_multiplier::Float64=1.0)
    moments=problem.moments
    expected=horizon*moments.unconditional_drifts[problem.leg]+
        moments.correction_coefficients[problem.leg]*moments.integrated_decay*deviation*
        (-expm1(-moments.kappa*horizon))/(-expm1(-moments.kappa))
    market_offset=log(public_midpoint)-log_price
    center=(min(0.0,expected,market_offset)+max(0.0,expected,market_offset))/2
    span=span_multiplier*max(problem.model.quote_range_multiple*problem.demand.tolerance_mean,
        problem.model.quote_range_multiple*sqrt(horizon*moments.process_variances[problem.leg]),
        abs(expected),abs(market_offset),2problem.price_tick/exp(log_price))
    offsets=[center+span*t^3 for t in range(-1.0,1.0;length=problem.model.quote_nodes)]
    # Keep the configured count while anchoring the observable midpoint and conditional terminal value.
    used=Set{Int}()
    for anchor in (market_offset,expected)
        existing=findfirst(==(anchor),offsets)
        if !isnothing(existing)
            push!(used,existing)
            continue
        end
        candidates=[i for i in eachindex(offsets) if i ∉ used]
        index=candidates[argmin(abs.(offsets[candidates].-anchor))]
        offsets[index]=anchor;push!(used,index)
    end
    bids,asks=Float64[],Float64[]
    for offset in sort!(offsets)
        bound=exp(log_price+offset)
        bid=bounded_limit_price(bound,1,problem.price_tick)
        ask=bounded_limit_price(bound,-1,problem.price_tick)
        isnothing(bid) || push!(bids,bid)
        isnothing(ask) || push!(asks,ask)
    end
    return unique!(bids),unique!(asks)
end

# Integrations are already in the marginal arrays. Only feasible pair selection remains here.
function dealer_best_pair(bids,bid_values,asks,ask_values;bid_required::Bool=true,ask_required::Bool=true)
    ib,ia=0,0
    bestb,besta=bid_required ? -Inf : 0.0,ask_required ? -Inf : 0.0
    if bid_required
        for i in eachindex(bids)
            isfinite(bid_values[i]) && bid_values[i]>bestb && ((ib,bestb)=(i,bid_values[i]))
        end
    end
    # Exact ties prefer the lower bid and higher ask, including zero or negative marginal values.
    if ask_required
        for i in reverse(eachindex(asks))
            isfinite(ask_values[i]) && ask_values[i]>besta && ((ia,besta)=(i,ask_values[i]))
        end
    end
    (bid_required && ib==0 || ask_required && ia==0) && return 0,0,-Inf
    (ib==0 || ia==0 || bids[ib]<asks[ia]) && return ib,ia,bestb+besta
    best,selectedb,selecteda=-Inf,0,0
    for b in eachindex(bids),a in reverse(eachindex(asks))
        bids[b]<asks[a] || continue
        value=bid_values[b]+ask_values[a]
        isfinite(value) && value>best && ((best,selectedb,selecteda)=(value,b,a))
    end
    return selectedb,selecteda,best
end

# A small local reference solve uses an exact root inventory and deterministic stage-specific gap path.
# Cached families use a short inventory block and a predictive-parameter grid, with no stochastic gap dimension.
function build_dealer_continuation(problem::DealerProblem,qcenter::Int,log_center::Float64,gap_extent::Float64;
                                   local_reference::Bool=false,deviation::Float64=0.0,
                                   wealth_nodes::Int=problem.model.wealth_nodes,price_nodes::Int=problem.model.price_nodes,
                                   price_extent::Float64=problem.model.price_half_width,base_wealth_extent::Float64=1.2)
    H=problem.horizon
    maxfill=min(problem.quote_ticks,maximum(problem.demand.quantities))
    block=local_reference ? 0 : cld(problem.model.inventory_block_ticks,2)
    nodes,weights=problem.nodes,problem.weights
    sigma=sqrt(problem.moments.process_variances[problem.leg])
    c=problem.moments.correction_coefficients[problem.leg]*problem.moments.integrated_decay
    mu=problem.moments.unconditional_drifts[problem.leg]
    domain=max(gap_extent,abs(deviation))
    rmin=mu-abs(c)*domain+sigma*minimum(nodes)
    rmax=mu+abs(c)*domain+sigma*maximum(nodes)
    maximum_price=problem.initial_price*exp(log_center+price_extent+H*max(0.0,rmax))
    span=max(problem.model.quote_range_multiple*problem.demand.tolerance_mean,
        problem.model.quote_range_multiple*sigma*sqrt(H),H*(abs(mu)+abs(c)*domain),2problem.price_tick/maximum_price)
    offset=2span
    fee=problem.maker_fee
    cash_bound=maxfill*problem.quantity_tick*maximum_price/problem.capital*
        maximum(abs, (1-(1+fee)*exp(-offset),1-(1+fee)*exp(offset),(1-fee)*exp(-offset)-1,(1-fee)*exp(offset)-1))
    carry_bound=problem.limit*problem.quantity_tick*maximum_price/problem.capital*
        max(abs(expm1(rmin)),abs(expm1(rmax)))
    step_bound=cash_bound+carry_bound+64eps(max(1.0,cash_bound+carry_bound))
    previous=nothing
    for h in 1:H
        elapsed=H-h
        deviations=local_reference ? [deviation*problem.moments.phi^elapsed] : collect(range(-gap_extent,gap_extent;length=problem.model.gap_nodes))
        prices=collect(range(log_center-price_extent+elapsed*min(0.0,rmin),
            log_center+price_extent+elapsed*max(0.0,rmax);length=price_nodes)) .+ log(problem.initial_price)
        extent=base_wealth_extent+elapsed*step_bound
        wealth=dealer_wealth_grid(extent,wealth_nodes,problem.model.utility_epsilon)
        postwealth=dealer_wealth_grid(extent+cash_bound,wealth_nodes,problem.model.utility_epsilon)
        qmin=max(-problem.limit,qcenter-block-(elapsed+1)*maxfill)
        qmax=min(problem.limit,qcenter+block+(elapsed+1)*maxfill)
        post=DealerValueTable(qmin,postwealth,prices,deviations,zeros(qmax-qmin+1,wealth_nodes,price_nodes,length(deviations)))
        # Factor the price transition once per post-decision state, before considering quote actions.
        for di in eachindex(deviations),si in eachindex(prices)
            d=deviations[di]
            logS=prices[si]
            S=exp(logS)
            mean=mu+c*d
            changes=Float64[mean+sigma*node for node in nodes]
            carries=Float64[problem.quantity_tick*S*expm1(change)/problem.capital for change in changes]
            brackets=Vector{Tuple{Int,Float64,Int,Float64}}(undef,length(changes))
            if h>1
                # An explicit loop avoids boxing the evolving previous-stage table in a closure.
                for k in eachindex(changes)
                    si_next,sw=dealer_grid_bracket(previous.log_prices,logS+changes[k])
                    di_next,dw=dealer_grid_bracket(previous.deviations,d*problem.moments.phi)
                    brackets[k]=(si_next,sw,di_next,dw)
                end
            end
            for wi in eachindex(postwealth),q in qmin:qmax
                value=0.0
                for k in eachindex(nodes)
                    nextwealth=postwealth[wi]+q*carries[k]
                    continuation=h==1 ? dealer_utility(nextwealth,problem.model.utility_epsilon) :
                        dealer_value_at_price_gap(previous,q,nextwealth,brackets[k]...)
                    value+=weights[k]*continuation
                end
                post.values[q-qmin+1,wi,si,di]=value
            end
        end
        h==H && return post
        vlo=max(-problem.limit,qcenter-block-elapsed*maxfill)
        vhi=min(problem.limit,qcenter+block+elapsed*maxfill)
        current=DealerValueTable(vlo,wealth,prices,deviations,zeros(vhi-vlo+1,wealth_nodes,price_nodes,length(deviations)))
        for di in eachindex(deviations),si in eachindex(prices)
            S=exp(prices[si])
            bids,asks=dealer_quote_candidates(problem,prices[si],deviations[di],h)
            bid_prob=[eligible_demand_probability(problem.demand,1,p,S) for p in bids]
            ask_prob=[eligible_demand_probability(problem.demand,-1,p,S) for p in asks]
            bv,av=zeros(length(bids)),zeros(length(asks))
            for wi in eachindex(wealth),q in vlo:vhi
                w=wealth[wi]
                baseline=dealer_wealth_value(post,q,w,si,di)
                for (side,priceside,probabilities,valueside) in ((1,bids,bid_prob,bv),(-1,asks,ask_prob,av))
                    outcomes=(side>0 ? problem.bids : problem.asks)[q+problem.limit+1]
                    for a in eachindex(priceside)
                        increment=0.0
                        for f in eachindex(outcomes.ticks)
                            quantity=outcomes.ticks[f]
                            gain=quantity*problem.quantity_tick*(side>0 ? S-(1+fee)*priceside[a] : (1-fee)*priceside[a]-S)/problem.capital
                            increment+=outcomes.probabilities[f]*(dealer_wealth_value(post,q+side*quantity,w+gain,si,di)-baseline)
                        end
                        valueside[a]=probabilities[a]*increment
                    end
                end
                _,_,increment=dealer_best_pair(bids,bv,asks,av;
                    bid_required=problem.quote_ticks>0 && q<problem.limit,
                    ask_required=problem.quote_ticks>0 && q>-problem.limit)
                isfinite(increment) || throw(ArgumentError("mandatory continuation quote grid has no feasible price pair"))
                current.values[q-vlo+1,wi,si,di]=baseline+increment
            end
        end
        previous=current
    end
    error("unreachable dealer horizon")
end

# Cache keys contain every static economic/numerical parameter and explicit domain/version controls.
const DEALER_CONTINUATION_VERSION=3  # Mandatory inventory-feasible quoting replaces the optional action space.
const SHARED_DEALER_CONTINUATIONS=Dict{Any,WeakRef}()
mutable struct DealerContinuationCache
    tables::Dict{Any,DealerValueTable}
    recent::Vector{Any}
    hits::Int
    misses::Int
    boundary_expansions::Int
end
DealerContinuationCache()=DealerContinuationCache(Dict{Any,DealerValueTable}(),Any[],0,0,0)
function dealer_continuation!(cache::DealerContinuationCache,problem::DealerProblem,q::Int,log_price::Float64,deviation::Float64,posterior_variance::Float64;
                              wealth_extent::Float64=1.2)
    local_reference=problem.model.solver===:local_reference
    if !isempty(cache.recent) && first(first(cache.recent))!=DEALER_CONTINUATION_VERSION
        empty!(cache.tables);empty!(cache.recent)
        filter!(pair->first(pair.first)==DEALER_CONTINUATION_VERSION,SHARED_DEALER_CONTINUATIONS)
    end
    center=local_reference ? q : round(Int,q/problem.model.inventory_block_ticks)*problem.model.inventory_block_ticks
    center=clamp(center,-problem.limit,problem.limit)
    z=log_price-log(problem.initial_price)
    logcenter=round(z/problem.model.price_half_width)*problem.model.price_half_width
    extent=max(problem.model.price_half_width,abs(z-logcenter)+maximum(abs,problem.nodes)*sqrt(posterior_variance)+0.001)
    gapbase=max(problem.model.gap_half_width,4sqrt(problem.moments.gap_variance/(2problem.moments.kappa)))
    gapextent=gapbase*2.0^max(0,ceil(Int,log2(max(abs(deviation)/gapbase,1.0))))
    key=(DEALER_CONTINUATION_VERSION,problem.model,problem.moments,problem.leg,problem.demand,problem.limit,
        problem.quote_ticks,problem.quantity_tick,problem.price_tick,problem.initial_price,problem.capital,
        problem.maker_fee,problem.horizon,center,logcenter,extent,gapextent,wealth_extent,local_reference ? deviation : 0.0)
    if !local_reference && haskey(cache.tables,key)
        cache.hits+=1
        return cache.tables[key]
    end
    shared=get(SHARED_DEALER_CONTINUATIONS,key,nothing)
    table=isnothing(shared) ? nothing : shared.value
    if isnothing(table) || local_reference
        cache.misses+=1
        (extent>problem.model.price_half_width || gapextent>gapbase || wealth_extent>1.2) && (cache.boundary_expansions+=1)
        table=build_dealer_continuation(problem,center,logcenter,gapextent;
            local_reference,deviation,price_extent=extent,base_wealth_extent=wealth_extent)
        !local_reference && (SHARED_DEALER_CONTINUATIONS[key]=WeakRef(table))
    else
        cache.hits+=1
    end
    if !local_reference
        if length(cache.recent)>=problem.model.cache_entries
            delete!(cache.tables,popfirst!(cache.recent))
        end
        cache.tables[key]=table
        push!(cache.recent,key)
        length(SHARED_DEALER_CONTINUATIONS)>256 && filter!(pair->!isnothing(pair.second.value),SHARED_DEALER_CONTINUATIONS)
    end
    return table
end

# One-step states evaluate terminal utility directly, enabling exact comparison with exhaustive enumeration.
function dealer_root_postdecision(problem::DealerProblem,table::DealerValueTable,q::Int,w::Float64,log_price::Float64,d::Float64)
    problem.horizon>1 && return dealer_value(table,q,w,log_price,d)
    mean=problem.moments.unconditional_drifts[problem.leg]+
        problem.moments.correction_coefficients[problem.leg]*problem.moments.integrated_decay*d
    sigma=sqrt(problem.moments.process_variances[problem.leg])
    S=exp(log_price)
    return sum(problem.weights[k]*dealer_utility(w+q*problem.quantity_tick*S*
        expm1(mean+sigma*problem.nodes[k])/problem.capital,problem.model.utility_epsilon) for k in eachindex(problem.nodes))
end

# Evaluate one common initial action across hidden current-price scenarios, then maximize once.
function dealer_root_marginals(problem::DealerProblem,table::DealerValueTable,q::Int,log_price::Float64,
                               posterior_variance::Float64,deviation::Float64,midpoint::Float64,bids,asks;
                               bid_capacity::Int=min(problem.quote_ticks,problem.limit-q),
                               ask_capacity::Int=min(problem.quote_ticks,problem.limit+q))
    bv,av=zeros(length(bids)),zeros(length(asks))
    baseline=0.0
    bf=capped_fill_distribution(problem.demand,bid_capacity)
    af=capped_fill_distribution(problem.demand,ask_capacity)
    for l in eachindex(problem.nodes)
        current_log=log_price+sqrt(posterior_variance)*problem.nodes[l]
        S=exp(current_log)
        nofill=dealer_root_postdecision(problem,table,q,1.0,current_log,deviation)
        baseline+=problem.weights[l]*nofill
        for (side,prices,outcomes,values) in ((1,bids,bf,bv),(-1,asks,af,av))
            for a in eachindex(prices)
                increment=0.0
                for f in eachindex(outcomes.ticks)
                    quantity=outcomes.ticks[f]
                    gain=quantity*problem.quantity_tick*(side>0 ? S-(1+problem.maker_fee)*prices[a] : (1-problem.maker_fee)*prices[a]-S)/problem.capital
                    increment+=outcomes.probabilities[f]*(dealer_root_postdecision(problem,table,q+side*quantity,1.0+gain,current_log,deviation)-nofill)
                end
                values[a]+=problem.weights[l]*eligible_demand_probability(problem.demand,side,prices[a],midpoint)*increment
            end
        end
    end
    return baseline,bv,av
end
