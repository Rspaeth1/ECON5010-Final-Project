# Check that the account is registered, tracks this asset, and uses the book's quantity grid.
function validate_account_for_book(book::LiveOrderBook, market::Market, account::Account)
    market_account(market, account.id) === account || throw(ArgumentError("order account must belong to the market"))
    account.quantity_tick == book.quantity_tick || throw(ArgumentError("account and book quantity ticks must match"))
    checkbounds(account.inventory, book.asset)
    return
end

# An eligible resting price is at or below a buy limit or at or above a sell limit.
price_satisfies_limit(price::Float64, side::Int, limit::Float64) = side > 0 ? price <= limit : price >= limit

# Reserve the accepted quantity and cash, then insert the unfilled limit remainder.
function post_resting_limit!(book::LiveOrderBook, market::Market, maker::Account, side::Int,
                             requested::Int, price::Float64, time::Int)
    asset = book.asset
    balance = order_balance(maker, asset)
    units = min(requested, position_room(maker, balance, side))
    iszero(units) && return

    if !market.unlimited_margin
        units = funded_resting_ticks(market, maker, asset, balance, side, price, units, book.price_tick)
    end
    iszero(units) && return
    reserved_cash = resting_order_cash(market, maker, side, price, units, book.price_tick)
    reserve_order_ticks!(maker, asset, side, units, reserved_cash)
    resting = RestingOrder(maker.id, price, units, time, reserved_cash)
    insert_resting_order!(order_queue(book, side), side, resting)
    return
end

# Release pending capacity and funds when an agent explicitly cancels its orders.
function cancel_limit_orders!(book::LiveOrderBook, market::Market, maker::Account)
    validate_account_for_book(book, market, maker)
    removed = 0
    for side in (1, -1)
        queue = order_queue(book, side)
        before = length(queue)
        filter!(queue) do order
            if order.owner === maker.id
                reserve_order_ticks!(maker, book.asset, side, -order.quantity, -order.reserved_cash)
                return false
            end
            return true
        end
        removed += before - length(queue)
    end
    return removed
end

# Check the incoming order against the live account and order book.
function check_taker_order_admission(market::Market, customer::Account, order::Union{MarketOrder,LimitOrder},
                                     book::LiveOrderBook)
    validate_account_for_book(book, market, customer)
    balance = order_balance(customer, book.asset)
    signed_ticks = signed_order_ticks(customer, order.signed_quantity)
    side, requested = signed_ticks < 0 ? -1 : 1, abs(signed_ticks)
    remaining = min(requested, position_room(customer, balance, side))
    queue = order_queue(book, -side)
    rounding = side > 0 ? RoundDown : RoundUp
    if order isa MarketOrder
        if isnothing(order.level)
            best = best_resting_order(book_view(book, customer.id), -side)
            indices = isnothing(best) ? (1:0) : resting_level_indices(queue, best.price)
        else
            level = price_on_tick_grid(order.level, book, rounding)
            indices = resting_level_indices(queue, level)
        end
        limit = nothing
    else
        # A limit starts at the best price and stops when the queue reaches an ineligible price.
        indices = eachindex(queue)
        limit = price_on_tick_grid(order.price, book, rounding)
    end
    iszero(remaining) && return (ticks = 0, start = first(indices), requested = signed_ticks)

    # Validate the requested size against the quantities and cash available at submission.
    funded = !market.unlimited_margin
    other_collateral = funded ? total_short_collateral(customer, book.asset, balance) - balance.collateral : 0.0
    admitted = 0
    for index in indices
        resting = queue[index]
        !isnothing(limit) && !price_satisfies_limit(resting.price, side, limit) && break
        resting.owner === customer.id && continue  # The customer's own orders stay in the queue.
        units = min(remaining, resting.quantity)
        if funded
            checked = funded_trade(customer, balance, other_collateral, side, resting.price, units,
                market.fees.taker_rate, book.price_tick)
            admitted += checked.ticks
            balance = checked.balance
            checked.ticks < units && break
        else
            admitted += units
        end
        remaining -= units
        iszero(remaining) && break
    end
    return (ticks = side * admitted, start = first(indices), requested = signed_ticks)
end

# Settle the admitted quantity at the resting prices and reduce the filled orders in the queue.
function apply_taker_fills!(market::Market, customer::Account, time::Int, admitted::Int,
                            index::Int, book::LiveOrderBook)
    admitted == 0 && return
    asset = book.asset
    side = sign(admitted)
    queue = order_queue(book, -side)
    remaining = abs(admitted)
    while remaining > 0
        order = queue[index]
        if order.owner === customer.id
            index += 1  # Skip the same orders as admission without changing their position or reservations.
            continue
        end
        maker = market_account(market, order.owner)
        units = min(remaining, order.quantity)
        buyer, seller = side > 0 ? (customer, maker) : (maker, customer)
        # Releasing the difference of whole-order reservations preserves fee rounding on later partial fills.
        reserved_cash = resting_order_cash(market, maker, -side, order.price, order.quantity - units, book.price_tick)
        reserve_order_ticks!(maker, asset, -side, -units, reserved_cash - order.reserved_cash)
        settle_fill!(market, buyer, seller, time, asset, side, order.price, units, book.price_tick)

        if units == order.quantity
            deleteat!(queue, index)
        else
            # A partially filled order keeps its original position in the queue.
            queue[index] = RestingOrder(order.owner, order.price, order.quantity - units, order.time,
                reserved_cash)
        end
        remaining -= units
    end
    return
end

# Submit a market order at its chosen price with the unfilled quantity canceled.
function submit_order!(market::Market, customer::Account, time::Int, order::MarketOrder,
                       book::LiveOrderBook)::Float64
    admitted = check_taker_order_admission(market, customer, order, book)
    apply_taker_fills!(market, customer, time, admitted.ticks, admitted.start, book)
    return quantity_units(customer, admitted.ticks)
end

# Match a limit at resting prices before posting any remainder. IOC cancels the remainder.
function submit_order!(market::Market, customer::Account, time::Int, order::LimitOrder,
                       book::LiveOrderBook; ioc::Bool = false)::Float64
    admission = check_taker_order_admission(market, customer, order, book)
    apply_taker_fills!(market, customer, time, admission.ticks, admission.start, book)
    remaining = admission.requested - admission.ticks
    if !ioc && !iszero(remaining)
        side = sign(remaining)
        price = price_on_tick_grid(order.price, book, side > 0 ? RoundDown : RoundUp)
        if !market.unlimited_margin
            opposite = best_resting_order(book_view(book, customer.id), -side)
            # Cash-rejected taking quantity cannot rest across eligible outside liquidity.
            !isnothing(opposite) && price_satisfies_limit(opposite.price, side, price) &&
                return quantity_units(customer, admission.ticks)
        end
        post_resting_limit!(book, market, customer, side, abs(remaining), price, time)
    end
    return quantity_units(customer, admission.ticks)
end
