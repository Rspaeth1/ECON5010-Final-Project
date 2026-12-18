# Runtime-only authorization assembles frozen permitted values without invoking a policy on private state.
function own_snapshot(account::Account, books)
    orders = OwnOrder[]
    for book in books, id in get(book.by_owner, account.id, ())
        order = book.active[id]
        push!(orders, OwnOrder(order.id, order.asset, order.side, order.price, order.quantity, order.time, order.rank,
            order.sequence, order.expiry, order.kind, order.tif, order.resting_priority))
    end
    sort!(orders; by = order -> (order.time, order.rank, order.sequence))
    return OwnState(account.id, account.cash, Tuple(account.inventory), Tuple(account.open_bids), Tuple(account.open_asks),
        account.limit, account.quantity_tick, Tuple(orders))
end


# Event records are compact; there is no future Brownian path or private dealer access in the policy.
function informed_jump_signal(path, time::Int, lookahead::Int = 1)
    lookahead >= 0 && 0 <= time <= last(simulation_timestamps(path)) || throw(ArgumentError("invalid lookahead time"))
    limit = time + min(lookahead, last(simulation_timestamps(path)) - time)
    events = path.events
    low, high = 1, length(events)
    while low <= high
        middle = low + div(high - low, 2)
        events[middle].time <= time ? (low = middle + 1) : (high = middle - 1)
    end
    index = low
    for cursor in index:length(events)
        event = events[cursor]
        event.time > limit && break
        iszero(event.mark) && continue
        mids = path isa ReferencePath ? Tuple(exp.(path.event_records[cursor].asset_logs_after)) : path.event_midpoints[cursor]
        return ShockSignal(time, event.id, event.time, ceil(Int, event.time), mids)
    end
    return ShockSignal(time, 0, NaN, 0, ())
end


# Private observation RNGs remain in the runtime, independent of market, liquidity and latency streams.
mutable struct DealerObservationState
    rngs::Vector{Xoshiro}
    variances::Vector{Float64}
    current::Vector{Float64}
    time::Int
end
function DealerObservationState(config::RunConfig)
    names=["dealer/$(pair.id)/asset/$leg/observation" for pair in config.pairs for leg in 1:2]
    rngs=[Xoshiro(named_seed(UInt64(something(spec.model.observation_seed,config.seed)),names[asset]))
        for (asset,spec) in enumerate(config.dealers)]
    variances=[(1-spec.model.information_precision)*spec.model.specialist_noise_std^2+
        spec.model.information_precision*spec.model.integrated_noise_std^2 for spec in config.dealers]
    return DealerObservationState(rngs,variances,fill(NaN,length(names)),-1)
end

# Bootstrap and ordinary tick zero share one observation. Ranks and reporting never redraw it.
function advance_dealer_observations!(state::DealerObservationState,reference::RuntimeReference,time::Int)
    time==state.time && return nothing
    time==state.time+1 || throw(ArgumentError("dealer observations must advance one public tick at a time"))
    for asset in eachindex(state.current)
        state.current[asset]=log(reference.prices[asset,time_index(time)])+sqrt(state.variances[asset])*randn(state.rngs[asset])
    end
    state.time=time
    return nothing
end

# Customer signals have their own named streams; no DGP, dealer-noise or demand RNG is consumed.
mutable struct LiquidityObservationState
    rngs::Vector{Xoshiro}
    current::Vector{Float64}
    sigma::Float64
    time::Int
end
function LiquidityObservationState(config::RunConfig)
    names=["liquidity/$(pair.id)/asset/$leg/observation" for pair in config.pairs for leg in 1:2]
    return LiquidityObservationState([Xoshiro(named_seed(UInt64(config.seed),name)) for name in names],
        fill(NaN,length(names)),config.flow.observation_std,-1)
end
function advance_liquidity_observations!(state::LiquidityObservationState,reference::RuntimeReference,time::Int)
    time==state.time && return nothing
    time==state.time+1 || throw(ArgumentError("liquidity observations must advance one public tick at a time"))
    for asset in eachindex(state.current)
        state.current[asset]=log(reference.prices[asset,time_index(time)])+state.sigma*randn(state.rngs[asset])
    end
    state.time=time
    return nothing
end

# This extra runtime argument never passes either observation generator to a policy.
authorized_information(agent::TradingAgent,reference::RuntimeReference,flow::TradingInputs,time::Int,
    observations::DealerObservationState,books,::LiquidityObservationState)=
    authorized_information(agent,reference,flow,time,observations,books)
function authorized_information(agent::LiquidityTrader,reference::RuntimeReference,flow::TradingInputs,time::Int,
                                ::DealerObservationState,books,observations::LiquidityObservationState)
    observations.time==time || throw(ArgumentError("liquidity observation cutoff has not been prepared"))
    return merge(liquidity_observation(flow,agent.asset,time),(log_price_observation=observations.current[agent.asset],))
end

# Only the resulting immutable role-specific values enter a policy callback.
authorized_information(::TradingAgent,reference::RuntimeReference,flow::TradingInputs,time::Int,observations::DealerObservationState)=nothing
function authorized_information(agent::Dealer,reference::RuntimeReference,flow::TradingInputs,time::Int,observations::DealerObservationState,books)
    observations.time==time || throw(ArgumentError("dealer observation cutoff has not been prepared"))
    paired=isodd(agent.asset) ? agent.asset+1 : agent.asset-1
    return (log_price_observation=observations.current[agent.asset],paired_public_midpoint=valid_midpoint(best_bid_ask(books[paired])))
end
authorized_information(agent::LiquidityTrader, reference::RuntimeReference, flow::TradingInputs, time::Int) =
    liquidity_observation(flow,agent.asset,time)
authorized_information(agent::InformedTrader, reference::RuntimeReference, flow::TradingInputs, time::Int) =
    informed_jump_signal(reference,time,agent.lookahead)
authorized_information(agent::Union{LiquidityTrader,InformedTrader},reference::RuntimeReference,flow::TradingInputs,time::Int,::DealerObservationState)=
    authorized_information(agent,reference,flow,time)
authorized_information(agent::TradingAgent,reference::RuntimeReference,flow::TradingInputs,time::Int,observations::DealerObservationState,books)=
    authorized_information(agent,reference,flow,time,observations)

# Specialists receive their own ladder and a paired midpoint scalar, not the paired or unrelated ladders.
authorized_public_books(::TradingAgent,books)=books
function authorized_public_books(agent::Union{Dealer,LiquidityTrader},books)
    return Tuple(book.asset==agent.asset ? book : PublicBook(book.asset,(),(),book.price_tick,book.quantity_tick) for book in books)
end
authorized_published_midpoints(::TradingAgent,midpoints)=Tuple(midpoints)
authorized_published_midpoints(::Union{Dealer,LiquidityTrader},midpoints)=Tuple(NaN for _ in midpoints)
authorized_published_midpoints(::Arbitrageur,midpoints)=Tuple(NaN for _ in midpoints)
