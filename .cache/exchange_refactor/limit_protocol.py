from pathlib import Path
replacements={
 'src/agents/agent_interface.jl':[('agent_limit(::TradingAgent, config::RunConfig) = config.flow.arbitrageur_limit','agent_limit(agent::TradingAgent) = throw(ArgumentError("declare an inventory bound for $(agent_id(agent))"))')],
 'src/agents/agent_dealer.jl':[('agent_limit(agent::Dealer, config::RunConfig) = agent.spec.limit','agent_limit(agent::Dealer) = agent.spec.limit')],
 'src/agents/agent_liquidity_trader.jl':[('agent_limit(agent::LiquidityTrader, config::RunConfig) = agent.limit','agent_limit(agent::LiquidityTrader) = agent.limit')],
 'src/agents/agent_informed_trader.jl':[('agent_limit(agent::InformedTrader, config::RunConfig) = agent.limit','agent_limit(agent::InformedTrader) = agent.limit')],
 'src/agents/agent_arbitrageur.jl':[('agent_limit(agent::Arbitrageur, config::RunConfig) = agent.limit','agent_limit(agent::Arbitrageur) = agent.limit')],
 'src/main/simulation.jl':[('agent_limit(agent, config)','agent_limit(agent)')],
 'test/simulation.jl':[('F.agent_limit(::ProbeAgent, config::F.RunConfig) = 10.0','F.agent_limit(::ProbeAgent) = 10.0')],
 'docs/agents.md':[('`agent_limit(agent,config)`','`agent_limit(agent)`'),('Initial configured own inventory bound; assembly only','Configured own inventory bound; assembly only')]
}
for name,changes in replacements.items():
 p=Path(name);s=p.read_text(encoding='utf-8-sig')
 for old,new in changes:
  assert old in s,(name,old)
  s=s.replace(old,new)
 p.write_text(s,encoding='utf-8')
