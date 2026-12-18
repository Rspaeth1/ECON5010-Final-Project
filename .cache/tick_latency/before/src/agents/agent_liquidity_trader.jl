# Random flow supplies an unpriced standing TICK instruction, independent of displayed depth.
struct LiquidityTrader <: TradingAgent
    id::Symbol
    asset::Int
    arrival_probability::Float64
    limit::Union{Nothing,Float64}
end
LiquidityTrader(config::RunConfig, asset::Int) = LiquidityTrader(Symbol("liquidity_$asset"), asset, config.flow.liquidity_probability, config.flow.liquidity_limit)
agent_group(::LiquidityTrader) = :liquidity
agent_assets(agent::LiquidityTrader, ::Int) = agent.asset:agent.asset
agent_limit(agent::LiquidityTrader) = agent.limit
function agent_plan(agent::LiquidityTrader, context::AgentContext)
    actions = feasible_actions(context.own)
    info = context.information
    info.arrival < agent.arrival_probability || return OrderPlan(agent.id)
    side = info.direction ? 1 : -1
    ticks = min(tick_count(info.size, actions.quantity_tick), feasible_quantity(actions, agent.asset, side))
    ticks > 0 || return OrderPlan(agent.id)
    order = MarketOrder(side * ticks * actions.quantity_tick; tif = TICK())
    return materialize_plan(agent.id, [NewOrder(agent.asset, order)])
end
