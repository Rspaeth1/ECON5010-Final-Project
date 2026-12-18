# Shared read-only order construction and fill forecasts; strategies choose their own trading objectives.
# Build a best-level market request when a policy supplies no custom order builder.
market_order_at_best_price(quantity::Real, book::OrderBook) = MarketOrder(quantity)

# Build the desired order from other participants' quotes and avoid crossing the trader's own limits.
function build_agent_order(builder, quantity::Real, book::OrderBook, trader::Account)
    order = builder(quantity, book_view(book, trader.id))
    order isa LimitOrder || return order
    ticks = signed_order_ticks(trader, order.signed_quantity)
    iszero(ticks) && return nothing
    side = sign(ticks)
    price = price_on_tick_grid(order.price, book, side > 0 ? RoundDown : RoundUp)
    # Own-order inspection is explicit because it is a constraint on this policy's proposed order.
    full = book_view(book, trader.id; include_own = true)
    for resting in order_queue(full, -side)
        resting.owner === trader.id || continue
        (side > 0 ? price >= resting.price : price <= resting.price) && return nothing
    end
    return order
end

# Express an observed execution as cash paid per unit for a buy or cash received for a sale.
function fee_adjusted_execution_price(market::Market, book::OrderBook, side::Int,
                                      price::Float64, quantity::Float64; maker::Bool = false)
    quantity > 0 || throw(ArgumentError("a fee-adjusted price needs positive quantity"))
    rate = maker ? market.fees.maker_rate : market.fees.taker_rate
    return price + side * execution_fee(rate, price, quantity, book.price_tick) / quantity
end

# Convert a policy's net price target into a gross limit that covers the chosen role's fee.
function fee_adjusted_limit_price(target::Float64, side::Int, quantity::Float64,
                                  rate::Float64, book::OrderBook)
    rounding = side > 0 ? RoundDown : RoundUp
    price = price_on_tick_grid(target, book, rounding)
    fee = execution_fee(rate, price, quantity, book.price_tick)
    iszero(fee) && return price
    candidate = price_on_tick_grid(target - side * fee / quantity, book, rounding)
    adjusted = candidate + side * execution_fee(rate, candidate, quantity, book.price_tick) / quantity
    (side > 0 ? adjusted <= target : adjusted >= target) && return candidate
    # The unrounded rate supplies a conservative bound when increasing the price also increases its fee.
    denominator = 1 + side * sign(target) * rate
    denominator > 0 || return nothing  # No quote can meet this net target at the configured fee rate.
    return price_on_tick_grid(target / denominator, book, rounding)
end

# Size an immediate request against visible liquidity, inventory room, and fee-inclusive funding.
function constrain_agent_order(market::Market, account::Account, order::MarketOrder, book::OrderBook)
    forecast = forecast_immediate_fills(market, account, order, book, order_balance(account, book.asset))
    iszero(forecast.ticks) && return nothing
    return MarketOrder(quantity_units(account, forecast.ticks), order.level)
end

# A projected fill spans resting orders in price-time order and leaves the taker's own orders in place.
struct FilledOrderRange
    first_index::Int  # First order reached in the resting queue
    last_index::Int  # Last order reached in the resting queue
    last_fill_ticks::Int  # Quantity ticks taken from that last order
    taker::Union{Nothing,Symbol}  # Owner whose resting orders were skipped in this range
end

# An empty interval leaves every order unchanged.
FilledOrderRange() = FilledOrderRange(1, 0, 0, nothing)

# Return the remaining resting order after a projected fill, or nothing if it was fully filled.
function resting_order_after_fill(order::RestingOrder, index::Int, filled::FilledOrderRange,
                                  market::Market, book::LiveOrderBook, side::Int)::Union{Nothing,RestingOrder}
    filled.first_index <= index <= filled.last_index || return order
    order.owner === filled.taker && return order
    index < filled.last_index && return nothing
    units = order.quantity - filled.last_fill_ticks
    iszero(units) && return nothing
    cash = resting_order_cash(market, market_account(market, order.owner), side, order.price, units, book.price_tick)
    return RestingOrder(order.owner, order.price, units, order.time, cash)
end

