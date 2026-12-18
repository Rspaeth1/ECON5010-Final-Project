# CARA removes accumulated P&L exactly. Tables contain log B_h(q,S;d), with no wealth coordinate.
struct DealerValueTable
    qmin::Int
    log_prices::Vector{Float64}
    deviations::Vector{Float64}
    values::Array{Float64,3}
end
struct DealerGridBoundary <: Exception
    value::Float64
    lower::Float64
    upper::Float64
end
Base.showerror(io::IO,e::DealerGridBoundary)=print(io,"dealer interpolation outside explicit domain: ",e.value," not in [",e.lower,", ",e.upper,"]")

# Only endpoint floating-point representation is tolerated; no material excursion is silently clamped.
@inline function dealer_grid_bracket(grid::Vector{Float64},value::Float64)
    tolerance=32eps(max(abs(first(grid)),abs(last(grid)),1.0))
    first(grid)-tolerance<=value<=last(grid)+tolerance || throw(DealerGridBoundary(value,first(grid),last(grid)))
    length(grid)==1 && return (1,0.0)
    index=clamp(searchsortedlast(grid,value),1,length(grid)-1)
    return index,clamp((value-grid[index])/(grid[index+1]-grid[index]),0.0,1.0)
end

# Positive linear interpolation of B is evaluated in log space; inventory ticks are never interpolated.
@inline function dealer_log_value(table::DealerValueTable,q::Int,log_price::Float64,deviation::Float64)
    si,st=dealer_grid_bracket(table.log_prices,log_price)
    di,dt=dealer_grid_bracket(table.deviations,deviation)
    qi=q-table.qmin+1
    1<=qi<=size(table.values,1) || throw(ArgumentError("dealer inventory outside reachable table"))
    total=-Inf
    @inbounds for dd in 0:(length(table.deviations)>1 ? 1 : 0),ss in 0:1
        weight=(dd==0 ? 1-dt : dt)*(ss==0 ? 1-st : st)
        weight>0 && (total=log_add_exp(total,log(weight)+table.values[qi,si+ss,di+dd]))
    end
    return total
end

# A maker roundtrip must cover its fees, using the actual rounded prices and a strict own price ordering.
@inline dealer_pair_feasible(bid::Float64,ask::Float64,fee::Float64)=bid<ask && (1-fee)*ask-(1+fee)*bid>=0
dealer_spread_fee(problem::DealerProblem)=problem.model.minimum_fee_spread ? problem.maker_fee : 0.0

# Boundary anchors make the joint constraint representable without adding a no-quote control.
function dealer_fee_candidates!(bids,asks,problem::DealerProblem)
    problem.model.minimum_fee_spread || return nothing
    fee=dealer_spread_fee(problem);step=problem.price_tick
    original_bids,original_asks=copy(bids),copy(asks)
    for bid in original_bids
        price=something(bounded_limit_price((1+fee)/(1-fee)*bid,-1,step),bid+step)
        while !dealer_pair_feasible(bid,price,fee)
            price+=step
        end
        push!(asks,price)
    end
    for ask in original_asks
        price=bounded_limit_price((1-fee)/(1+fee)*ask,1,step)
        isnothing(price) && continue
        while price>=step && !dealer_pair_feasible(price,ask,fee)
            price-=step
        end
        price>=step && push!(bids,price)
    end
    sort!(unique!(bids));sort!(unique!(asks))
    return nothing
end

