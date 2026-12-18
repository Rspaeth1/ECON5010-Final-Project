from pathlib import Path
p=Path('src/price_series_generation/random_draws.jl')
s=p.read_text(encoding='utf-8-sig')
s=s.replace('    liquidity_arrivals::Matrix{Float64}\n    liquidity_directions::Matrix{Bool}\n    liquidity_sizes::Matrix{Float64}\n    latency_seed::UInt64\n    liquidity_price_draws::Matrix{Float64}', '    provenance::DGPProvenance')
a=s.index('    arrivals, price_draws, sizes = zeros(')
b=s.index('\nend\n',a)
s=s[:a]+'''    return PrimitivePaths(seed, mesh, copy(schedule), retained,
        brownian_increments(seed, factor_names .* "/return", mesh),
        brownian_increments(seed, factor_names .* "/variance", mesh),
        brownian_increments(seed, residual_names, mesh),
        dgp_provenance(config, seed; events = !isnothing(events), retention = !isnothing(retention_marks)))'''+s[b:]
s=s.replace('    validate_events(draws.events, config)\n    mesh = draws.mesh', '    draws.provenance.identity == dgp_identity(config) || throw(ArgumentError("primitive process/row identity mismatch"))\n    validate_events(draws.events, config)\n    mesh = draws.mesh')
a=s.index('    !isempty(mesh) && first(mesh)')
b=s.index('    for time in Iterators.flatten',a)
s=s[:a]+'''    !isempty(mesh) && first(mesh) == 0 && last(mesh) == config.periods || throw(ArgumentError("invalid mesh endpoints"))
    for index in 2:length(mesh)
        interval = mesh[index] - mesh[index - 1]
        isfinite(interval) && 0 < interval <= config.fundamentals.max_substep + 16eps(Float64(config.periods)) ||
            throw(ArgumentError("mesh intervals must increase within max_substep"))
    end
'''+s[b:]
a=s.index('        (:residual_increments, (2 * pairs, intervals)),')
b=s.index('\n    for (name, shape)',a)
s=s[:a]+'        (:residual_increments, (2 * pairs, intervals)))'+s[b:]
s=s.replace('    validate(coarse_config)\n    mesh = reference_mesh', '''    validate(coarse_config)
    merge(fine.provenance.identity, (max_substep = 0.0,)) == dgp_identity(coarse_config; resolution = false) ||
        throw(ArgumentError("coarsening requires the same process and named row identities"))
    mesh = reference_mesh''')
s=s.replace('    return PrimitivePaths(fine.seed, mesh, fine.events, fine.retention_marks,\n        aggregate(fine.factor_return_increments), aggregate(fine.factor_variance_increments),\n        aggregate(fine.residual_increments), fine.liquidity_arrivals, fine.liquidity_directions,\n        fine.liquidity_sizes, fine.latency_seed, fine.liquidity_price_draws)', '''    provenance = dgp_provenance(coarse_config, fine.seed; events = fine.provenance.forced_events,
        retention = fine.provenance.forced_retention, controlled = fine.provenance.controlled)
    return PrimitivePaths(fine.seed, mesh, copy(fine.events), copy(fine.retention_marks),
        aggregate(fine.factor_return_increments), aggregate(fine.factor_variance_increments),
        aggregate(fine.residual_increments), provenance)''')
p.write_text(s,encoding='utf-8')
p=Path('src/price_series_generation/reference_prices.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('    trace::Union{Nothing,ReferenceTrace}', '    provenance::DGPProvenance\n    trace::Union{Nothing,ReferenceTrace}')
s=s.replace('    columns, pairs = config.periods + 1, length(config.pairs)', '    path.provenance.identity == dgp_identity(config) || throw(ArgumentError("reference process/row identity mismatch"))\n    columns, pairs = config.periods + 1, length(config.pairs)')
s=s.replace('asset_variance, spread_variance, draws.events, draws.retention_marks, records, trace)', 'asset_variance, spread_variance, copy(draws.events), copy(draws.retention_marks), records, draws.provenance, trace)')
p.write_text(s,encoding='utf-8')
