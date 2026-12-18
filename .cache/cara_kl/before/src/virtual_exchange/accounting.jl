# Full-precision proportional cash fees are independent of price-grid spacing.
struct FeeSchedule
    maker_rate::Float64
    taker_rate::Float64
    function FeeSchedule(maker::Real = 0.0005, taker::Real = 0.001)
        all(x -> x isa Real && !(x isa Bool) && isfinite(x) && x >= 0, (maker, taker)) || throw(ArgumentError("invalid fee rates"))
        return new(maker, taker)
    end
end
execution_fee(rate::Float64, price::Float64, quantity::Float64) = rate * abs(price) * quantity

# Inventory bounds are optional; nothing means no economic inventory cap.
mutable struct Account
    id::Symbol
    cash::Float64
    inventory::Vector{Int}
    limit::Union{Nothing,Int}
    quantity_tick::Float64
    open_bids::Vector{Int}
    open_asks::Vector{Int}
end
quantity_units(account::Account, ticks::Integer) = Float64(ticks) * account.quantity_tick
function Account(id::Symbol, n_assets::Int, limit::Union{Nothing,Real} = nothing; starting_cash::Real = 0.0, quantity_tick::Real = 1.0)
    n_assets > 0 || throw(ArgumentError("account needs assets"))
    isfinite(starting_cash) && starting_cash >= 0 || throw(ArgumentError("invalid initial cash"))
    isfinite(quantity_tick) && quantity_tick > 0 || throw(ArgumentError("invalid quantity tick"))
    if !isnothing(limit)
        limit isa Bool && throw(ArgumentError("invalid inventory limit"))
        isfinite(limit) && limit >= 0 || throw(ArgumentError("use nothing for unlimited inventory"))
    end
    bound = isnothing(limit) ? nothing : tick_count(limit, Float64(quantity_tick))
    return Account(id, starting_cash, zeros(Int, n_assets), bound, quantity_tick, zeros(Int, n_assets), zeros(Int, n_assets))
end

# This deterministic capacity rule is shared by planning and live admission; opposing orders never net.
function capacity_room(inventory::Int, buys::Int, sells::Int, limit::Union{Nothing,Int}, side::Int)
    committed = side > 0 ? buys : sells
    economic = isnothing(limit) ? typemax(Int) : Int128(limit) - side * Int128(inventory) - committed
    representable = Int128(typemax(Int)) - side * Int128(inventory) - committed
    return Int(max(0, min(economic, representable, Int128(typemax(Int)) - committed)))
end

# Fill identity and realized role are retained for audit, settlement, and terminal P&L.
struct Fill
    time::Int
    rank::Int
    asset::Int
    side::Int
    quantity::Float64
    price::Float64
    buyer::Symbol
    seller::Symbol
    buyer_fee::Float64
    seller_fee::Float64
    buyer_before::Float64
    buyer_after::Float64
    seller_before::Float64
    seller_after::Float64
    taker_order_id::Int
    maker_order_id::Int
end
struct OrderOutcome
    time::Int
    rank::Int
    asset::Int
    owner::Symbol
    order_id::Int
    status::Symbol
end
mutable struct Market
    accounts::Vector{Account}
    accounts_by_id::Dict{Symbol,Account}
    venue_cash::Float64
    fills::Vector{Fill}
    fees::FeeSchedule
    next_id::Int
    next_sequence::Int
    outcomes::Vector{OrderOutcome}
    record_ledger::Bool
    fill_count::Int
end
function Market(accounts::Vector{Account}; unlimited_margin::Bool = true, fees::FeeSchedule = FeeSchedule(), record_ledger::Bool = true)
    unlimited_margin || throw(ArgumentError("funded mode is deferred; set margin.unlimited = true"))
    allunique(account.id for account in accounts) || throw(ArgumentError("duplicate account IDs"))
    if !isempty(accounts)
        n, tick = length(first(accounts).inventory), first(accounts).quantity_tick
        all(account -> length(account.inventory) == n && account.quantity_tick == tick, accounts) || throw(ArgumentError("inconsistent account grids"))
    end
    return Market(copy(accounts), Dict(account.id => account for account in accounts), 0.0, Fill[], fees, 1, 1, OrderOutcome[], record_ledger, 0)
end
function market_account(market::Market, id::Symbol)
    haskey(market.accounts_by_id, id) || throw(ArgumentError("unknown account $id"))
    return market.accounts_by_id[id]
end

# All arithmetic for one fill is validated before any account, reservation, queue, or ledger mutation.
struct PreparedFill
    record::Fill
    buyer_cash::Float64
    seller_cash::Float64
    buyer_inventory::Int
    seller_inventory::Int
    buyer_reserved::Int
    seller_reserved::Int
    venue_cash::Float64