# The same structural drift/volatility ranges remain; valuation-adjacent ticks resolve the new demand law.
function dealer_quote_candidates(problem::DealerProblem,log_price::Float64,deviation::Float64,horizon::Int;
                                 public_midpoint::Float64=exp(log_price),span_multiplier::Float64=1.0)
    moments=problem.moments
    expected=horizon*moments.unconditional_drifts[problem.leg]+
        moments.correction_coefficients[problem.leg]*moments.integrated_decay*deviation*
        (-expm1(-moments.kappa*horizon))/(-expm1(-moments.kappa))
    market_offset=problem.demand.valuation_model===:public_midpoint ? log(public_midpoint)-log_price : 0.0
    center=(min(0.0,expected,market_offset)+max(0.0,expected,market_offset))/2
    span=span_multiplier*max(problem.model.quote_range_multiple/hypot(problem.demand.rate,0.0),
        problem.model.quote_range_multiple*sqrt(horizon*moments.process_variances[problem.leg]),
        abs(expected),abs(market_offset),2problem.price_tick/exp(log_price))
    offsets=[center+span*t^3 for t in range(-1.0,1.0;length=problem.model.quote_nodes)]
    if problem.demand.valuation_model===:public_midpoint && !problem.model.minimum_fee_spread
        # The controlled CARA-only benchmark keeps the historical candidate grid exactly.
        used=Set{Int}()
        for anchor in (market_offset,expected)
            existing=findfirst(==(anchor),offsets)
            if !isnothing(existing)
                push!(used,existing)
            else
                candidates=[i for i in eachindex(offsets) if i ∉ used]
                index=candidates[argmin(abs.(offsets[candidates].-anchor))]
                offsets[index]=anchor;push!(used,index)
            end
        end
    else
        append!(offsets,(0.0,expected,market_offset))
    end
    bids,asks=Float64[],Float64[]
    for offset in sort!(unique!(offsets))
        bound=exp(log_price+offset)
        bid=bounded_limit_price(bound,1,problem.price_tick)
        ask=bounded_limit_price(bound,-1,problem.price_tick)
        isnothing(bid) || push!(bids,bid)
        isnothing(ask) || push!(asks,ask)
    end
    dealer_fee_candidates!(bids,asks,problem)
    return bids,asks
end

# Side integrations are reused. Required maxima start at -Inf even when every utility margin is negative.
function dealer_best_pair(bids,bid_values,asks,ask_values;bid_required::Bool=true,ask_required::Bool=true,maker_fee::Float64=0.0)
    ib,ia=0,0;bestb,besta=bid_required ? -Inf : 0.0,ask_required ? -Inf : 0.0
    if bid_required
        for i in eachindex(bids)
            isfinite(bid_values[i]) && bid_values[i]>bestb && ((ib,bestb)=(i,bid_values[i]))
        end
    end
    if ask_required
        for i in reverse(eachindex(asks))
            isfinite(ask_values[i]) && ask_values[i]>besta && ((ia,besta)=(i,ask_values[i]))
        end
    end
    (bid_required && ib==0 || ask_required && ia==0) && return 0,0,-Inf
    (ib==0 || ia==0 || dealer_pair_feasible(bids[ib],asks[ia],maker_fee)) && return ib,ia,bestb+besta
    best,selectedb,selecteda=-Inf,0,0
    for b in eachindex(bids),a in reverse(eachindex(asks))
        dealer_pair_feasible(bids[b],asks[a],maker_fee) || continue
        value=bid_values[b]+ask_values[a]
        isfinite(value) && value>best && ((best,selectedb,selecteda)=(value,b,a))
    end
    return selectedb,selecteda,best
end

# One directional event occurs per hypothetical tick. The stable mixture avoids subtraction cancellation.
@inline function dealer_joint_log_loss(base::Float64,buy::Float64,sell::Float64,lb::Float64,la::Float64)
    lb+la<=1+64eps() || throw(ArgumentError("directional demand probabilities exceed one"))
    result=-Inf
    stay=max(0.0,1-lb-la)
    stay>0 && (result=log(stay)+base)
    lb>0 && (result=log_add_exp(result,log(lb)+buy))
    la>0 && (result=log_add_exp(result,log(la)+sell))
    return result
end

