# Reserve a participant for the future arbitrage strategy.
struct Arbitrageur <: TradingAgent
    account::Account  # Uses the same per-asset balances as other accounts
end

# The inactive baseline account starts flat and has no position capacity.
function Arbitrageur(config::RunConfig)
    return Arbitrageur(open_agent_account(config, :arbitrageur, 0, config.arbitrageur_fee))
end

# The reserved baseline turn sends no orders.
agent_group(::Arbitrageur) = :arbitrageur
agent_order(::Arbitrageur, ::AgentContext, ::Int) = nothing
