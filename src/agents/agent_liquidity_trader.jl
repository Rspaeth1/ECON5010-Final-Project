# Price-sensitive flow makes at most one directional TICK submission from frozen current information.
mutable struct LiquidityTrader <: TradingAgent
    id::Symbol
    asset::Int
    arrival_probability::Float64
    limit::Union{Nothing,Float64}
    midpoint::Float64
    valuation_model::Symbol
    last_diagnostic::NamedTuple
end
LiquidityTrader(config::RunConfig, asset::Int) = LiquidityTrader(Symbol("liquidity_$asset"), asset, config.flow.liquidity_probability,
    config.flow.liquidity_limit,NaN,config.flow.valuation_model,NamedTuple())
agent_group(::LiquidityTrader) = :liquidity
agent_assets(agent::LiquidityTrader, ::Int) = agent.asset:agent.asset
agent_limit(agent::LiquidityTrader) = agent.limit
function agent_plan(agent::LiquidityTrader, context::AgentContext)
    actions = feasible_actions(context.own)
    info = context.information
    if agent.valuation_model===:fundamental
        agent.midpoint=exp(info.log_price_observation)
    else
        midpoint=valid_midpoint(best_bid_ask(observed_book(context,agent.asset)))
        isfinite(midpoint) && (agent.midpoint=midpoint)
    end
    agent.last_diagnostic=(time=context.time,agent=agent.id,asset=agent.asset,valuation=agent.midpoint,
        log_observation=get(info,:log_price_observation,NaN),arrival=info.arrival<agent.arrival_probability,
        direction=info.direction ? 1 : -1,drawn_quantity=info.size,concession=info.concession)
    info.arrival < agent.arrival_probability && isfinite(agent.midpoint) || return OrderPlan(agent.id)
    side = info.direction ? 1 : -1
    ticks = min(tick_count(info.size, actions.quantity_tick), feasible_quantity(actions, agent.asset, side))
    ticks > 0 || return OrderPlan(agent.id)
    bound=agent.midpoint*exp(side*info.concession)
    price=bounded_limit_price(bound,side,context.books[agent.asset].price_tick)
    isnothing(price) && return OrderPlan(agent.id)
    order = LimitOrder(side * ticks * actions.quantity_tick,price; tif = TICK(),marketable=true)
    return materialize_plan(agent.id, [NewOrder(agent.asset, order)])
end
