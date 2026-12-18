# The informed interface reveals the first nonzero market event inside the authorized window.
struct ShockSignal
    time::Int
    jump_time::Int  # First public tick at or after the event, when the policy can attempt its exit
    next_jump::Float64  # Signed log-price mark of this individual event
    event_time::Float64  # Exact continuous event time
end

# Researcher fixtures can provide a signal located exactly at a public tick.
ShockSignal(time::Int, jump_time::Int, mark::Real) = ShockSignal(time, jump_time, Float64(mark), Float64(jump_time))

# Inspect only market event times and marks in (time, time + lookahead].
function informed_jump_signal(path::ReferencePath, time::Int, lookahead::Int = 1)
    time in simulation_timestamps(path) || throw(BoundsError(simulation_timestamps(path), time))
    lookahead >= 0 || throw(ArgumentError("the informed trader's lookahead must be nonnegative"))
    last_time = time + min(lookahead, last(simulation_timestamps(path)) - time)
    # Locate the first future event without rescanning the past schedule on every public tick.
    low, high = 1, length(path.events)
    while low <= high
        middle = low + div(high - low, 2)
        if path.events[middle].time <= time
            low = middle + 1
        else
            high = middle - 1
        end
    end
    for index in low:length(path.events)
        event = path.events[index]
        event.time > last_time && break
        iszero(event.mark) && continue
        return ShockSignal(time, ceil(Int, event.time), event.mark, event.time)
    end
    return ShockSignal(time, 0, 0.0)
end

# Keep the planned exit date for each asset so a position stays tied to its own shock.
struct InformedTradingState
    exit_dates::Vector{Int}  # Zero means the trader has no position scheduled to close.
end

# Start with no positions or planned exits.
InformedTradingState(n_assets::Int) = InformedTradingState(zeros(Int, n_assets))

# Keep one account and one set of exit dates across all of the informed trader's assets.
struct InformedTrader <: TradingAgent
    account::Account  # Account used for entry and exit orders
    state::InformedTradingState  # Pending exit dates for this account
    forecast_dealers::Vector{Dealer}  # Dealer whose quotes are projected for each asset
end

# Set up the baseline forecast to reprice the designated dealer's quotes.
function InformedTrader(config::RunConfig, forecast_dealers::Vector{Dealer})
    account = open_agent_account(config, :informed, config.flow.informed_limit, config.flow.informed_fee)
    return InformedTrader(account, InformedTradingState(length(forecast_dealers)), forecast_dealers)
end

# Close all due positions assigned to a rank before considering entries at that rank.
agent_group(::InformedTrader) = :informed
batch_agent_turns(::InformedTrader) = true

# Translate the authorized log-jump signal using static own-asset market exposures.
function agent_settings(::InformedTrader, config)
    exposures = [(loading_1 = pair.loading_1, loading_2 = pair.loading_2) for pair in config.pairs]
    return (flow = config.flow, pairs = exposures)
end

# Use the best resting level unless the informed policy chooses another order.
market_order_at_best_price(quantity::Real, book::OrderBook) = MarketOrder(quantity)

# Build the desired order from other participants' quotes and avoid crossing the trader's own limits.
function informed_order(builder, quantity::Real, book::OrderBook, trader::Account)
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

# Resume at the next asset after the executor reports a result for this phase.
struct InformedTurnCursor{E,X}
    signal::ShockSignal  # First market jump visible on this turn
    phase::Symbol  # Close due positions before looking for entries.
    next_index::Int  # Index within the assets assigned to this rank
    entry_order::E  # Build an order for a proposed entry.
    exit_order::X  # Build an order to close an existing position.
end

# Start with the first asset and let the policy choose how it builds entries and exits.
function informed_turn_state(signal::ShockSignal; entry_order = market_order_at_best_price, exit_order = market_order_at_best_price)
    return InformedTurnCursor(signal, :exit, 1, entry_order, exit_order)
end

# Compute the authorized jump signal in the simulator before handing policy inputs to the trader.
agent_information(::InformedTrader, context::TradingContext) =
    informed_jump_signal(context.path, context.time, context.config.flow.informed_lookahead)

