# Count whole ticks in the requested direction, allowing for one ULP of roundoff at a grid price.
function tick_count(value::Real, step::Float64,
                    mode::Union{RoundingMode{:Down},RoundingMode{:Up}} = RoundDown)::Int
    isfinite(step) && step > 0 || throw(ArgumentError("tick size must be finite and positive"))
    if step == 1.0 && value isa Integer
        typemin(Int) <= value <= typemax(Int) || throw(ArgumentError("value has too many ticks"))
        return Int(value)
    end
    ratio = Float64(value) / step
    isfinite(ratio) && Float64(typemin(Int)) <= ratio < -Float64(typemin(Int)) ||
        throw(ArgumentError("value must be finite and fit in the tick grid"))
    boundary = mode === RoundDown ? nextfloat(ratio) : prevfloat(ratio)
    if !isinteger(ratio) && isinteger(boundary)
        ratio = boundary
    end
    return round(Int, ratio, mode)
end

# Bid and ask prices, used for displayed orders or model indications.
struct Quote
    bid::Float64  # Buy price
    ask::Float64  # Sell price
end

# Take liquidity at the selected resting price, or at the best price when none is selected.
struct MarketOrder
    signed_quantity::Float64  # Physical units requested, positive for buys
    level::Union{Nothing,Float64}  # Displayed price selected for the order
    MarketOrder(signed_quantity::Real, level::Union{Nothing,Real} = nothing) =
        new(Float64(signed_quantity), isnothing(level) ? nothing : Float64(level))
end

# Bound a buy or sell price. Regular limits can rest, and immediate-or-cancel limits discard any remainder.
struct LimitOrder
    signed_quantity::Float64  # Physical units requested, positive for buys
    price::Float64  # Highest buy price or lowest sell price
end

# Keep the remaining ticks of a firm order until it fills or is canceled.
struct RestingOrder
    owner::Symbol  # Account that takes the passive side of the fill
    price::Float64  # Price per asset unit on the book's price grid
    quantity::Int  # Number of quantity ticks still resting
    time::Int  # Simulation timestamp when the order entered the book
    reserved_cash::Float64  # Funds committed to this entire remaining order, including maker fees
end

# Keep both ladders in price order and retain arrival order at a shared price.
struct OrderBook{B<:AbstractVector{RestingOrder},A<:AbstractVector{RestingOrder}}
    asset::Int  # Asset whose orders are held here
    bids::B  # Highest prices first
    asks::A  # Lowest prices first
    price_tick::Float64  # Currency units between adjacent book levels
    quantity_tick::Float64  # Asset units in one quantity tick
end

# Live orders can be added, filled, or canceled through the exchange.
const LiveOrderBook = OrderBook{Vector{RestingOrder},Vector{RestingOrder}}

# A new book contains no orders on either side.
function OrderBook(asset::Int; price_tick::Real = 0.01, quantity_tick::Real = 1.0)
    asset > 0 || throw(ArgumentError("book asset index must be positive"))
    price_step, quantity_step = Float64(price_tick), Float64(quantity_tick)
    isfinite(price_step) && price_step > 0 || throw(ArgumentError("price tick must be finite and positive"))
    isfinite(quantity_step) && quantity_step > 0 || throw(ArgumentError("quantity tick must be finite and positive"))
    return OrderBook(asset, RestingOrder[], RestingOrder[], price_step, quantity_step)
end

# Read a live queue while excluding one account's orders from every lookup.
struct VisibleOrderQueue{Q<:AbstractVector{RestingOrder}} <: AbstractVector{RestingOrder}
    orders::Q  # Original storage stays in place as orders enter and leave the book.
    excluded_owner::Symbol  # Account requesting the market view
end

# The queue supports ordinary one-dimensional indexing for existing book queries.
Base.IndexStyle(::Type{<:VisibleOrderQueue}) = IndexLinear()

# Advance through the source queue without copying orders or changing their priority.
function Base.iterate(queue::VisibleOrderQueue, state...)
    entry = iterate(queue.orders, state...)
    while !isnothing(entry)
        order, cursor = entry
        order.owner === queue.excluded_owner || return (order, cursor)
        entry = iterate(queue.orders, cursor)
    end
    return nothing
end

# Only other accounts contribute to the visible queue length.
Base.size(queue::VisibleOrderQueue) = (count(order -> order.owner !== queue.excluded_owner, queue.orders),)

# Resolve a visible index in the current queue without creating a snapshot.
function Base.getindex(queue::VisibleOrderQueue, index::Int)
    if index > 0
        for (rank, order) in enumerate(queue)
            rank == index && return order
        end
    end
    throw(BoundsError(queue, index))
end

