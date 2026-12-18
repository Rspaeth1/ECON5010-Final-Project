# Compute asset-local deadlines from actual arrival, with the project's next-step IOC convention.
function expiration_coordinate(tif::TimeInForce, time::Int, rank::Int, final_rank::Int)
    1 <= rank <= final_rank || throw(ArgumentError("arrival rank outside this asset's schedule"))
    tif isa GTC && return nothing
    tif isa TICK && return (time, final_rank)
    tif isa IOC && return rank < final_rank ? (time, rank + 1) : (time + 1, 1)
    date = (tif::DATE).tick
    date >= time || throw(ArgumentError("DATE expiration is in the past"))
    return (date, final_rank)
end

# Admission and shared feasible-action construction use this same deterministic quantity rule.
function order_admission(inventory::Int, buys::Int, sells::Int, limit::Union{Nothing,Int}, signed_ticks::Int)
    signed_ticks != 0 || throw(ArgumentError("zero quantity is not an order"))
    side = signed_ticks > 0 ? 1 : -1
    return abs(Int128(signed_ticks)) <= capacity_room(inventory, buys, sells, limit, side)
end

# Retiring an ID does not shift a queue during a sweep; callers compact the affected vectors once.
function retire_order!(book::OrderBook, market::Market, order::RestingOrder, status::Symbol, time::Int, rank::Int)
    haskey(book.active, order.id) || return
    delete!(book.active, order.id)
    delete!(book.by_owner[order.owner], order.id)
    isempty(book.by_owner[order.owner]) && delete!(book.by_owner, order.owner)
    order.kind in (:market,:marketable_limit) && (book.pending_count -= 1)
    market.record_ledger && push!(market.outcomes, OrderOutcome(time, rank, book.asset, order.owner, order.id, status))
end
function compact_queues!(book::OrderBook)
    filter!(order -> order.quantity > 0, book.bids)
    filter!(order -> order.quantity > 0, book.asks)
    filter!(order -> order.quantity > 0 && order.kind in (:market,:marketable_limit), book.pending)
    return nothing
end

# Cancel or remove a fixed quantity, releasing only the currently unfilled commitment.
function remove_quantity!(market::Market, book::OrderBook, owner::Symbol, id::Int, requested::Int, time::Int, rank::Int; status::Symbol = :canceled)
    order = get(book.active, id, nothing)
    if isnothing(order)
        market.record_ledger && push!(market.outcomes, OrderOutcome(time, rank, book.asset, owner, id, :inactive))
        return :inactive
    end
    order.owner === owner || throw(ArgumentError("cannot amend another account's order"))
    requested >= 0 || throw(ArgumentError("reduction cannot increase quantity"))
    removed = min(requested, order.quantity)
    account = market_account(market, owner)
    reserved = order.side > 0 ? account.open_bids : account.open_asks
    reserved[book.asset] -= removed
    order.quantity -= removed
    if order.quantity == 0
        retire_order!(book, market, order, status, time, rank)
    else
        market.record_ledger && push!(market.outcomes, OrderOutcome(time, rank, book.asset, owner, id, :reduced))
    end
    return status
end

# Matching is a forward multi-level sweep; own orders are skipped without blocking other owners.
function match_order!(market::Market, book::OrderBook, taker::RestingOrder, time::Int, rank::Int)
    opposite = order_queue(book, -taker.side)
    for maker in opposite
        taker.quantity == 0 && break
        maker.quantity == 0 && continue
        if !isnothing(taker.price) && (taker.side > 0 ? maker.price > taker.price : maker.price < taker.price)
            break
        end
        maker.owner === taker.owner && continue
        ticks = min(taker.quantity, maker.quantity)
        prepared = prepare_fill(market, taker, maker, ticks, time, rank)
        settle_fill!(market, prepared)
        taker.quantity -= ticks
        maker.quantity -= ticks
        maker.quantity == 0 && retire_order!(book, market, maker, :filled, time, rank)
    end
    taker.quantity == 0 && retire_order!(book, market, taker, :filled, time, rank)
    return nothing
end

# A priced remainder may not lock or cross an existing opposite-side order from its owner.
function own_remainder_crosses(book::OrderBook, order::RestingOrder)
    return any(order_queue(book, -order.side)) do other
        other.quantity > 0 && other.owner === order.owner &&
            (order.side > 0 ? other.price <= order.price : other.price >= order.price)
    end
end

# Pending market retries are execution of accepted instructions, with no new reservation/admission.
function drain_pending!(market::Market, book::OrderBook, time::Int, rank::Int; force::Bool = false)
    (force || book.dirty) && book.pending_count > 0 || return nothing
    book.dirty = false
    for order in book.pending
        (order.quantity == 0 || order.kind ∉ (:market,:marketable_limit)) && continue
        try
            match_order!(market, book, order, time, rank)
        catch
            remove_quantity!(market, book, order.owner, order.id, typemax(Int), time, rank; status = :numeric_failure)
            compact_queues!(book)
            rethrow()
        end
    end
    compact_queues!(book)
    return nothing
end

