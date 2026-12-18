# Runtime-only authorization assembles frozen permitted values without invoking a policy on private state.
function own_snapshot(account::Account, books)
    orders = OwnOrder[]
    for book in books, id in get(book.by_owner, account.id, ())
        order = book.active[id]
        push!(orders, OwnOrder(order.id, order.asset, order.side, order.price, order.quantity, order.time, order.rank,
            order.sequence, order.expiry, order.kind, order.tif))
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


# Role permissions are runtime contracts; only the resulting immutable values enter policy callbacks.
authorized_information(::TradingAgent, reference::RuntimeReference, flow::TradingInputs, time::Int) = nothing
authorized_information(agent::Dealer, reference::RuntimeReference, flow::TradingInputs, time::Int) =
    (reference_price = reference.prices[agent.asset,time_index(time)],)
authorized_information(agent::LiquidityTrader, reference::RuntimeReference, flow::TradingInputs, time::Int) =
    liquidity_observation(flow,agent.asset,time)
authorized_information(agent::InformedTrader, reference::RuntimeReference, flow::TradingInputs, time::Int) =
    informed_jump_signal(reference,time,agent.lookahead)