# Read the already-authorized signal once for the current turn.
function agent_turn_state(::InformedTrader, context::AgentContext)
    return informed_turn_state(context.information)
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
function resting_order_after_fill(order::RestingOrder, index::Int,
                                  filled::FilledOrderRange)::Union{Nothing,RestingOrder}
    filled.first_index <= index <= filled.last_index || return order
    order.owner === filled.taker && return order
    index < filled.last_index && return nothing
    units = order.quantity - filled.last_fill_ticks
    return iszero(units) ? nothing : RestingOrder(order.owner, order.price, units, order.time, order.cash_per_tick)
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
end

# Allow strategies to read a projected resting order at a vector index.
Base.IndexStyle(::Type{ProjectedOrderQueue}) = IndexLinear()

# Skip the replaced owner's old orders and any quantity already taken by the proposed entry.
function surviving_order(queue::ProjectedOrderQueue, index::Int)
    order = queue.original[index]
    order.owner === queue.canceled_owner && return nothing
    surviving = resting_order_after_fill(order, index, queue.fill)
    if !isnothing(surviving) && index == queue.first_original && queue.first_original_taken > 0
        taken = FilledOrderRange(index, index, queue.first_original_taken, nothing)
        return resting_order_after_fill(surviving, index, taken)
    end
    return surviving
end

# Advance the local queue cursor past quantities the dealer is expected to take on repricing.
function consume_projected_orders!(queue::ProjectedOrderQueue, ticks::Int)
    for index in queue.first_original:length(queue.original)
        order = surviving_order(queue, index)
        isnothing(order) && continue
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
function projected_order_book(book::LiveOrderBook, incoming_side::Int, fill::FilledOrderRange, owner::Symbol,
                              bids::Vector{RestingOrder}, asks::Vector{RestingOrder})
    projected_bids = ProjectedOrderQueue(book.bids, bids, owner, incoming_side < 0 ? fill : FilledOrderRange(), 1, 1, 0)
    projected_asks = ProjectedOrderQueue(book.asks, asks, owner, incoming_side > 0 ? fill : FilledOrderRange(), -1, 1, 0)
    return OrderBook(book.asset, projected_bids, projected_asks, book.price_tick, book.quantity_tick)
end

