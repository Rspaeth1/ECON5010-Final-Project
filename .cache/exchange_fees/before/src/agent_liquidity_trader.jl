# A liquidity trader uses one account to trade on its assigned asset.
struct LiquidityTrader <: TradingAgent
    account::Account  # Account placing the market orders
    asset::Int  # Asset whose occupied prices the trader samples
end

# Open the account with the configured liquidity limits, fees, and starting cash.
function LiquidityTrader(config::RunConfig, asset::Int)
    flow = config.flow
    account = open_agent_account(config, Symbol("liquidity_$asset"), flow.liquidity_limit, flow.liquidity_fee)
    return LiquidityTrader(account, asset)
end

# The latency schedule gives this trader one turn on its assigned asset.
agent_group(::LiquidityTrader) = :liquidity
agent_assets(trader::LiquidityTrader, ::Int) = trader.asset:trader.asset

# Liquidity policies use their order-flow settings without reference-model latent inputs.
agent_settings(::LiquidityTrader, config) = (flow = config.flow,)

# Select a weighted outcome from a uniform draw. An all-zero set has no eligible outcome.
function weighted_liquidity_index(weights::AbstractVector{Float64}, draw::Float64)::Union{Nothing,Int}
    total = sum(weights)
    iszero(total) && return nothing
    threshold = draw * total
    cumulative = 0.0
    for index in eachindex(weights)
        cumulative += weights[index]
        threshold < cumulative && return index
    end
    # Rounding can put the threshold at the total. Ignore any trailing zero weights.
    return findlast(>(0.0), weights)
end

# Draw one requested size per asset and timestamp so replays reuse the same order flow.
function draw_liquidity_sizes(rng::AbstractRNG, config::RunConfig, n_assets::Int, timestamps::Base.OneTo{Int})
    flow = config.flow
    sizes = liquidity_size_ticks(flow, config.quantity_tick)
    size_draws = if flow.liquidity_volume_distribution === :uniform
        rand(rng, sizes, n_assets, length(timestamps))
    else
        [sizes[weighted_liquidity_index(flow.liquidity_volume_weights, rand(rng))::Int]
            for asset in 1:n_assets, time in timestamps]
    end
    return config.quantity_tick .* size_draws  # Convert sampled tick counts to asset units.
end

# Collect asks before bids and restart the rank at each side's best price.
function sample_weighted_liquidity_price_level(flow::FlowSpec, book::OrderBook, draw::Float64,
                                         incoming_side::Union{Nothing,Int})
    levels = NamedTuple{(:side, :price, :ticks, :rank),Tuple{Int,Float64,Int128,Int}}[]
    for trade_side in (1, -1)
        !isnothing(incoming_side) && incoming_side != trade_side && continue
        for (rank, level) in enumerate(price_levels(book, -trade_side))
            push!(levels, liquidity_level_sample(level, trade_side, rank))
            !isnothing(incoming_side) && break
        end
    end
    isempty(levels) && return nothing  # There is no resting level to take.

    # Custom weights apply to each side by price rank.
    weights = [get(flow.liquidity_price_weights, level.rank, 0.0) for level in levels]
    index = weighted_liquidity_index(weights, draw)
    return isnothing(index) ? nothing : levels[index]
end

# Pair the book's displayed price and size with the policy's trade direction and sampling rank.
function liquidity_level_sample(level, side::Int, rank::Int)
    isnothing(level) && return nothing
    return (; side, price = level.price, ticks = level.ticks, rank)
end

# Sample an occupied price. Uniform draws count levels and read only the selected quantity.
function sample_liquidity_price_level(flow::FlowSpec, book::OrderBook, draw::Float64;
                                incoming_side::Union{Nothing,Int} = nothing)
    if flow.liquidity_price_distribution === :weighted
        return sample_weighted_liquidity_price_level(flow, book, draw, incoming_side)
    end
    if !isnothing(incoming_side)
        incoming_side in (-1, 1) || return nothing
        # An incoming buy takes an ask, and an incoming sell takes a bid.
        level = price_level(price_levels(book, -incoming_side), 1)
        return liquidity_level_sample(level, incoming_side, 1)
    end

    asks, bids = price_levels(book, -1), price_levels(book, 1)
    ask_count = price_level_count(asks)
    level_count = ask_count + price_level_count(bids)
    iszero(level_count) && return nothing
    index = min(floor(Int, draw * level_count) + 1, level_count)
    checkbounds(1:level_count, index)
    index <= ask_count && return liquidity_level_sample(price_level(asks, index), 1, index)
    rank = index - ask_count
    return liquidity_level_sample(price_level(bids, rank), -1, rank)
end

# Read this trader's current order-flow draw without exposing any future primitive input.
function liquidity_observation(draws::PrimitivePaths, asset::Int, time::Int)
    column = time_index(time)
    return (arrival = draws.liquidity_arrivals[asset, column], direction = draws.liquidity_directions[asset, column],
        size = draws.liquidity_sizes[asset, column], price_draw = draws.liquidity_price_draws[asset, column])
end

# The liquidity policy receives just its own current arrival, direction, size and price draw.
agent_information(trader::LiquidityTrader, context::TradingContext) =
    liquidity_observation(context.draws, trader.asset, context.time)

# The resting side determines trade direction and displayed size caps the request.
function liquidity_market_order(flow::FlowSpec, book::OrderBook, observation)
    observation.arrival >= flow.liquidity_probability && return nothing
    incoming_side = flow.liquidity_price_distribution === :market ? (observation.direction ? 1 : -1) : nothing
    level = sample_liquidity_price_level(flow, book, observation.price_draw; incoming_side)
    isnothing(level) && return nothing
    quantity = min(observation.size, Float64(level.ticks) * book.quantity_tick)
    return MarketOrder(level.side * quantity, level.price)
end

# Provide the same order construction to researcher fixtures using prepared draws and public time.
function liquidity_market_order(flow::FlowSpec, book::OrderBook, draws::PrimitivePaths, asset::Int, time::Int)
    return liquidity_market_order(flow, book, liquidity_observation(draws, asset, time))
end

# Cap the sampled desire using the account's current position room and available cash.
function agent_order(trader::LiquidityTrader, context::AgentContext, asset::Int)
    book = book_view(context.books[asset], trader.account.id)
    order = liquidity_market_order(context.config.flow, book, context.information)
    isnothing(order) && return nothing
    account = trader.account
    balance = order_balance(account, asset)
    requested = signed_order_ticks(account, order.signed_quantity)
    side = requested < 0 ? -1 : 1
    units = min(abs(requested), position_room(account, balance, side))
    if !context.market.unlimited_margin
        other_collateral = total_short_collateral(account, asset, balance) - balance.collateral
        units = funded_trade(account, balance, other_collateral, side, order.level, units).ticks
    end
    iszero(units) && return nothing
    return MarketOrder(quantity_units(account, side * units), order.level)
end
