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
    account = open_agent_account(config, :informed, config.flow.informed_limit)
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

# Estimate closing cash when the projected book can fill the entire exit.
function projected_cash_after_full_exit(market::Market, trader::Account, book::LiveOrderBook, signal::ShockSignal,
                             move::Float64, dealer::Dealer, exit_order, trader_balance::OrderBalance,
                             maker_balance::OrderBalance, entry_side::Int, filled_orders::FilledOrderRange)
    if iszero(trader_balance.inventory) && iszero(trader_balance.bids) && iszero(trader_balance.asks)
        return trader_balance.cash
    end

    ladder = dealer_ladder(dealer.account, book, dealer.reference_price + move, dealer.spec,
        dealer.horizon, dealer.depth; inventory = maker_balance.inventory, fees = market.fees)
    future_book = project_book_after_cancel_replace(market, dealer.account, signal.jump_time, book, entry_side,
        filled_orders, maker_balance, ladder)
    if !iszero(trader_balance.bids) || !iszero(trader_balance.asks)
        trader_balance = forecast_resting_fill_balance(market, trader, trader_balance, future_book)
    end
    quantity = -quantity_units(trader, trader_balance.inventory)
    order = build_agent_order(exit_order, quantity, future_book, trader)
    isnothing(order) && return iszero(trader_balance.inventory) ? trader_balance.cash : nothing
    exit = forecast_immediate_fills(market, trader, order, future_book, trader_balance)
    return iszero(exit.balance.inventory) ? exit.balance.cash : nothing
end

# Return the signed quantity of the largest entry that improves projected closing cash after fees.
function profitable_entry_quantity(market::Market, trader::Account, requested::Float64,
                                   book::LiveOrderBook, signal::ShockSignal, move::Float64,
                                   dealer::Dealer, entry_order, exit_order)
    start = order_balance(trader, book.asset)
    order = build_agent_order(entry_order, requested, book, trader)
    isnothing(order) && return 0.0
    executable_ticks = forecast_immediate_fills(market, trader, order, book, start).ticks
    iszero(executable_ticks) && return 0.0
    # Compare with closing any existing position without a new entry.
    baseline = projected_cash_after_full_exit(market, trader, book, signal, move, dealer, exit_order, start,
        order_balance(dealer.account, book.asset), 0, FilledOrderRange())
    isnothing(baseline) && return 0.0

    for units in abs(executable_ticks):-1:1
        quantity = quantity_units(trader, sign(executable_ticks) * units)
        order = build_agent_order(entry_order, quantity, book, trader)
        isnothing(order) && continue
        entry = forecast_immediate_fills(market, trader, order, book, start)
        quantity_units(trader, entry.ticks) == quantity || continue
        maker_balance, filled_orders = forecast_resting_owner_balance(market, book, dealer.account, trader.id, entry)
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
            order = build_agent_order(cursor.exit_order, quantity, context.books[asset], trader)
            order isa MarketOrder && (order = constrain_agent_order(context.market, trader, order, context.books[asset]))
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
        order = build_agent_order(cursor.entry_order, entry_quantity, book, trader)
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


