# The two private inputs a specialist uses to quote its own asset.
struct SpecialistObservation
    reference_price::Float64  # Reference price used to calculate the quotes
    inventory::Float64  # Current asset units held by the specialist, positive for long
end

# Apply Avellaneda–Stoikov to net cash prices; the order builder adds execution fees afterward.
function quote_asset(spec::DealerSpec, obs::SpecialistObservation, horizon::Float64)::Quote
    isfinite(spec.gamma) && spec.gamma > 0 || throw(ArgumentError("gamma must be finite and positive"))
    isfinite(spec.sigma) && spec.sigma >= 0 || throw(ArgumentError("sigma must be finite and nonnegative"))
    isfinite(spec.k) && spec.k > 0 || throw(ArgumentError("k must be finite and positive"))
    isfinite(horizon) && horizon >= 0 || throw(ArgumentError("the quoting horizon must be finite and nonnegative"))

    # Kappa is the change in the dealer's reservation price per unit of inventory.
    kappa = spec.gamma * spec.sigma^2 * horizon
    reservation_price = obs.reference_price - kappa * obs.inventory  # Quote lower when long.
    # The half spread includes inventory risk for trading one unit and the quote-distance term.
    half_spread = kappa / 2 + log1p(spec.gamma / spec.k) / spec.gamma
    bid = reservation_price - half_spread  # Dealer buys below its reservation price.
    ask = reservation_price + half_spread  # Dealer sells above its reservation price.
    isfinite(bid) && isfinite(ask) || throw(ArgumentError("quotes must be finite"))
    return Quote(bid, ask)
end

# Keep the dealer's pricing inputs and latest indications separate from the exchange queues.
mutable struct Dealer <: TradingAgent
    account::Account  # Account submitting limit orders on this asset
    asset::Int  # Asset it specializes in
    spec::DealerSpec  # Risk and inventory settings for this asset
    horizon::Float64  # Rolling quote horizon measured in steps
    depth::Int  # Desired price levels on each side
    reference_price::Float64  # Reference used in the most recent quote request
    indication::Quote  # Rounded model quotes used when reporting an empty side
end

# Open the baseline specialist for this asset.
function Dealer(config::RunConfig, asset::Int)
    spec = config.dealers[asset]
    account = open_agent_account(config, Symbol("dealer_$asset"), spec.limit)
    return Dealer(account, asset, spec, config.dealer_horizon, config.book_depth, 0.0, Quote(NaN, NaN))
end

# The latency configuration schedules this dealer only on its own asset.
agent_group(::Dealer) = :dealer
agent_assets(dealer::Dealer, ::Int) = dealer.asset:dealer.asset

# Quote parameters are already held by the dealer, so its context needs no DGP settings.
agent_settings(::Dealer, config) = nothing

# The specialist receives only its current own-asset reference midpoint.
function agent_information(dealer::Dealer, context::TradingContext)
    return (reference_price = context.path.reference_prices[dealer.asset, time_index(context.time)],)
end

# Describe adjacent quote levels so the dealer can generate orders without an order vector.
struct QuoteLadder
    bid_tick::Int  # Price grid index of the best desired bid
    ask_tick::Int  # Price grid index of the best desired ask
    bid_levels::Int  # Number of bid price levels requested from the best bid outward
    ask_levels::Int  # Number of ask price levels requested from the best ask outward
    price_tick::Float64  # Currency increment between levels
    quantity_tick::Float64  # Size of one order on this ladder
end

# Count how many outward quote levels fit on the integer price grid.
function price_grid_depth(top::Int, side::Int, requested::Int)::Int
    available = side > 0 ? Int128(top) - typemin(Int) + 1 : Int128(typemax(Int)) - top + 1
    return Int(min(requested, available))
end