# Integrate each price/size once, then optimize a common pair over all current latent-price scenarios.
function dealer_action_integrals(problem::DealerProblem,table::DealerValueTable,q::Int,log_price::Float64,
                                 posterior_variance::Float64,deviation::Float64,midpoint::Float64,bids,asks;
                                 bid_capacity::Int=min(problem.quote_ticks,problem.limit-q),
                                 ask_capacity::Int=min(problem.quote_ticks,problem.limit+q),root::Bool=true)
    latent_nodes=root ? problem.nodes : (0.0,)
    latent_weights=root ? problem.weights : (1.0,)
    bases=zeros(length(latent_nodes));buy=zeros(length(latent_nodes),length(bids));sell=zeros(length(latent_nodes),length(asks))
    lb=similar(buy);la=similar(sell);pivot=-Inf
    bf=capped_fill_distribution(problem.demand,bid_capacity);af=capped_fill_distribution(problem.demand,ask_capacity)
    for l in eachindex(latent_nodes)
        x=log_price+sqrt(posterior_variance)*latent_nodes[l];S=exp(x)
        base=dealer_root_log_postdecision(problem,table,q,x,deviation)
        bases[l]=base;pivot=max(pivot,base)
        valuation=problem.demand.valuation_model===:public_midpoint ? midpoint : S
        for (side,prices,outcomes,losses,probabilities) in ((1,bids,bf,buy,lb),(-1,asks,af,sell,la))
            for i in eachindex(prices)
                total=-Inf
                for f in eachindex(outcomes.ticks)
                    ticks=outcomes.ticks[f];quantity=ticks*problem.quantity_tick
                    gain=quantity*(side>0 ? S-(1+problem.maker_fee)*prices[i] : (1-problem.maker_fee)*prices[i]-S)
                    term=-gain/problem.capital+dealer_root_log_postdecision(problem,table,q+side*ticks,x,deviation)
                    total=log_add_exp(total,log(outcomes.probabilities[f])+term)
                end
                losses[l,i]=total;pivot=max(pivot,total)
                probabilities[l,i]=eligible_demand_probability(problem.demand,side,prices[i],valuation)
            end
        end
    end
    bv,av=zeros(length(bids)),zeros(length(asks))
    for l in eachindex(latent_nodes)
        base=exp(bases[l]-pivot)
        for i in eachindex(bids)
            bv[i]-=latent_weights[l]*lb[l,i]*(exp(buy[l,i]-pivot)-base)
        end
        for i in eachindex(asks)
            av[i]-=latent_weights[l]*la[l,i]*(exp(sell[l,i]-pivot)-base)
        end
    end
    return (base=bases,buy=buy,sell=sell,lb=lb,la=la,weights=latent_weights,pivot=pivot,bid_values=bv,ask_values=av)
end

# Pair loss uses preintegrated side arrays, including in the rare near-cancellation case.
function dealer_pair_log_loss(integrals,b::Int,a::Int)
    value=-Inf
    for l in eachindex(integrals.weights)
        lb=b==0 ? 0.0 : integrals.lb[l,b];la=a==0 ? 0.0 : integrals.la[l,a]
        term=dealer_joint_log_loss(integrals.base[l],b==0 ? 0.0 : integrals.buy[l,b],a==0 ? 0.0 : integrals.sell[l,a],lb,la)
        value=log_add_exp(value,log(integrals.weights[l])+term)
    end
    return value
end