# Validate a canonical new request and reserve its entire accepted outstanding quantity exactly once.
function submit_order!(market::Market, owner::Symbol, time::Int, rank::Int, final_rank::Int,
                       request::Union{MarketOrder,LimitOrder}, book::OrderBook; bootstrap::Bool = false)
    account = market_account(market, owner)
    account.quantity_tick == book.quantity_tick || throw(ArgumentError("account and book quantity grids disagree"))
    1 <= book.asset <= length(account.inventory) || throw(ArgumentError("asset outside account universe"))
    (bootstrap ? time == -1 && rank == 0 : time >= 0) || throw(ArgumentError("invalid arrival clock"))
    bootstrap && !(request isa LimitOrder && request.tif isa GTC) && throw(ArgumentError("bootstrap accepts GTC limits only"))
    ticks = canonical_ticks(request.signed_quantity, book.quantity_tick)
    ticks != 0 || throw(ArgumentError("zero quantity is not an order"))
    abs(Int128(ticks)) <= typemax(Int) || throw(ArgumentError("unrepresentable order quantity"))
    price = request isa LimitOrder ? canonical_ticks(request.price, book.price_tick; positive = true) * book.price_tick : nothing
    expiry = bootstrap ? (request.tif isa GTC ? nothing : throw(ArgumentError("bootstrap quotes must be GTC"))) :
        expiration_coordinate(request.tif, time, rank, final_rank)
    asset = book.asset
    if !order_admission(account.inventory[asset], account.open_bids[asset], account.open_asks[asset], account.limit, ticks)
        market.record_ledger && push!(market.outcomes, OrderOutcome(time, rank, asset, owner, 0, :capacity_rejected))
        return nothing
    end
    side, units = ticks > 0 ? 1 : -1, abs(ticks)
    id, sequence = market.next_id, market.next_sequence
    market.next_id = Base.checked_add(id, 1)
    market.next_sequence = Base.checked_add(sequence, 1)
    taking = request isa MarketOrder || request.marketable || any(order_queue(book,-side)) do opposite
        opposite.quantity > 0 && opposite.owner !== owner &&
            (side > 0 ? opposite.price <= price : opposite.price >= price)
    end
    kind = request isa MarketOrder ? :market : taking ? :marketable_limit : :limit
    order = RestingOrder(id, owner, asset, side, price, units, time, rank, sequence, expiry, kind, request.tif, nothing)
    reserved = side > 0 ? account.open_bids : account.open_asks
    reserved[asset] += units
    book.active[id] = order
    push!(get!(book.by_owner, owner, Set{Int}()), id)
    if !isnothing(expiry)
        push!(get!(book.expirations, expiry, Int[]), id)
    end
    if taking
        push!(book.pending, order)
        book.pending_count += 1
    end
    market.record_ledger && push!(market.outcomes, OrderOutcome(time, rank, asset, owner, id, :accepted))
    try
        match_order!(market, book, order, time, rank)
        if order.quantity > 0 && !taking
            if own_remainder_crosses(book, order)
                remove_quantity!(market, book, owner, id, typemax(Int), time, rank; status = :self_cross_remainder)
            else
                order.resting_priority = (time,rank,sequence)
                insert_resting_order!(book, order)
            end
        end
    catch
        haskey(book.active, id) && remove_quantity!(market, book, owner, id, typemax(Int), time, rank; status = :numeric_failure)
        compact_queues!(book)
        rethrow()
    end
    compact_queues!(book)
    drain_pending!(market, book, time, rank)
    return id
end

# Final-step execution precedes expiry, and only IDs in this asset's due bucket are inspected.
function end_latency_step!(market::Market, book::OrderBook, time::Int, rank::Int, final_rank::Int)
    drain_pending!(market, book, time, rank)
    due = pop!(book.expirations, (time, rank), Int[])
    for id in due
        order = get(book.active, id, nothing)
        isnothing(order) && continue
        remove_quantity!(market, book, order.owner, id, typemax(Int), time, rank; status = :expired)
    end
    !isempty(due) && compact_queues!(book)
    rank == final_rank && convert_surviving_limits!(market,book,time,rank)
    return nothing
end

# Only surviving GTC/future-DATE taking limits become passive, after matching and expiration.
# Stable IDs/commitments survive; the new resting priority is allocated at this conversion boundary.
function convert_surviving_limits!(market::Market, book::OrderBook, time::Int, rank::Int)
    ids = [order.id for order in book.pending if order.quantity > 0 && order.kind === :marketable_limit &&
        (order.tif isa GTC || order.tif isa DATE && order.tif.tick > time)]
    for id in ids
        order = get(book.active,id,nothing)
        isnothing(order) && continue
        if own_remainder_crosses(book,order)
            remove_quantity!(market,book,order.owner,id,typemax(Int),time,rank;status=:self_cross_remainder)
            continue
        end
        order.kind = :limit
        book.pending_count -= 1
        sequence = market.next_sequence
        market.next_sequence = Base.checked_add(sequence,1)
        order.resting_priority = (time,rank,sequence)
        insert_resting_order!(book,order)
        market.record_ledger && push!(market.outcomes,OrderOutcome(time,rank,book.asset,order.owner,id,:converted))
        # The newly passive quote activates later pending instructions before the next conversion.
        drain_pending!(market,book,time,rank)
    end
    compact_queues!(book)
    return nothing
end
