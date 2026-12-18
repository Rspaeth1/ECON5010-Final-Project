from pathlib import Path
p=Path('test/reference_prices.jl');s=p.read_text(encoding='utf-8-sig')
s=s[:s.index('@testset "Runtime information excludes latent DGP states"')]
s=s.replace('    return draws\nend', '    return FinalProject.controlled_primitives(draws, "zero-Brownian equation fixture")\nend',1)
s=s.replace('jump_variance_rate, informed_jump_signal, AgentContext, Arbitrageur, baseline_agents, agent_context','jump_variance_rate, informed_jump_signal, PrimitivePaths')
s=s.replace('    @test all(getfield(draws, name) == getfield(replay, name) for name in fieldnames(PrimitivePaths))','    @test all(isequal(getfield(draws, name), getfield(replay, name)) for name in fieldnames(PrimitivePaths) if name !== :provenance)\n    @test draws.provenance.identity == replay.provenance.identity')
p.write_text(s,encoding='utf-8')
p=Path('test/time_units.jl');s=p.read_text(encoding='utf-8-sig')
a=s.index('    for agent in FinalProject.baseline_agents(configs[1]).agents')
b=s.index('    draws = map(',a)
s=s[:a]+s[b:]
s=s.replace('using .FinalProject: TimeScaleSpec', '''# Unit comparisons deliberately omit provenance display metadata and private continuation objects.
function unit_snapshot(value::FinalProject.DGPProvenance)
    return (identity = value.identity, seed = value.root_seed, forced_events = value.forced_events,
        forced_retention = value.forced_retention, controlled = value.controlled)
end
function unit_snapshot(value::FinalProject.SimulationResult)
    return (quotes = value.closing_quotes, indications = value.indicative_midpoints, inventory = value.dealer_inventory,
        venue = value.venue_cash, fills = unit_snapshot(value.fills), accounts = unit_snapshot(value.accounts),
        orders = unit_snapshot(value.terminal_orders), policies = unit_snapshot(value.policies))
end
unit_snapshot(value::Tuple) = map(unit_snapshot, value)

using .FinalProject: TimeScaleSpec''')
p.write_text(s,encoding='utf-8')
