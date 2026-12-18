# Map continuous values to integer grids, allowing one ULP at an already discretized boundary.
function tick_count(value::Real, step::Float64, mode::Union{RoundingMode{:Down},RoundingMode{:Up}} = RoundDown)::Int
    value isa Bool && throw(ArgumentError("grid values cannot be Bool"))
    isfinite(step) && step > 0 || throw(ArgumentError("grid spacing must be finite and positive"))
    ratio = Float64(value) / step
    isfinite(ratio) && Float64(typemin(Int)) < ratio < Float64(typemax(Int)) ||
        throw(ArgumentError("value must be finite and representable in the integer grid"))
    adjacent = mode === RoundDown ? nextfloat(ratio) : prevfloat(ratio)
    !isinteger(ratio) && isinteger(adjacent) && (ratio = adjacent)
    return round(Int, ratio, mode)
end

# Venue admission accepts canonical values; policy truncation must happen before submission.
function canonical_ticks(value::Real, step::Float64; positive::Bool = false)
    value isa Bool && throw(ArgumentError("submitted values cannot be Bool"))
    ratio = Float64(value) / step
    isfinite(ratio) && abs(ratio) < Float64(typemax(Int)) || throw(ArgumentError("nonfinite or unrepresentable submitted value"))
    nearest = round(Int, ratio)
    abs(ratio - nearest) <= 8eps(max(1.0, abs(ratio))) || throw(ArgumentError("submitted value is off grid"))
    positive && nearest < 1 && throw(ArgumentError("limit prices must be at least one price tick"))
    return nearest
end

# A missing executable side is represented by NaN, never by an indicative replacement quote.
struct Quote
    bid::Float64
    ask::Float64
end

# Lifetime coordinates are independent of order type and original arrival priority.
abstract type TimeInForce end
struct IOC <: TimeInForce end
struct TICK <: TimeInForce end
struct GTC <: TimeInForce end
struct DATE <: TimeInForce
    tick::Int
    function DATE(tick::Integer)
        tick isa Bool && throw(ArgumentError("DATE needs an integer public tick"))
        0 <= tick <= typemax(Int) || throw(ArgumentError("invalid DATE tick"))
        return new(Int(tick))
    end
end

# An unpriced request remains aggressive while its accepted remainder is alive.
struct MarketOrder
    signed_quantity::Float64
    tif::TimeInForce
end
function MarketOrder(quantity::Real; tif::TimeInForce = TICK())
    quantity isa Bool && throw(ArgumentError("order quantity cannot be Bool"))
    return MarketOrder(Float64(quantity), tif)
end

# The flag describes intended routing; actual marketability always respects the live limit.
struct LimitOrder
    signed_quantity::Float64
    price::Float64
    tif::TimeInForce
    marketable::Bool
end
function LimitOrder(quantity::Real, price::Real; tif::TimeInForce = GTC(), marketable::Bool = false)
    (quantity isa Bool || price isa Bool) && throw(ArgumentError("order values cannot be Bool"))
    return LimitOrder(Float64(quantity), Float64(price), tif, marketable)
end

# Fixed cancel/reduce messages name an accepted order on one asset.
struct CancelOrder
    asset::Int
    order_id::Int
end
struct ReduceOrder
    asset::Int
    order_id::Int
    ticks_to_remove::Int
end
struct NewOrder
    asset::Int
    order::Union{MarketOrder,LimitOrder}
end
const ExchangeMessage = Union{CancelOrder,ReduceOrder,NewOrder}

# Accepted orders have stable identity; only remaining quantity and lifecycle status change.
mutable struct RestingOrder
    id::Int
    owner::Symbol
    asset::Int
    side::Int
    price::Union{Nothing,Float64}
    quantity::Int
    time::Int
    rank::Int
    sequence::Int
    expiry::Union{Nothing,Tuple{Int,Int}}
    kind::Symbol
    tif::TimeInForce
    resting_priority::Union{Nothing,NTuple{3,Int}}  # Set on book admission, independently of taking arrival.
end
resting_order_priority(order::RestingOrder) = something(order.resting_priority,(order.time,order.rank,order.sequence))