# Finite backward induction retains exact reachable q ticks and the existing deterministic gap forecast.
function build_dealer_continuation(problem::DealerProblem,qcenter::Int,log_center::Float64,gap_extent::Float64;
                                   local_reference::Bool=false,deviation::Float64=0.0,
                                   price_nodes::Int=problem.model.price_nodes,price_extent::Float64=problem.model.price_half_width)
    H=problem.horizon;maxfill=min(problem.quote_ticks,maximum(problem.demand.quantities))
    block=local_reference ? 0 : cld(problem.model.inventory_block_ticks,2)
    sigma=sqrt(problem.moments.process_variances[problem.leg]);c=problem.moments.correction_coefficients[problem.leg]*problem.moments.integrated_decay
    mu=problem.moments.unconditional_drifts[problem.leg];domain=max(gap_extent,abs(deviation))
    rmin=mu-abs(c)*domain+sigma*minimum(problem.nodes);rmax=mu+abs(c)*domain+sigma*maximum(problem.nodes)
    previous=nothing
    for h in 1:H
        elapsed=H-h
        deviations=local_reference ? [deviation*problem.moments.phi^elapsed] : collect(range(-gap_extent,gap_extent;length=problem.model.gap_nodes))
        prices=collect(range(log_center-price_extent+elapsed*min(0.0,rmin),log_center+price_extent+elapsed*max(0.0,rmax);length=price_nodes)).+log(problem.initial_price)
        qmin=max(-problem.limit,qcenter-block-(elapsed+1)*maxfill);qmax=min(problem.limit,qcenter+block+(elapsed+1)*maxfill)
        post=DealerValueTable(qmin,prices,deviations,zeros(qmax-qmin+1,price_nodes,length(deviations)))
        for di in eachindex(deviations),si in eachindex(prices),q in qmin:qmax
            d=deviations[di];x=prices[si];S=exp(x);total=-Inf
            for k in eachindex(problem.nodes)
                change=mu+c*d+sigma*problem.nodes[k]
                continuation=h==1 ? 0.0 : dealer_log_value(previous,q,x+change,problem.moments.phi*d)
                total=log_add_exp(total,log(problem.weights[k])-q*problem.quantity_tick*S*expm1(change)/problem.capital+continuation)
            end
            post.values[q-qmin+1,si,di]=total
        end
        h==H && return post
        vlo=max(-problem.limit,qcenter-block-elapsed*maxfill);vhi=min(problem.limit,qcenter+block+elapsed*maxfill)
        current=DealerValueTable(vlo,prices,deviations,zeros(vhi-vlo+1,price_nodes,length(deviations)))
        # At hypothetical states S is known: posterior uncertainty is integrated only at the actual root.
        for di in eachindex(deviations),si in eachindex(prices)
            x=prices[si];S=exp(x);d=deviations[di]
            bids,asks=dealer_quote_candidates(problem,x,d,h)
            for q in vlo:vhi
                base=post.values[q-qmin+1,si,di]
                blog,alog=fill(-Inf,length(bids)),fill(-Inf,length(asks))
                lb=[eligible_demand_probability(problem.demand,1,p,S) for p in bids]
                la=[eligible_demand_probability(problem.demand,-1,p,S) for p in asks]
                for (side,priceside,losses) in ((1,bids,blog),(-1,asks,alog))
                    outcomes=(side>0 ? problem.bids : problem.asks)[q+problem.limit+1]
                    for a in eachindex(priceside)
                        total=-Inf
                        for f in eachindex(outcomes.ticks)
                            ticks=outcomes.ticks[f];quantity=ticks*problem.quantity_tick
                            gain=quantity*(side>0 ? S-(1+problem.maker_fee)*priceside[a] : (1-problem.maker_fee)*priceside[a]-S)
                            total=log_add_exp(total,log(outcomes.probabilities[f])-gain/problem.capital+post.values[q+side*ticks-qmin+1,si,di])
                        end
                        losses[a]=total
                    end
                end
                pivot=max(base,maximum(blog),maximum(alog))
                bv=[-lb[i]*(exp(blog[i]-pivot)-exp(base-pivot)) for i in eachindex(bids)]
                av=[-la[i]*(exp(alog[i]-pivot)-exp(base-pivot)) for i in eachindex(asks)]
                required_b=q<problem.limit;required_a=q> -problem.limit
                ib,ia,_=dealer_best_pair(bids,bv,asks,av;bid_required=required_b,ask_required=required_a,maker_fee=dealer_spread_fee(problem))
                ib==0 && required_b && error("mandatory CARA bid grid infeasible")
                ia==0 && required_a && error("mandatory CARA ask grid infeasible")
                loss=dealer_joint_log_loss(base,ib==0 ? 0.0 : blog[ib],ia==0 ? 0.0 : alog[ia],ib==0 ? 0.0 : lb[ib],ia==0 ? 0.0 : la[ia])
                # Stable direct mixtures resolve ties only when subtraction loses relative precision.
                if exp(base-pivot)-(ib==0 ? 0.0 : bv[ib])-(ia==0 ? 0.0 : av[ia])<128eps()
                    for b in (required_b ? eachindex(bids) : (0:0)),a in (required_a ? eachindex(asks) : (0:0))
                        b>0 && a>0 && !dealer_pair_feasible(bids[b],asks[a],dealer_spread_fee(problem)) && continue
                        candidate=dealer_joint_log_loss(base,b==0 ? 0.0 : blog[b],a==0 ? 0.0 : alog[a],b==0 ? 0.0 : lb[b],a==0 ? 0.0 : la[a])
                        loss=min(loss,candidate)
                    end
                end
                current.values[q-vlo+1,si,di]=loss
            end
        end
        previous=current
    end
    error("unreachable dealer horizon")