# Preserve the order and fragmentation of projected passive fills so rounded fees match each execution.
struct ProjectedPassiveFill
    owner::Symbol  # Account whose resting order would fill
    side::Int  # +1 for a passive bid buying, -1 for a passive ask selling
    price::Float64  # Gross execution price before either side's fee
    ticks::Int  # Quantity ticks in this individual projected fill
    released_cash::Float64  # Old reservation less the remaining order's reservation
end

# A forecast reads surviving live orders alongside the proposed quotes without changing either queue.
mutable struct ProjectedOrderQueue <: AbstractVector{RestingOrder}
    original::Vector{RestingOrder}  # Live resting orders in price-time order
    replacements::Vector{RestingOrder}  # Proposed orders already sorted for this side
    canceled_owner::Symbol  # Old quotes belonging to this agent are replaced.
    fill::FilledOrderRange  # Orders taken by the proposed entry before repricing
    side::Int  # Positive for the bid queue and negative for the ask queue
    first_original::Int  # First live index that could remain after the projected replacement trades
    first_original_taken::Int  # Additional ticks the replacements take from that order
    market::Market  # Read-only account registry and exchange fee schedule
    source::LiveOrderBook  # Original book supplies instrument metadata
    passive_fills::Vector{ProjectedPassiveFill}  # Shared by both projected sides in execution order
end

# Allow strategies to read a projected resting order at a vector index.
Base.IndexStyle(::Type{ProjectedOrderQueue}) = IndexLinear()

# Skip the replaced owner's old orders and any quantity already taken by the proposed entry.
function surviving_order(queue::ProjectedOrderQueue, index::Int)
    order = queue.original[index]
    order.owner === queue.canceled_owner && return nothing
    surviving = resting_order_after_fill(order, index, queue.fill, queue.market, queue.source, queue.side)
    if !isnothing(surviving) && index == queue.first_original && queue.first_original_taken > 0
        taken = FilledOrderRange(index, index, queue.first_original_taken, nothing)
        return resting_order_after_fill(surviving, index, taken, queue.market, queue.source, queue.side)
    end
    return surviving
end

# Advance only the projected cursor and record the passive fills implied by this proposed order.
function consume_projected_orders!(queue::ProjectedOrderQueue, ticks::Int)
    for index in queue.first_original:length(queue.original)
        order = surviving_order(queue, index)
        isnothing(order) && continue
        units = min(ticks, order.quantity)
        cash_after = resting_order_cash(queue.market, market_account(queue.market, order.owner),
            queue.side, order.price, order.quantity - units, queue.source.price_tick)
        push!(queue.passive_fills, ProjectedPassiveFill(order.owner, queue.side, order.price,
            units, order.reserved_cash - cash_after))
        if ticks < order.quantity
            prior = index == queue.first_original ? queue.first_original_taken : 0
            queue.first_original, queue.first_original_taken = index, prior + ticks
            return
        end
        ticks -= order.quantity
        queue.first_original, queue.first_original_taken = index + 1, 0
        iszero(ticks) && return
    end
end

# Count the surviving orders and proposed quotes in this queue.
function Base.size(queue::ProjectedOrderQueue)
    survivors = count(index -> !isnothing(surviving_order(queue, index)), queue.first_original:length(queue.original))
    return (survivors + length(queue.replacements),)
end

# Merge in price order. At equal prices, existing orders precede the proposed replacements.
function Base.iterate(queue::ProjectedOrderQueue, state::Tuple{Int,Int} = (queue.first_original, 1))
    old_index, new_index = state
    original = nothing
    while old_index <= length(queue.original)
        original = surviving_order(queue, old_index)
        isnothing(original) || break
        old_index += 1
    end
    if new_index > length(queue.replacements)
        isnothing(original) && return nothing
        return (original, (old_index + 1, new_index))
    end
    replacement = queue.replacements[new_index]
    if !isnothing(original) && (queue.side > 0 ? original.price >= replacement.price : original.price <= replacement.price)
        return (original, (old_index + 1, new_index))
    end
    return (replacement, (old_index, new_index + 1))
end

# Checking the best available price only needs the first surviving or proposed order.
Base.isempty(queue::ProjectedOrderQueue) = isnothing(iterate(queue))

# Resolve an index against the merged ordering without allocating a list of surviving orders.
function Base.getindex(queue::ProjectedOrderQueue, index::Int)
    if index > 0
        for (rank, order) in enumerate(queue)
            rank == index && return order
        end
    end
    throw(BoundsError(queue, index))
end