end
function prepare_fill(market::Market, taker::RestingOrder, maker::RestingOrder, ticks::Int, time::Int, rank::Int)
    taker.owner !== maker.owner || throw(ArgumentError("self trade"))
    0 < ticks <= min(taker.quantity, maker.quantity) || throw(ArgumentError("invalid fill quantity"))
    asset, side, price = taker.asset, taker.side, maker.price::Float64
    buyer = market_account(market, side > 0 ? taker.owner : maker.owner)
    seller = market_account(market, side > 0 ? maker.owner : taker.owner)
    q = quantity_units(buyer, ticks)
    notional = price * q
    maker_fee, taker_fee = execution_fee(market.fees.maker_rate, price, q), execution_fee(market.fees.taker_rate, price, q)
    bf, sf = side > 0 ? (taker_fee, maker_fee) : (maker_fee, taker_fee)
    bc, sc, venue = buyer.cash - notional - bf, seller.cash + notional - sf, market.venue_cash + bf + sf
    bi, si = Int128(buyer.inventory[asset]) + ticks, Int128(seller.inventory[asset]) - ticks
    br, sr = buyer.open_bids[asset] - ticks, seller.open_asks[asset] - ticks
    all(isfinite, (q, notional, maker_fee, taker_fee, bc, sc, venue)) && q > 0 && price > 0 || throw(ArgumentError("nonfinite fill arithmetic"))
    typemin(Int) <= bi <= typemax(Int) && typemin(Int) <= si <= typemax(Int) && br >= 0 && sr >= 0 || throw(ArgumentError("invalid fill accounting"))
    record = Fill(time, rank, asset, side, q, price, buyer.id, seller.id, bf, sf,
        quantity_units(buyer, buyer.inventory[asset]), quantity_units(buyer, bi),
        quantity_units(seller, seller.inventory[asset]), quantity_units(seller, si), taker.id, maker.id)
    all(isfinite, (record.buyer_after, record.seller_after)) || throw(ArgumentError("unrepresentable physical inventory"))
    return PreparedFill(record, bc, sc, Int(bi), Int(si), br, sr, venue)
end
function settle_fill!(market::Market, fill::PreparedFill)
    record = fill.record
    buyer, seller = market_account(market, record.buyer), market_account(market, record.seller)
    buyer.cash, seller.cash, market.venue_cash = fill.buyer_cash, fill.seller_cash, fill.venue_cash
    buyer.inventory[record.asset], seller.inventory[record.asset] = fill.buyer_inventory, fill.seller_inventory
    buyer.open_bids[record.asset], seller.open_asks[record.asset] = fill.buyer_reserved, fill.seller_reserved
    market.record_ledger && push!(market.fills, record)
    market.fill_count += 1
    return record
end

# Terminal snapshots own their values and do not retain mutable account vectors.
struct AccountSnapshot
    id::Symbol
    cash::Float64
    inventory::Vector{Float64}
    limit::Union{Nothing,Float64}
    outstanding_buys::Vector{Float64}
    outstanding_sells::Vector{Float64}
end
function account_snapshots(market::Market)
    result = [AccountSnapshot(a.id, a.cash, quantity_units.(Ref(a), a.inventory),
        isnothing(a.limit) ? nothing : quantity_units(a, a.limit), quantity_units.(Ref(a), a.open_bids), quantity_units.(Ref(a), a.open_asks)) for a in market.accounts]
    n = isempty(market.accounts) ? 0 : length(first(market.accounts).inventory)
    push!(result, AccountSnapshot(:venue, market.venue_cash, zeros(n), nothing, zeros(n), zeros(n)))
    return result
end

# Terminal reporting may replay fills; incremental state is used for step rewards instead.
function realized_pnl(fills::AbstractVector{Fill}, account::Account)
    held, average, pnl = zeros(Int, length(account.inventory)), zeros(length(account.inventory)), 0.0
    for fill in fills
        side = fill.buyer === account.id ? 1 : fill.seller === account.id ? -1 : 0
        side == 0 && continue
        price = side > 0 ? fill.price + fill.buyer_fee / fill.quantity : fill.price - fill.seller_fee / fill.quantity
        ticks, asset = canonical_ticks(fill.quantity, account.quantity_tick), fill.asset
        before, after = held[asset], held[asset] + side * ticks
        if before == 0 || sign(before) == side
            average[asset] = (abs(before) * average[asset] + ticks * price) / abs(after)
        else
            pnl += quantity_units(account, min(abs(before), ticks)) * sign(before) * (price - average[asset])
            (after == 0 || sign(after) == side) && (average[asset] = after == 0 ? 0.0 : price)
        end
        held[asset] = after
    end
    return pnl
end