# Return an account's market view. Own orders require an explicit include_own request.
function book_view(book::OrderBook, owner::Symbol; include_own::Bool = false)
    if !include_own && book.bids isa VisibleOrderQueue && book.asks isa VisibleOrderQueue &&
            book.bids.excluded_owner === owner && book.asks.excluded_owner === owner
        return book
    end
    bids = book.bids isa VisibleOrderQueue ? book.bids.orders : book.bids
    asks = book.asks isa VisibleOrderQueue ? book.asks.orders : book.asks
    if !include_own
        bids = VisibleOrderQueue(bids, owner)
        asks = VisibleOrderQueue(asks, owner)
    end
    return OrderBook(book.asset, bids, asks, book.price_tick, book.quantity_tick)
end

# Expose each asset's book through the same account-specific, read-only view.
struct AgentBooks{B<:AbstractVector{<:OrderBook}} <: AbstractVector{OrderBook}
    books::B
    owner::Symbol
end

# Preserve the asset indices of the source collection.
Base.IndexStyle(::Type{<:AgentBooks}) = IndexLinear()
Base.size(books::AgentBooks) = size(books.books)

# Resolve this asset's current visible orders when the policy asks for them.
Base.getindex(books::AgentBooks, asset::Int) = book_view(books.books[asset], books.owner)

# A bid belongs in the bid ladder and a sale belongs in the ask ladder.
order_queue(book::OrderBook, side::Int) = side > 0 ? book.bids : book.asks

# Return the first resting bid (+1) or ask (-1) in price-time order, or nothing for an empty side.
function best_resting_order(book::OrderBook, resting_side::Int)
    first_entry = iterate(order_queue(book, resting_side))
    return isnothing(first_entry) ? nothing : first(first_entry)
end

# Return the best executable bid and ask, with NaN for any empty side.
function best_bid_ask(book::OrderBook)
    best_bid = best_resting_order(book, 1)
    best_ask = best_resting_order(book, -1)
    return Quote(isnothing(best_bid) ? NaN : best_bid.price, isnothing(best_ask) ? NaN : best_ask.price)
end

# Total outstanding quantity at one executable price, in quantity ticks.
struct PriceLevel
    price::Float64
    ticks::Int128  # Several participants can rest orders at the same price.
end

# Walk the ordered prices as they rest now without copying the queue.
struct PriceLevels{Q<:AbstractVector{RestingOrder}}
    queue::Q
end

# Positive side reads resting bids and negative side reads resting asks.
price_levels(book::OrderBook, side::Int) = PriceLevels(order_queue(book, side))

# The occupied prices are counted lazily, and each step yields a PriceLevel.
Base.IteratorSize(::Type{<:PriceLevels}) = Base.SizeUnknown()
Base.eltype(::Type{<:PriceLevels}) = PriceLevel

# Combine all consecutive orders at a price, then advance to the next price.
function Base.iterate(levels::PriceLevels, entry = iterate(levels.queue))
    queue = levels.queue
    isnothing(entry) && return nothing
    order, cursor = entry
    price, ticks = order.price, Int128(order.quantity)
    entry = iterate(queue, cursor)
    while !isnothing(entry) && first(entry).price == price
        order, cursor = entry
        ticks += order.quantity
        entry = iterate(queue, cursor)
    end
    return (PriceLevel(price, ticks), entry)
end

# Count occupied prices without summing quantities or allocating a list of levels.
function price_level_count(levels::PriceLevels)
    queue = levels.queue
    count = 0
    price = nothing
    for order in queue
        next_price = order.price
        if next_price != price
            count += 1
            price = next_price
        end
    end
    return count
end

# Read one occupied price by its rank on this side, starting at the best price.
function price_level(levels::PriceLevels, rank::Int)
    rank < 1 && return nothing
    for (index, level) in enumerate(levels)
        index == rank && return level
    end
    return nothing
end

# Insert before the first worse price, leaving older orders at the same price in front.
function insert_resting_order!(queue::Vector{RestingOrder}, side::Int, order::RestingOrder)
    # New quote ladders are usually posted best first, so each new price can be appended.
    if isempty(queue) || (side > 0 ? order.price <= last(queue).price : order.price >= last(queue).price)
        push!(queue, order)
        return
    end
    low, high = 1, length(queue)
    while low < high
        middle = low + div(high - low, 2)
        price = queue[middle].price
        if side > 0 ? price >= order.price : price <= order.price
            low = middle + 1
        else
            high = middle
        end
    end
    insert!(queue, low, order)
    return
end

# Convert a price to the book's grid in the requested rounding direction.
price_on_tick_grid(price::Real, book::OrderBook, rounding::Union{RoundingMode{:Down},RoundingMode{:Up}}) =
    tick_count(price, book.price_tick, rounding) * book.price_tick

# Return the queue positions at one displayed price, using the first level when no price is given.
function resting_level_indices(queue, price::Union{Nothing,Float64})
    if isnothing(price)
        isempty(queue) && return 1:0
        price = first(queue).price
        first_index = 1
    else
        first_index = findfirst(resting -> resting.price == price, queue)
        isnothing(first_index) && return 1:0
    end
    last_index = first_index
    while last_index < length(queue) && queue[last_index + 1].price == price
        last_index += 1
    end
    return first_index:last_index
end

