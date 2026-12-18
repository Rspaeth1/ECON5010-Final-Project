from pathlib import Path
p=Path('scripts/write_outputs.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('# Use the center of the bid and ask to measure how far quotes are from reference.\nmidpoint(quote_record) = valid_midpoint(quote_record)\n\n','')
a=s.index('# Compute the quoted log-price spread');b=s.index('# Indicative and executable errors',a)
s=s[:a]+s[b:]
s=s.replace('closing_spread(run,','closing_spread_series(run,')
p.write_text(s,encoding='utf-8')
p=Path('scripts/run_sensitivity.jl');s=p.read_text(encoding='utf-8-sig')
a=s.index('# Compare quotes to fundamentals');b=s.index('# Run the full grid',a)
s=s[:a]+s[b:]
s=s.replace('            price_rmse, spread_rmse, reference_sd = sweep_diagnostics(config, path, result)','            metrics = FinalProject.comparison_metrics(config,path,result)')
s=s.replace('price_rmse, spread_rmse, reference_sd, reference.reused)', 'metrics.price_rmse, metrics.spread_rmse, metrics.reference_spread_sd, reference.reused)')
p.write_text(s,encoding='utf-8')