# Build the ladder from current or projected inventory, assuming the old quotes will be canceled.
function dealer_ladder(account::Account, book::OrderBook, reference_price::Float64,
                       spec::DealerSpec, horizon::Float64, depth::Int;
                       inventory::Int = account.inventory[book.asset], fees::FeeSchedule)
    depth >= 1 || throw(ArgumentError("quote depth must be at least one"))
    quotes = quote_asset(spec, SpecialistObservation(reference_price, quantity_units(account, inventory)), horizon)
    limit = min(account.limit, tick_count(spec.limit, account.quantity_tick))
    bid = fee_adjusted_limit_price(quotes.bid, 1, account.quantity_tick, fees.maker_rate, book)
    ask = fee_adjusted_limit_price(quotes.ask, -1, account.quantity_tick, fees.maker_rate, book)
    visible = book_view(book, account.id)
    best_ask, best_bid = best_resting_order(visible, -1), best_resting_order(visible, 1)
    if !isnothing(bid) && !isnothing(best_ask) && best_ask.price <= bid
        bid = fee_adjusted_limit_price(quotes.bid, 1, account.quantity_tick, max(fees.maker_rate, fees.taker_rate), book)
    end
    if !isnothing(ask) && !isnothing(best_bid) && best_bid.price >= ask
        ask = fee_adjusted_limit_price(quotes.ask, -1, account.quantity_tick, max(fees.maker_rate, fees.taker_rate), book)
    end
    bid_tick = isnothing(bid) ? 0 : tick_count(bid, book.price_tick, RoundDown)
    ask_tick = isnothing(ask) ? 0 : tick_count(ask, book.price_tick, RoundUp)
    if ask_tick * book.price_tick <= bid_tick * book.price_tick
        # A model spread narrower than floating-point resolution still needs distinct quote prices.
        ask_price = max(nextfloat(bid_tick * book.price_tick), (bid_tick + 1) * book.price_tick)
        ask_tick = tick_count(ask_price, book.price_tick, RoundUp)
    end
    bid_depth = isnothing(bid) ? 0 : Int(min(depth, position_room_after_cancel(inventory, 1, limit)))
    ask_depth = isnothing(ask) ? 0 : Int(min(depth, position_room_after_cancel(inventory, -1, limit)))
    return QuoteLadder(bid_tick, ask_tick, price_grid_depth(bid_tick, 1, bid_depth),
        price_grid_depth(ask_tick, -1, ask_depth), book.price_tick, book.quantity_tick)
end

# Emit bids first, then asks, each side going from the best price outward.
function Base.iterate(ladder::QuoteLadder, index::Int = 1)
    if index <= ladder.bid_levels
        tick = ladder.bid_tick - (index - 1)
        return (LimitOrder(ladder.quantity_tick, tick * ladder.price_tick), index + 1)
    end
    ask_index = index - ladder.bid_levels
    ask_index <= ladder.ask_levels || return nothing
    tick = ladder.ask_tick + (ask_index - 1)
    return (LimitOrder(-ladder.quantity_tick, tick * ladder.price_tick), index + 1)
end

# Remember the model indication for reports and request a replacement ladder.
function dealer_order(dealer::Dealer, book::OrderBook, reference_price::Float64, market::Market, time::Int)
    ladder = dealer_ladder(dealer.account, book, reference_price, dealer.spec, dealer.horizon, dealer.depth; fees = market.fees)
    dealer.reference_price = reference_price
    dealer.indication = Quote(ladder.bid_tick * ladder.price_tick, ladder.ask_tick * ladder.price_tick)
    full_book = book_view(book, dealer.account.id; include_own = true)
    return ReplaceOrders(constrain_agent_replacements(market, dealer.account, full_book, ladder, time))
end

# Read the underlying price and decide which quotes to send on this specialist's turn.
function agent_order(dealer::Dealer, context::AgentContext, asset::Int)
    return dealer_order(dealer, context.books[asset], context.information.reference_price, context.market, context.time)
end

# Supply the opening ladder using the first reference price.
function opening_order(dealer::Dealer, context::AgentContext)
    asset = dealer.asset
    order = dealer_order(dealer, context.books[asset], context.information.reference_price, context.market, context.time)
    return AgentOrder(asset, order)
end

