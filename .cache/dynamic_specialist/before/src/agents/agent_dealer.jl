# The single-level AS rule remains a policy input, separate from persistence and venue mechanics.
struct SpecialistObservation
    reference_price::Float64
    inventory::Float64
end
function quote_asset(spec::DealerSpec, obs::SpecialistObservation, horizon::Float64)::Quote
    all(isfinite, (spec.gamma, spec.sigma, spec.k, horizon, obs.reference_price, obs.inventory)) &&
        spec.gamma > 0 && spec.sigma >= 0 && spec.k > 0 && horizon >= 0 || throw(ArgumentError("invalid quote inputs"))
    kappa = spec.gamma * spec.sigma^2 * horizon
    reservation = obs.reference_price - kappa * obs.inventory
    half_spread = kappa / 2 + log1p(spec.gamma / spec.k) / spec.gamma
    bid, ask = reservation - half_spread, reservation + half_spread
    all(isfinite, (bid, ask)) || throw(ArgumentError("nonfinite dealer quotes"))
    return Quote(bid, ask)
end

# A policy owns parameters and cache only; its live account stays inside the runtime.
struct Dealer <: TradingAgent
    id::Symbol
    asset::Int
    spec::DealerSpec
    horizon::Float64
end
Dealer(config::RunConfig, asset::Int) = Dealer(Symbol("dealer_$asset"), asset, config.dealers[asset], config.dealer_horizon)
agent_group(::Dealer) = :dealer
agent_assets(agent::Dealer, ::Int) = agent.asset:agent.asset
agent_limit(agent::Dealer) = agent.spec.limit

# Desired side quantity is a total, independent of price-level count and the quantity increment.
function agent_plan(agent::Dealer, context::AgentContext)
    actions = feasible_actions(context.own)
    asset = agent.asset
    obs = SpecialistObservation(context.information.reference_price, actions.inventory[asset] * actions.quantity_tick)
    quotes = quote_asset(agent.spec, obs, agent.horizon)
    fee = max(context.fees.maker_rate, context.fees.taker_rate)
    step = context.books[asset].price_tick
    bid = fee_adjusted_limit_price(quotes.bid, 1, fee, step)
    ask = fee_adjusted_limit_price(quotes.ask, -1, fee, step)
    if !isnothing(bid) && !isnothing(ask) && bid >= ask
        bid = nothing  # Omit an infeasible side rather than manufacturing a locked own quote.
    end
    ticks = tick_count(agent.spec.quote_quantity, actions.quantity_tick)
    messages = reconcile_sides(context, asset, isnothing(bid) ? 0 : ticks, isnothing(ask) ? 0 : ticks, bid, ask, GTC())
    return materialize_plan(agent.id, messages)
end
bootstrap_plan(agent::Dealer, context::AgentContext) = agent_plan(agent, context)

# A positive indicative midpoint is a mark, never an executable quote or a second quoting decision.
function dealer_indication(agent::Dealer, reference_price::Float64, inventory_ticks::Int, quantity_tick::Float64, price_tick::Float64)
    quote_record = quote_asset(agent.spec, SpecialistObservation(reference_price, inventory_ticks * quantity_tick), agent.horizon)
    midpoint = quote_record.bid / 2 + quote_record.ask / 2
    bounded = max(price_tick, midpoint)
    isfinite(bounded) && bounded > 0 || throw(ArgumentError("invalid closing indication"))
    return (midpoint = bounded, boundary_adjusted = midpoint < price_tick)
end
