from pathlib import Path
p=Path('scripts/write_outputs.jl');s=p.read_text(encoding='utf-8-sig')
a=s.index('    open(joinpath(outdir, "flow_provenance.toml")');b=s.index('    write_public_quotes',a)
s=s[:a]+'    FinalProject.write_flow_metadata(outdir,run.continuation.flow)\n'+s[b:]
p.write_text(s,encoding='utf-8')
p=Path('scripts/run_sensitivity.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('            flow = draw_trading_inputs(config)','            flow = draw_trading_inputs(config)\n            FinalProject.write_flow_metadata(case_dir,flow)')
p.write_text(s,encoding='utf-8')
p=Path('docs/model.md');s=p.read_text(encoding='utf-8-sig')
a=s.index('The existing dealer approximation retains');b=s.index('## RNG isolation and refinement',a)
s=s[:a]+'''The dealer currency-price sigma and public-tick horizon remain independent of latent DGP variance. Policies now decide from a common beginning-of-tick cutoff using frozen authorized observations. The informed trader receives exact compact post-event asset midpoints, constructs fee-screened DATE limits, and uses target-zero TICK markets when no event is visible. It has no private dealer forecast or forced event-date exit. See [implemented agents](agents.md), [exchange rules](exchange.md), and [runtime/data contracts](runtime.md) for the complete current interfaces and semantics.

Venue fees are full-precision fractions of fill notional, with maker/taker roles assigned per fill. Default rates remain 0.0005 and 0.001. Funded-mode development is deferred and unsupported configurations are rejected. The numeric DGP equations, conditional IV, named Brownian/jump streams, and configurable horizon conversion remain unchanged.

'''+s[b:]
s=s.replace('Agent replay tests check DGP exogeneity.', 'Separate flow/policy streams and provenance tests check DGP exogeneity; prepared runtime inputs contain no fine Brownian matrices.')
s=s.replace('Figures show market/asset paths, factors and IV, spreads/targets/gaps, event markers, and the first factor\'s baseline, alpha-C-squared, eta-Q, and zeta-B-squared contributions.', 'Figures distinguish reference prices, executable BBOs, read-only indicative closes, factors and IV, spreads/targets/gaps, event markers, and the first factor\'s baseline, alpha-C-squared, eta-Q, and zeta-B-squared contributions.')
s=s.replace('Exchange/accounting/latency regression tests continue through their ordinary entry points.', 'Exchange/accounting/latency tests now cover frozen plans, persistent priced/unpriced orders, asset-local lifetimes, stable priority, full-precision fees, and one-tick/full-run agreement.')
s=s.replace('The informed signal provides', 'The historical informed signal provided')
p.write_text(s,encoding='utf-8')
p=Path('docs/roadmap.md');s=p.read_text(encoding='utf-8-sig')
a=s.index('The current baseline records');b=s.index('\n\n',a)
s=s[:a]+'''The current baseline records executable quotes, read-only indicative closes, and specialist inventories under frozen liquidity/informed plans. The arbitrageur has a configurable default capacity of 200 units per asset but its policy remains inactive. Its objective and forecasting/DP rules remain later work; its current permitted observation interface is defined in [agents.md](agents.md).'''+s[b:]
p.write_text(s,encoding='utf-8')
# Preserve earlier measurements as explicitly historical records, not new performance claims.
previous=Path('.cache/exchange_refactor/before/README.md').read_text(encoding='utf-8-sig')
a=previous.find('The December 9, 2026 substep-storage comparison')
if a>=0:
 Path('docs/performance_history.md').write_text('# Historical performance records\n\nThese measurements predate the frozen-plan/persistent-order refactor. They do not describe its current performance; see verification.md for fresh measurements.\n\n'+previous[a:],encoding='utf-8')