# Estimate the executable quantity, cash, and inventory from the visible prices and supplied balance.
function forecast_taker_fill(market::Market, trader::Account, order::Union{MarketOrder,LimitOrder},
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
            affordable = funded_trade(trader, balance, other_collateral, side, resting.price, units)
            filled_ticks += affordable.ticks
            balance = affordable.balance
            affordable.ticks < units && break
        else
            filled_ticks += units
            balance = trade_balance(trader, balance, side, resting.price, units, false)
        end
        remaining -= units
        iszero(remaining) && break
    end
    return (ticks = side * filled_ticks, start = first(eligible), requested = signed_ticks, balance = balance)
end

# Return one maker's projected balance and the queue range consumed by the forecasted entry.
function project_maker_fills(market::Market, book::LiveOrderBook, maker::Account, taker::Symbol, entry_fill)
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
            balance = reserve_balance(maker, book.asset, balance, -side, -units, resting.cash_per_tick)
            balance = trade_balance(maker, balance, -side, resting.price, units, !market.unlimited_margin)
        end
        remaining -= units
        iszero(remaining) && return balance, FilledOrderRange(entry_fill.start, index, units, taker)
    end
    error("forecasted quantity exceeds the resting queue")
end

# Forecast the dealer's replacement limits against the quotes left by the proposed entry.
function project_book_after_cancel_replace(market::Market, maker::Account, time::Int, book::LiveOrderBook,
                                          entry_side::Int, fill::FilledOrderRange, balance::OrderBalance,
                                          limit_orders)
    asset = book.asset
    for side in (1, -1)
        consumed = side == -entry_side ? fill : FilledOrderRange()
        for (index, order) in enumerate(order_queue(book, side))
            order.owner === maker.id || continue
            remaining = resting_order_after_fill(order, index, consumed)
            isnothing(remaining) && continue
            balance = reserve_balance(maker, asset, balance, side, -remaining.quantity, remaining.cash_per_tick)
        end
    end

    # Keep surviving live orders in a read-only view with the proposed replacements.
    bids, asks = RestingOrder[], RestingOrder[]
    surviving = projected_order_book(book, entry_side, fill, maker.id, bids, asks)
    best_bid = best_resting_order(surviving, 1)
    best_ask = best_resting_order(surviving, -1)
    funded = !market.unlimited_margin
    for limit in limit_orders
        ticks = signed_order_ticks(maker, limit.signed_quantity)
        side = ticks < 0 ? -1 : 1
        price = price_on_tick_grid(limit.price, book, side > 0 ? RoundDown : RoundUp)
        units = min(abs(ticks), position_room(maker, balance, side))
        iszero(units) && continue
        opposite = side > 0 ? best_ask : best_bid
        if !isnothing(opposite) && (side > 0 ? opposite.price <= price : opposite.price >= price)
            # A replacement can use up opposing liquidity before any of its remainder can rest.
            sweep = forecast_taker_fill(market, maker, limit, surviving, balance)
            if !iszero(sweep.ticks)
                consume_projected_orders!(order_queue(surviving, -side), abs(sweep.ticks))
            end
            balance = sweep.balance
            units -= abs(sweep.ticks)
            opposite = best_resting_order(surviving, -side)
            if side > 0
                best_ask = opposite
            else
                best_bid = opposite
            end
        end
        iszero(units) && continue
        cash_per_tick = funded ? order_cash_per_tick(maker, side, price) : 0.0
        if funded
            units = funded_resting_ticks(maker, asset, balance, units, cash_per_tick)
        end
        iszero(units) && continue
        balance = reserve_balance(maker, asset, balance, side, units, cash_per_tick)
        order = RestingOrder(maker.id, price, units, time, cash_per_tick)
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

# Include fills of the informed trader's resting orders caused by the projected dealer update.
function forecast_resting_fill_balance(market::Market, trader::Account, balance::OrderBalance,
                                       future_book::OrderBook)
    # Dealer ladders submit bids before asks, so the trader's resting asks are reached first.
    for side in (-1, 1)
        queue = order_queue(future_book, side)
        for (index, order) in enumerate(queue.original)
            order.owner === trader.id || continue
            remaining = index < queue.first_original ? nothing : surviving_order(queue, index)
            filled = order.quantity - (isnothing(remaining) ? 0 : remaining.quantity)
            iszero(filled) && continue
            balance = reserve_balance(trader, future_book.asset, balance, side, -filled, order.cash_per_tick)
            balance = trade_balance(trader, balance, side, order.price, filled, !market.unlimited_margin)
        end
    end
    return balance
end

# Estimate closing cash when the projected book can fill the entire exit.
function projected_cash_after_full_exit(market::Market, trader::Account, book::LiveOrderBook, signal::ShockSignal,
                             move::Float64, dealer::Dealer, exit_order, trader_balance::OrderBalance,
                             maker_balance::OrderBalance, entry_side::Int, filled_orders::FilledOrderRange)
    if iszero(trader_balance.inventory) && iszero(trader_balance.bids) && iszero(trader_balance.asks)
        return trader_balance.cash
    end

    ladder = dealer_ladder(dealer.account, book, dealer.reference_price + move, dealer.spec,
        dealer.horizon, dealer.depth; inventory = maker_balance.inventory)
    future_book = project_book_after_cancel_replace(market, dealer.account, signal.jump_time, book, entry_side,
        filled_orders, maker_balance, ladder)
    if !iszero(trader_balance.bids) || !iszero(trader_balance.asks)
        trader_balance = forecast_resting_fill_balance(market, trader, trader_balance, future_book)
    end
    quantity = -quantity_units(trader, trader_balance.inventory)
    order = informed_order(exit_order, quantity, future_book, trader)
    isnothing(order) && return iszero(trader_balance.inventory) ? trader_balance.cash : nothing
    exit = forecast_taker_fill(market, trader, order, future_book, trader_balance)
    return iszero(exit.balance.inventory) ? exit.balance.cash : nothing
end

# Return the signed quantity of the largest entry that improves projected closing cash after fees.
function profitable_entry_quantity(market::Market, trader::Account, requested::Float64,
                                   book::LiveOrderBook, signal::ShockSignal, move::Float64,
                                   dealer::Dealer, entry_order, exit_order)
    start = order_balance(trader, book.asset)
    order = informed_order(entry_order, requested, book, trader)
    isnothing(order) && return 0.0
    executable_ticks = forecast_taker_fill(market, trader, order, book, start).ticks
    iszero(executable_ticks) && return 0.0
    # Compare with closing any existing position without a new entry.
    baseline = projected_cash_after_full_exit(market, trader, book, signal, move, dealer, exit_order, start,
        order_balance(dealer.account, book.asset), 0, FilledOrderRange())
    isnothing(baseline) && return 0.0

    for units in abs(executable_ticks):-1:1
        quantity = quantity_units(trader, sign(executable_ticks) * units)
        order = informed_order(entry_order, quantity, book, trader)
        isnothing(order) && continue
        entry = forecast_taker_fill(market, trader, order, book, start)
        quantity_units(trader, entry.ticks) == quantity || continue
        maker_balance, filled_orders = project_maker_fills(market, book, dealer.account, trader.id, entry)
        exit_cash = projected_cash_after_full_exit(market, trader, book, signal, move, dealer, exit_order,
            entry.balance, maker_balance, sign(entry.ticks), filled_orders)
        isnothing(exit_cash) && continue
        exit_cash > baseline + 8 * eps(max(abs(exit_cash), abs(baseline))) && return quantity
    end
    return 0.0
end

# Request one order at a time so each decision uses the balances and quotes after prior fills.
function next_agent_order(agent::InformedTrader, context::AgentContext, assets, cursor::InformedTurnCursor)
    trader = agent.account
    state = agent.state
    signal = cursor.signal
    entry_index = cursor.next_index
    if cursor.phase == :exit
        for index in cursor.next_index:length(assets)
            asset = assets[index]
            exit_date = state.exit_dates[asset]
            0 < exit_date <= signal.time || continue
            # Request the exit against the live book at the shock, and retry remaining units on a later date.
            quantity = -quantity_units(trader, trader.inventory[asset])
            order = informed_order(cursor.exit_order, quantity, context.books[asset], trader)
            isnothing(order) && continue
            return (AgentOrder(asset, order), InformedTurnCursor(signal, :exit, index + 1,
                cursor.entry_order, cursor.exit_order))
        end
        # Hold off on entries if a due exit is still open on any asset in the account.
        any(date -> 0 < date <= signal.time, state.exit_dates) && return nothing
        entry_index = 1
    end
    signal.jump_time > signal.time || return nothing

    size_cap = min(quantity_units(trader, trader.limit), context.config.flow.informed_size)
    position_cap = tick_count(size_cap, trader.quantity_tick)  # Cap the position in quantity ticks.
    for index in entry_index:length(assets)
        asset = assets[index]
        exit_date = state.exit_dates[asset]
        exit_date in (0, signal.jump_time) || continue
        remaining = position_cap - abs(trader.inventory[asset])
        remaining > 0 || continue

        pair = context.config.pairs[cld(asset, 2)]  # Assets are numbered in consecutive pairs.
        exposure = isodd(asset) ? pair.loading_1 : pair.loading_2
        # The signal is a log jump. Convert its own-asset impact to the price units used by quotes.
        move = agent.forecast_dealers[asset].reference_price * expm1(exposure * signal.next_jump)
        isfinite(move) && !iszero(move) || continue
        # The projection needs own reservations as well as the externally visible trading opportunities.
        book = book_view(context.books[asset], trader.id; include_own = true)
        requested = quantity_units(trader, Int(sign(move)) * remaining)
        entry_quantity = profitable_entry_quantity(context.market, trader, requested, book, signal, move,
            agent.forecast_dealers[asset], cursor.entry_order, cursor.exit_order)
        iszero(entry_quantity) && continue
        order = informed_order(cursor.entry_order, entry_quantity, book, trader)
        isnothing(order) && continue
        return (AgentOrder(asset, order), InformedTurnCursor(signal, :entry, index + 1,
            cursor.entry_order, cursor.exit_order))
    end
    return nothing
end

# A completed exit clears its date. An entry schedules an exit only when it actually fills.
function record_order_result!(agent::InformedTrader, ::AgentContext, request::AgentOrder,
                              cursor::InformedTurnCursor, filled)
    asset = request.asset
    if cursor.phase == :exit
        iszero(agent.account.inventory[asset]) && (agent.state.exit_dates[asset] = 0)
    elseif !iszero(filled)
        agent.state.exit_dates[asset] = cursor.signal.jump_time
    end
    return
end
