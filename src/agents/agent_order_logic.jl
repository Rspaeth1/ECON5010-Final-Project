# Continuous desired size is truncated toward zero before a canonical request reaches the venue.
function truncate_quantity(value::Real, step::Float64)
    value isa Bool && throw(ArgumentError("quantity cannot be Bool"))
    isfinite(value) || throw(ArgumentError("quantity must be finite"))
    ticks = tick_count(abs(value), step)
    return sign(value) * ticks * step
end

# A policy's price bound is respected even near zero; infeasible sides are omitted, never clamped through it.
function bounded_limit_price(bound::Real, side::Int, step::Float64; strict::Bool = false)
    isfinite(bound) || return nothing
    side > 0 && bound < step && return nothing
    ticks = tick_count(bound, step, side > 0 ? RoundDown : RoundUp)
    side > 0 && (strict ? ticks * step >= bound : ticks * step > bound) && (ticks -= 1)
    side < 0 && (strict ? ticks * step <= bound : ticks * step < bound) && (ticks += 1)
    side < 0 && (ticks = max(1, ticks))
    ticks >= 1 || return nothing
    price = ticks * step
    return isfinite(price) && price >= step ? price : nothing
end

# Fee-adjusted cash prices use full proportional fees; actual settlement assigns each realized role.
fee_adjusted_execution_price(price::Float64, side::Int, fee::Float64) = price * (1 + side * fee)
function fee_adjusted_limit_price(net_price::Float64, side::Int, fee::Float64, step::Float64)
    denominator = 1 + side * fee
    denominator > 0 || return nothing
    return bounded_limit_price(net_price / denominator, side, step)
end

# Freeze the venue's permitted choices before the strategy selects a desired adjustment.
struct FeasibleActions
    inventory::Tuple{Vararg{Int}}
    buys::Tuple{Vararg{Int}}
    sells::Tuple{Vararg{Int}}
    limit::Union{Nothing,Int}
    quantity_tick::Float64
end
feasible_actions(own::OwnState) = FeasibleActions(own.inventory, own.buys, own.sells, own.limit, own.quantity_tick)
function feasible_quantity(actions::FeasibleActions, asset::Int, side::Int)
    return capacity_room(actions.inventory[asset], actions.buys[asset], actions.sells[asset], actions.limit, side)
end

# Determine which frozen own quantities can remain at a candidate side target, without editing an account.
function retained_side_orders(context::AgentContext,asset::Int,side::Int,target::Int,price,tif::TimeInForce;
                              market::Bool=false,retain_order_ids=nothing,exact_price::Bool=false)
    orders=[order for order in context.own.orders if order.asset==asset && order.side==side]
    sort!(orders;by=order->(isnothing(order.price) ? -Inf : side*order.price,
        something(order.resting_priority,(order.time,order.rank,order.sequence))...))
    quantities=zeros(Int,length(orders))
    retained=0
    for (i,order) in enumerate(orders)
        correct_kind=market ? order.kind===:market : order.kind in (:limit,:marketable_limit)
        correct_lifetime=typeof(tif)===typeof(order.tif) && (tif isa GTC ||
            tif isa DATE && order.tif.tick==tif.tick || tif isa TICK && !isnothing(order.expiry) && order.expiry[1]==context.time)
        # A specialist chooses a quote level. Other policies specify a price bound.
        price_ok=market || !isnothing(price) && !isnothing(order.price) &&
            (exact_price ? order.price==price : (side>0 ? order.price<=price : order.price>=price))
        permitted=isnothing(retain_order_ids) || order.id in retain_order_ids
        quantities[i]=correct_kind && correct_lifetime && price_ok && permitted ? min(order.quantity,max(0,target-retained)) : 0
        retained+=quantities[i]
    end
    return orders,quantities
end

# Reconcile total side targets against existing commitments using only frozen owner/public values.
# Accepted old quantities are retained; newer same-price excess is reduced/canceled before additions.
function reconcile_sides(context::AgentContext, asset::Int, bid_target::Int, ask_target::Int,
                         bid_price::Union{Nothing,Float64}, ask_price::Union{Nothing,Float64},
                         tif::TimeInForce; market::Bool = false, retain_order_ids = nothing,
                         exact_price::Bool = false)
    own = context.own
    bid_target > 0 && ask_target > 0 && !isnothing(bid_price) && !isnothing(ask_price) && bid_price >= ask_price &&
        throw(ArgumentError("desired side targets would lock or cross the owner's quotes"))
    removals, additions = ExchangeMessage[], ExchangeMessage[]
    buys, sells = own.buys[asset], own.sells[asset]
    targets = (max(0, bid_target), max(0, ask_target))
    retained = [0, 0]
    for (index, side) in enumerate((1, -1))
        price = side > 0 ? bid_price : ask_price
        orders,quantities=retained_side_orders(context,asset,side,targets[index],price,tif;market,retain_order_ids,exact_price)
        for (order,desired) in zip(orders,quantities)
            remove = order.quantity - desired
            if remove > 0
                push!(removals, desired == 0 ? CancelOrder(asset, order.id) : ReduceOrder(asset, order.id, remove))
                side > 0 ? (buys -= remove) : (sells -= remove)
            end
            retained[index] += desired
        end
    end
    for (index, side) in enumerate((1, -1))
        price = side > 0 ? bid_price : ask_price
        (market || !isnothing(price)) || continue
        room = capacity_room(own.inventory[asset], buys, sells, own.limit, side)
        needed = min(max(0, targets[index] - retained[index]), room)
        needed > 0 || continue
        signed_ticks = side * needed
        order_admission(own.inventory[asset], buys, sells, own.limit, signed_ticks) || error("shared capacity disagreement")
        quantity = signed_ticks * own.quantity_tick
        isfinite(quantity) || throw(ArgumentError("planned physical quantity overflow"))
        request = market ? MarketOrder(quantity; tif) : LimitOrder(quantity, price; tif)
        push!(additions, NewOrder(asset, request))
        side > 0 ? (buys += needed) : (sells += needed)
    end
    return [removals; additions]
end

# Inventory targets include current holdings; a reversal can therefore require twice the absolute limit.
function reconcile_inventory(context::AgentContext, asset::Int, target::Int;
                             price::Union{Nothing,Float64} = nothing, tif::TimeInForce = TICK(), market::Bool = false)
    change = Int128(target) - context.own.inventory[asset]
    abs(change) <= typemax(Int) || throw(ArgumentError("target adjustment exceeds representable quantity"))
    buy, sell = max(0, Int(change)), max(0, -Int(change))
    return reconcile_sides(context, asset, buy, sell, change > 0 ? price : nothing, change < 0 ? price : nothing, tif; market)
end

# Every plan has deterministic removals before additions, even when policies build several assets.
function materialize_plan(owner::Symbol, messages)
    ordered, additions = ExchangeMessage[], ExchangeMessage[]
    # A policy iterator is consumed once, so materialization cannot redraw its choices on another pass.
    for message in messages
        message isa ExchangeMessage || throw(ArgumentError("plan contains an unsupported message"))
        push!(message isa NewOrder ? additions : ordered, message)
    end
    append!(ordered, additions)
    return OrderPlan(owner, Tuple(ordered))
end