# Vector queues use tombstones during a sweep and compact once afterward, preserving survivor order.
mutable struct OrderBook
    asset::Int
    bids::Vector{RestingOrder}
    asks::Vector{RestingOrder}
    pending::Vector{RestingOrder}
    active::Dict{Int,RestingOrder}
    by_owner::Dict{Symbol,Set{Int}}
    expirations::Dict{Tuple{Int,Int},Vector{Int}}
    pending_count::Int
    dirty::Bool
    price_tick::Float64
    quantity_tick::Float64
end
function OrderBook(asset::Int; price_tick::Real = 0.01, quantity_tick::Real = 1.0)
    asset > 0 || throw(ArgumentError("asset must be positive"))
    all(x -> isfinite(x) && x > 0, (price_tick, quantity_tick)) || throw(ArgumentError("invalid book grid"))
    return OrderBook(asset, RestingOrder[], RestingOrder[], RestingOrder[], Dict{Int,RestingOrder}(), Dict{Symbol,Set{Int}}(),
        Dict{Tuple{Int,Int},Vector{Int}}(), 0, false, price_tick, quantity_tick)
end
order_queue(book::OrderBook, side::Int) = side > 0 ? book.bids : book.asks

# Price leads priority; older tick, lower asset rank, then exchange sequence break ties.
function insert_resting_order!(book::OrderBook, order::RestingOrder)
    queue = order_queue(book, order.side)
    key(item) = (order.side > 0 ? -item.price : item.price, resting_order_priority(item)...)
    index = searchsortedfirst(queue, order; by = key)
    insert!(queue, index, order)
    book.dirty = true
    return order
end

# Public immutable records contain no private account or reservation data.
struct PublicOrder
    id::Int
    price::Float64
    quantity::Int
    time::Int
    rank::Int
    sequence::Int
end
struct PublicBook
    asset::Int
    bids::Tuple{Vararg{PublicOrder}}
    asks::Tuple{Vararg{PublicOrder}}
    price_tick::Float64
    quantity_tick::Float64
end
function public_snapshot(book::OrderBook)
    record(order) = PublicOrder(order.id, order.price, order.quantity, resting_order_priority(order)...)
    return PublicBook(book.asset, Tuple(record(order) for order in book.bids if order.quantity > 0),
        Tuple(record(order) for order in book.asks if order.quantity > 0), book.price_tick, book.quantity_tick)
end

# Own orders are excluded from market observations unless the caller explicitly includes them.
struct BookView
    book::PublicBook
    own_ids::Tuple{Vararg{Int}}
end
# Grid metadata is shared by the frozen view; no mutable live backing object is retained.
function Base.getproperty(view::BookView, name::Symbol)
    return name in (:asset, :price_tick, :quantity_tick) ? getproperty(getfield(view,:book),name) : getfield(view,name)
end
book_view(book::PublicBook, own_ids::Tuple = (); include_own::Bool = false) = BookView(book, include_own ? () : own_ids)
visible_orders(view::BookView, side::Int) = Iterators.filter(order -> order.id ∉ view.own_ids, side > 0 ? view.book.bids : view.book.asks)
visible_orders(book::PublicBook, side::Int) = side > 0 ? book.bids : book.asks
visible_orders(book::OrderBook, side::Int) = Iterators.filter(order -> order.quantity > 0, order_queue(book, side))
function best_resting_order(book, side::Int)
    entry = iterate(visible_orders(book, side))
    return isnothing(entry) ? nothing : first(entry)
end
function best_bid_ask(book)
    bid, ask = best_resting_order(book, 1), best_resting_order(book, -1)
    return Quote(isnothing(bid) ? NaN : bid.price, isnothing(ask) ? NaN : ask.price)
end

# Combine consecutive equal prices with a forward cursor, without indexed filtered-vector rescans.
struct PriceLevel
    price::Float64
    ticks::Int128
end
function price_levels(book, side::Int)
    levels = PriceLevel[]
    for order in visible_orders(book, side)
        if !isempty(levels) && last(levels).price == order.price
            previous = pop!(levels)
            push!(levels, PriceLevel(order.price, previous.ticks + order.quantity))
        else
            push!(levels, PriceLevel(order.price, order.quantity))
        end
    end
    return levels
end