# Keep a read-only book view after the incoming order fills and one account replaces its resting orders.
function projected_order_book(market::Market, book::LiveOrderBook, incoming_side::Int, fill::FilledOrderRange, owner::Symbol,
                              bids::Vector{RestingOrder}, asks::Vector{RestingOrder})
    passive_fills = ProjectedPassiveFill[]
    projected_bids = ProjectedOrderQueue(book.bids, bids, owner, incoming_side < 0 ? fill : FilledOrderRange(),
        1, 1, 0, market, book, passive_fills)
    projected_asks = ProjectedOrderQueue(book.asks, asks, owner, incoming_side > 0 ? fill : FilledOrderRange(),
        -1, 1, 0, market, book, passive_fills)
    return OrderBook(book.asset, projected_bids, projected_asks, book.price_tick, book.quantity_tick)
end

# Estimate the executable quantity, cash, and inventory from the visible prices and supplied balance.
function forecast_immediate_fills(market::Market, trader::Account, order::Union{MarketOrder,LimitOrder},
                             book::OrderBook, balance::OrderBalance)
    signed_ticks = signed_order_ticks(trader, order.signed_quantity)
    side = signed_ticks < 0 ? -1 : 1
    remaining = min(abs(signed_ticks), position_room(trader, balance, side))
    queue = order_queue(book, -side)
    rounding = side > 0 ? RoundDown : RoundUp
    if order isa MarketOrder
        if isnothing(order.level)
            best = best_resting_order(book_view(book, trader.id), -side)
            eligible = isnothing(best) ? (1:0) : resting_level_indices(queue, best.price)
        else
            level = price_on_tick_grid(order.level, book, rounding)
            eligible = resting_level_indices(queue, level)
        end
        limit = nothing
    else
        eligible = eachindex(queue)
        limit = price_on_tick_grid(order.price, book, rounding)
    end
    iszero(remaining) && return (ticks = 0, start = first(eligible), requested = signed_ticks, balance = balance)

    # Short collateral on the other assets stays fixed as this order fills.
    funded = !market.unlimited_margin
    other_collateral = funded ? total_short_collateral(trader, book.asset, balance) - balance.collateral : 0.0
    filled_ticks = 0
    for index in eligible
        resting = queue[index]
        if !isnothing(limit) && (side > 0 ? resting.price > limit : resting.price < limit)
            break  # Later prices are less favorable for this proposed trade.
        end
        resting.owner === trader.id && continue  # The trader cannot take its own resting quantity.
        units = min(remaining, resting.quantity)
        if funded
            affordable = funded_trade(trader, balance, other_collateral, side, resting.price, units,
                market.fees.taker_rate, book.price_tick)
            filled_ticks += affordable.ticks
            balance = affordable.balance
            affordable.ticks < units && break
        else
            filled_ticks += units
            fee = execution_fee(market.fees.taker_rate, resting.price, quantity_units(trader, units), book.price_tick)
            balance = trade_balance(trader, balance, side, resting.price, units, false, fee)
        end
        remaining -= units
        iszero(remaining) && break
    end
    return (ticks = side * filled_ticks, start = first(eligible), requested = signed_ticks, balance = balance)
end

# Read the effect on any resting owner without changing that account or the book.
function forecast_resting_owner_balance(market::Market, book::LiveOrderBook, maker::Account, taker::Symbol, entry_fill)
    balance = order_balance(maker, book.asset)
    iszero(entry_fill.ticks) && return balance, FilledOrderRange()

    side = sign(entry_fill.ticks)
    queue = order_queue(book, -side)
    remaining = abs(entry_fill.ticks)
    for index in entry_fill.start:length(queue)
        resting = queue[index]
        resting.owner === taker && continue
        units = min(remaining, resting.quantity)
        if resting.owner === maker.id
            cash_after = resting_order_cash(market, maker, -side, resting.price, resting.quantity - units, book.price_tick)
            balance = reserve_balance(maker, book.asset, balance, -side, -units, cash_after - resting.reserved_cash)
            fee = execution_fee(market.fees.maker_rate, resting.price, quantity_units(maker, units), book.price_tick)
            balance = trade_balance(maker, balance, -side, resting.price, units, !market.unlimited_margin, fee)
        end
        remaining -= units
        iszero(remaining) && return balance, FilledOrderRange(entry_fill.start, index, units, taker)
    end
    error("forecasted quantity exceeds the resting queue")
