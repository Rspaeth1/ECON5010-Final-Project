from pathlib import Path
p=Path('src/virtual_exchange/accounting.jl');s=p.read_text(encoding='utf-8-sig')
a=s.index('# Private accepted-order state');b=s.index('# Fill identity',a)
block=s[a:b]
f=block.index('function own_snapshot(')
types=block[:f]
function=block[f:]
s=s[:a]+s[b:];p.write_text(s,encoding='utf-8')
p=Path('src/agents/agent_interface.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('agent_information(::TradingAgent, runtime) = nothing\n','')
s=s.replace('struct AgentContext{I}',types+'\nstruct AgentContext{I}')
p.write_text(s,encoding='utf-8')
p=Path('src/agents/agent_informed_trader.jl');s=p.read_text(encoding='utf-8-sig')
a=s.index('# Whole-remainder assignment')
info=s[:a];s=s[a:]
s=s.replace('agent_information(agent::InformedTrader, runtime) = informed_jump_signal(runtime.reference, runtime.next_tick, agent.lookahead)\n','')
p.write_text(s,encoding='utf-8')
p=Path('src/agents/agent_dealer.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('agent_information(agent::Dealer, runtime) = (reference_price = runtime.reference.prices[agent.asset, time_index(runtime.next_tick)],)\n','')
p.write_text(s,encoding='utf-8')
p=Path('src/agents/agent_liquidity_trader.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('agent_information(agent::LiquidityTrader, runtime) = liquidity_observation(runtime.flow, agent.asset, runtime.next_tick)\n','')
p.write_text(s,encoding='utf-8')
# Signal data are part of the permitted protocol; selection from private data is a runtime responsibility.
index=info.index('# Event records are compact')
p=Path('src/agents/agent_interface.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('struct AgentContext{I}',info[:index]+'\nstruct AgentContext{I}')
p.write_text(s,encoding='utf-8')
Path('src/main/observations.jl').write_text('''# Runtime-only authorization assembles frozen permitted values without invoking a policy on private state.
'''+function+'\n'+info[index:]+'''
# Role permissions are runtime contracts; only the resulting immutable values enter policy callbacks.
authorized_information(::TradingAgent, reference::RuntimeReference, flow::TradingInputs, time::Int) = nothing
authorized_information(agent::Dealer, reference::RuntimeReference, flow::TradingInputs, time::Int) =
    (reference_price = reference.prices[agent.asset,time_index(time)],)
authorized_information(agent::LiquidityTrader, reference::RuntimeReference, flow::TradingInputs, time::Int) =
    liquidity_observation(flow,agent.asset,time)
authorized_information(agent::InformedTrader, reference::RuntimeReference, flow::TradingInputs, time::Int) =
    informed_jump_signal(reference,time,agent.lookahead)
''',encoding='utf-8')
p=Path('src/main/simulation.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('agent_information(agent, runtime), Tuple(runtime.published_midpoints)', 'authorized_information(agent, runtime.reference, runtime.flow, runtime.next_tick), Tuple(runtime.published_midpoints)')
p.write_text(s,encoding='utf-8')
p=Path('src/main/FinalProject.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('include("reference_data.jl")','include("reference_data.jl")\ninclude("observations.jl")')
p.write_text(s,encoding='utf-8')
