# The arbitrageur has a real per-asset capacity but no implemented trading objective.
struct Arbitrageur <: TradingAgent
    id::Symbol
    limit::Float64
    hedge_ratios::Tuple{Vararg{Float64}}
end
Arbitrageur(config::RunConfig) = Arbitrageur(:arbitrageur, config.flow.arbitrageur_limit, Tuple(pair.hedge_ratio for pair in config.pairs))
agent_group(::Arbitrageur) = :arbitrageur
agent_limit(agent::Arbitrageur) = agent.limit
policy_label(::Arbitrageur) = "Arbitrageur (inactive)"
