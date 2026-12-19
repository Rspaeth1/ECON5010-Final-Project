# Whole-remainder assignment uses one recipient whenever it fits and a dedicated policy RNG.
function equal_allocation(total::Int, capacities::AbstractVector{Int}, rng::AbstractRNG)
    total >= 0 && all(>=(0), capacities) && total <= sum(Int128, capacities) || throw(ArgumentError("infeasible gross allocation"))
    n = length(capacities)
    n > 0 || throw(ArgumentError("allocation needs assets"))
    base = div(total, n)
    result = min.(base, capacities)
    remaining = total - sum(result)
    while remaining > 0
        eligible = findall(index -> capacities[index] > result[index], eachindex(capacities))
        fitting = filter(index -> capacities[index] - result[index] >= remaining, eligible)
        recipient = rand(rng, isempty(fitting) ? eligible : fitting)
        amount = min(remaining, capacities[recipient] - result[recipient])
        result[recipient] += amount
        remaining -= amount
    end
    return result
end

# Cache public observations, the authorized jump tick and the active allocation.
mutable struct InformedTrader <: TradingAgent
    id::Symbol
    limit::Float64
    lookahead::Int
    hold_ticks::Int
    jump_tick::Int
    enabled::Bool
    spreads::Vector{Float64}
    spread_times::Vector{Int}
    midpoints::Vector{Float64}
    allocation_event::Int
    allocation::Vector{Int}
    rng::Xoshiro
    last_diagnostics::Vector{NamedTuple}
end
function InformedTrader(config::RunConfig)
    n = 2 * length(config.pairs)
    seed = named_seed(UInt64(config.seed), "agent/informed/allocation")
    return InformedTrader(:informed, config.flow.informed_limit, config.flow.informed_lookahead,
        config.flow.informed_hold_ticks, 0, config.flow.informed_enabled,
        fill(NaN, n), fill(-1, n), fill(NaN, n), 0, zeros(Int, n), Xoshiro(seed),NamedTuple[])
end
agent_group(::InformedTrader) = :informed
agent_limit(agent::InformedTrader) = agent.limit

# Strict inequalities are rechecked after directed grid rounding, including invalid forecast sides/fees.
function informed_entry_price(midpoint_after::Float64, spread::Float64, side::Int, fees::FeeSchedule, step::Float64)
    f = max(fees.maker_rate, fees.taker_rate)
    bid_forecast, ask_forecast = midpoint_after - spread / 2, midpoint_after + spread / 2
    all(isfinite, (bid_forecast, ask_forecast, spread)) && spread >= 0 || return nothing
    if side > 0
        bid_forecast > 0 || return nothing
        bound = (1 - f) * bid_forecast / (1 + f)
        price = bounded_limit_price(bound, side, step; strict = true)
        return !isnothing(price) && (1-f)*bid_forecast - (1+f)*price > 0 ? price : nothing
    else
        f < 1 && ask_forecast > 0 || return nothing
        bound = (1 + f) * ask_forecast / (1 - f)
        price = bounded_limit_price(bound, side, step; strict = true)
        return !isnothing(price) && (1-f)*price - (1+f)*ask_forecast > 0 ? price : nothing
    end
end

# Build all assets' targets once from the common cutoff, before any asset's arrival rank executes.
function agent_plan(agent::InformedTrader, context::AgentContext)
    actions = feasible_actions(context.own)
    signal = context.information
    n = length(context.books)
    for asset in 1:n
        bbo = best_bid_ask(observed_book(context, asset))
        if isfinite(bbo.bid) && isfinite(bbo.ask) && 0 < bbo.bid <= bbo.ask
            agent.spreads[asset] = bbo.ask - bbo.bid
            agent.spread_times[asset] = context.time
            agent.midpoints[asset] = bbo.bid / 2 + bbo.ask / 2
        elseif isfinite(context.published_midpoints[asset]) && context.published_midpoints[asset] > 0
            agent.midpoints[asset] = context.published_midpoints[asset]
        end
    end
    active = agent.enabled && signal.event_id != 0
    # A newly visible event supersedes the prior hold. Use the event tick,
    # so repeated decisions and early fills cannot restart the clock.
    active && (agent.jump_tick = signal.jump_time)
    holding = agent.enabled && !active && 0 < agent.jump_tick <= context.time &&
        context.time - agent.jump_tick < agent.hold_ticks
    if active && agent.allocation_event != signal.event_id
        per_asset = something(actions.limit, tick_count(agent.limit, actions.quantity_tick))
        gross = Int128(n) * per_asset
        gross <= typemax(Int) || throw(ArgumentError("gross target exceeds integer representation"))
        agent.allocation = equal_allocation(Int(gross), fill(per_asset, n), agent.rng)
        agent.allocation_event = signal.event_id
    end
    messages = ExchangeMessage[]
    empty!(agent.last_diagnostics)
    for asset in 1:n
        if !active
            # Hold actual fills only. Reconcile stale orders without replenishing a partial entry.
            target = holding ? actions.inventory[asset] : 0
            push!(agent.last_diagnostics,(time=context.time,asset=asset,event_id=0,event_time=NaN,
                signal_price=NaN,target_ticks=target,entry_limit=NaN,holding=holding && target != 0))
            append!(messages, reconcile_inventory(context, asset, target; market = true, tif = TICK()))
            continue
        end
        midpoint, spread = agent.midpoints[asset], agent.spreads[asset]
        if !(isfinite(midpoint) && midpoint > 0 && isfinite(spread))
            push!(agent.last_diagnostics,(time=context.time,asset=asset,event_id=signal.event_id,event_time=signal.event_time,
                signal_price=signal.midpoints[asset],target_ticks=0,entry_limit=NaN,holding=false))
            # No authorized price history exists yet; cancel stale intentions and await an observation.
            append!(messages, reconcile_sides(context, asset, 0, 0, nothing, nothing, DATE(signal.jump_time - 1)))
            continue
        end
        direction = sign(signal.midpoints[asset] - midpoint)
        target = Int(direction) * agent.allocation[asset]
        entry_limit=NaN
        if target == 0
            append!(messages, reconcile_inventory(context, asset, 0; market = true, tif = TICK()))
        else
            side = target > actions.inventory[asset] ? 1 : -1
            price = informed_entry_price(signal.midpoints[asset], spread, side, context.fees, context.books[asset].price_tick)
            entry_limit=isnothing(price) ? NaN : price
            append!(messages, reconcile_inventory(context, asset, target; price, tif = DATE(signal.jump_time - 1)))
        end
        push!(agent.last_diagnostics,(time=context.time,asset=asset,event_id=signal.event_id,event_time=signal.event_time,
            signal_price=signal.midpoints[asset],target_ticks=target,entry_limit=entry_limit,holding=false))
    end
    return materialize_plan(agent.id, messages)
end