end

# Version four cannot reuse any extended-log/wealth-state continuation value.
const DEALER_CONTINUATION_VERSION=4
const SHARED_DEALER_CONTINUATIONS=Dict{Any,WeakRef}()
mutable struct DealerContinuationCache
    tables::Dict{Any,DealerValueTable}
    recent::Vector{Any}
    hits::Int
    misses::Int
    boundary_expansions::Int
end
DealerContinuationCache()=DealerContinuationCache(Dict{Any,DealerValueTable}(),Any[],0,0,0)
function dealer_continuation!(cache::DealerContinuationCache,problem::DealerProblem,q::Int,log_price::Float64,deviation::Float64,posterior_variance::Float64)
    if !isempty(cache.recent) && first(first(cache.recent))!=DEALER_CONTINUATION_VERSION
        empty!(cache.tables);empty!(cache.recent)
        filter!(pair->first(pair.first)==DEALER_CONTINUATION_VERSION,SHARED_DEALER_CONTINUATIONS)
    end
    local_reference=problem.model.solver===:local_reference
    center=local_reference ? q : clamp(round(Int,q/problem.model.inventory_block_ticks)*problem.model.inventory_block_ticks,-problem.limit,problem.limit)
    z=log_price-log(problem.initial_price);logcenter=round(z/problem.model.price_half_width)*problem.model.price_half_width
    extent=max(problem.model.price_half_width,abs(z-logcenter)+maximum(abs,problem.nodes)*sqrt(posterior_variance)+0.001)
    gapbase=max(problem.model.gap_half_width,4sqrt(problem.moments.gap_variance/(2problem.moments.kappa)))
    gapextent=gapbase*2.0^max(0,ceil(Int,log2(max(abs(deviation)/gapbase,1.0))))
    key=(DEALER_CONTINUATION_VERSION,problem.model,problem.moments,problem.leg,problem.demand,problem.limit,
        problem.quote_ticks,problem.quantity_tick,problem.price_tick,problem.initial_price,problem.capital,problem.maker_fee,problem.horizon,
        center,logcenter,extent,gapextent,local_reference ? deviation : 0.0)
    if !local_reference && haskey(cache.tables,key)
        cache.hits+=1;return cache.tables[key]
    end
    shared=get(SHARED_DEALER_CONTINUATIONS,key,nothing);table=isnothing(shared) ? nothing : shared.value
    if isnothing(table) || local_reference
        cache.misses+=1
        (extent>problem.model.price_half_width || gapextent>gapbase) && (cache.boundary_expansions+=1)
        table=build_dealer_continuation(problem,center,logcenter,gapextent;local_reference,deviation,price_extent=extent)
        !local_reference && (SHARED_DEALER_CONTINUATIONS[key]=WeakRef(table))
    else
        cache.hits+=1
    end
    if !local_reference
        length(cache.recent)>=problem.model.cache_entries && delete!(cache.tables,popfirst!(cache.recent))
        cache.tables[key]=table;push!(cache.recent,key)
        length(SHARED_DEALER_CONTINUATIONS)>256 && filter!(pair->!isnothing(pair.second.value),SHARED_DEALER_CONTINUATIONS)
    end
    return table
end

# Terminal CARA integration is exact on the prescribed finite innovation law.
function dealer_root_log_postdecision(problem::DealerProblem,table::DealerValueTable,q::Int,log_price::Float64,d::Float64)
    problem.horizon>1 && return dealer_log_value(table,q,log_price,d)
    mean=problem.moments.unconditional_drifts[problem.leg]+problem.moments.correction_coefficients[problem.leg]*problem.moments.integrated_decay*d
    sigma=sqrt(problem.moments.process_variances[problem.leg]);S=exp(log_price);result=-Inf
    for k in eachindex(problem.nodes)
        result=log_add_exp(result,log(problem.weights[k])-q*problem.quantity_tick*S*expm1(mean+sigma*problem.nodes[k])/problem.capital)
    end
    return result
end
