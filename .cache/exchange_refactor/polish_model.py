from pathlib import Path
p=Path('docs/model.md');s=p.read_text(encoding='utf-8-sig')
s=s.replace('Everything else stays numerically unchanged:', 'The horizon adapter leaves all other numbers unchanged (the separate exchange/agent revision changes its own defaults, documented in README):')
s=s.replace('The following values were selected for the checked-in examples. Their role is to provide configurable, reproducible demonstration settings.', 'The following table describes the current editable baseline in resolved per-tick units. Source dimensional numbers use its declared 525600-tick horizon. The smaller examples use the first two factors and a maximum substep of 0.05; these are reproducible demonstration settings without target calibration.')
s=s.replace('| Factor count and weights | Two factors, weights `1.0` and `0.5` |','| Factor count and weights | Three factors, weights `(1.0,0.5,0.5)` |\n| Public clock | 480 ticks; one-minute physical labels |')
s=s.replace('| Constant factor drifts | Both zero,', '| Constant factor drifts | All zero,')
s=s.replace('| Variance coefficients | Both use `alpha=0.05`, `beta=0.90`; `omega=(4e-7,2e-7)`, `eta=(0.01,0.005)`, `zeta=(1e-7,5e-8)` |','| Variance coefficients | All use `alpha=0.05`, `beta=0.90`; `omega=(4e-7,2e-7,8e-7)`, `eta=(0.01,0.005,0.02)`, `zeta=(1e-7,5e-8,7e-8)` |')
s=s.replace('approximately `(1.84e-5,9.2e-6)`','approximately `(1.84e-5,9.2e-6,3.42e-5)`')
s=s.replace('| Numerical grid | Maximum step `0.05`, equal regular subdivisions per tick, exact event-time insertion |','| Numerical grid | Requested maximum `0.016667`; actual regular spacing `1/60` tick, with exact event-time insertion |')
s=s.replace('## RNG isolation and refinement','''## RNG isolation and refinement

DGP drivers and trading inputs are prepared separately. `draw_primitives` contains no flow arrays or policy sampler. `draw_trading_inputs` records its own root and generating law, defaulting to the run seed's named streams; an explicit different flow root can be used with the same compatible reference dataset.
''')
p.write_text(s,encoding='utf-8')
p=Path('docs/runtime.md');s=p.read_text(encoding='utf-8-sig')
s += '\nPractical legacy `RunConfig` constructor arities remain per-tick. Their reserved positional depth slot must be one and has no operational sizing/depth role; source `book.depth` is always rejected with migration guidance.\n'
p.write_text(s,encoding='utf-8')