end

# Forecast any owner's replacement limits in the submission order supplied by its policy.
function project_book_after_cancel_replace(market::Market, maker::Account, time::Int, book::LiveOrderBook,
                                          entry_side::Int, fill::FilledOrderRange, balance::OrderBalance,
                                          limit_orders; orders_out::Union{Nothing,Vector{LimitOrder}} = nothing)
    asset = book.asset
    for side in (1, -1)
        consumed = side == -entry_side ? fill : FilledOrderRange()
        for (index, order) in enumerate(order_queue(book, side))
            order.owner === maker.id || continue
            remaining = resting_order_after_fill(order, index, consumed, market, book, side)
            isnothing(remaining) && continue
            balance = reserve_balance(maker, asset, balance, side, -remaining.quantity, -remaining.reserved_cash)
        end
    end

    # Keep surviving live orders in a read-only view with the proposed replacements.
    bids, asks = RestingOrder[], RestingOrder[]
    surviving = projected_order_book(market, book, entry_side, fill, maker.id, bids, asks)
    best_bid = best_resting_order(surviving, 1)
    best_ask = best_resting_order(surviving, -1)
    funded = !market.unlimited_margin
    for limit in limit_orders
        ticks = signed_order_ticks(maker, limit.signed_quantity)
        side = ticks < 0 ? -1 : 1
        price = price_on_tick_grid(limit.price, book, side > 0 ? RoundDown : RoundUp)
        units = min(abs(ticks), position_room(maker, balance, side))
        iszero(units) && continue
        filled = 0
        opposite = side > 0 ? best_ask : best_bid
        if !isnothing(opposite) && (side > 0 ? opposite.price <= price : opposite.price >= price)
            # A replacement can use up opposing liquidity before any of its remainder can rest.
            sweep = forecast_immediate_fills(market, maker, limit, surviving, balance)
            if !iszero(sweep.ticks)
                consume_projected_orders!(order_queue(surviving, -side), abs(sweep.ticks))
            end
            balance = sweep.balance
            filled = abs(sweep.ticks)
            units -= abs(sweep.ticks)
            opposite = best_resting_order(surviving, -side)
            if side > 0
                best_ask = opposite
            else
                best_bid = opposite
            end
        end
        if funded && !isnothing(opposite) && (side > 0 ? opposite.price <= price : opposite.price >= price)
            units = 0  # An unfunded aggressive remainder cannot become a crossed passive order.
        end
        if funded
            units = funded_resting_ticks(market, maker, asset, balance, side, price, units, book.price_tick)
        end
        if !isnothing(orders_out) && filled + units > 0
            push!(orders_out, LimitOrder(quantity_units(maker, side * (filled + units)), price))
        end
        iszero(units) && continue
        reserved_cash = resting_order_cash(market, maker, side, price, units, book.price_tick)
        balance = reserve_balance(maker, asset, balance, side, units, reserved_cash)
        order = RestingOrder(maker.id, price, units, time, reserved_cash)
        if side > 0
            insert_resting_order!(bids, side, order)
            (isnothing(best_bid) || price > best_bid.price) && (best_bid = order)
        else
            insert_resting_order!(asks, side, order)
            (isnothing(best_ask) || price < best_ask.price) && (best_ask = order)
        end
    end
    return surviving
end

# Prepare a replacement batch with independent same-side reservations and no live-state changes.
function constrain_agent_replacements(market::Market, account::Account, book::LiveOrderBook, orders, time::Int)
    accepted = LimitOrder[]
    project_book_after_cancel_replace(market, account, time, book, 0, FilledOrderRange(),
        order_balance(account, book.asset), orders; orders_out = accepted)
    return accepted
end

# Account for an owner's passive fills in their projected execution order, with maker fees per fill.
function forecast_resting_fill_balance(market::Market, trader::Account, balance::OrderBalance,
                                       future_book::OrderBook)
    for fill in future_book.bids.passive_fills
        fill.owner === trader.id || continue
        balance = reserve_balance(trader, future_book.asset, balance, fill.side, -fill.ticks, -fill.released_cash)
        fee = execution_fee(market.fees.maker_rate, fill.price, quantity_units(trader, fill.ticks), future_book.price_tick)
        balance = trade_balance(trader, balance, fill.side, fill.price, fill.ticks, !market.unlimited_margin, fee)
    end
    return balance
end



