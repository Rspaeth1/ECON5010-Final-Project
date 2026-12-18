# Optional audit storage; normal generation keeps only rolling states and public observations.
struct ReferenceTrace
    times::Vector{Float64}
    market_log_prices::Vector{Float64}
    market_increments::Vector{Float64}  # Common continuous increments, excluding discrete marks
    factor_levels::Matrix{Float64}
    factor_variances::Matrix{Float64}
    continuous_innovations::Matrix{Float64}  # C within the current public tick
    variance_brownian::Matrix{Float64}  # B within the current public tick
    integrated_variance::Matrix{Float64}  # Left-endpoint numerical integral within the tick
    jump_variation::Vector{Float64}  # Q, the sum of individual squared marks within the tick
    variance_baseline::Matrix{Float64}
    continuous_feedback::Matrix{Float64}
    jump_feedback::Matrix{Float64}
    brownian_feedback::Matrix{Float64}
    asset_log_prices::Matrix{Float64}
    spread_targets::Matrix{Float64}
    gaps::Matrix{Float64}
end

# Allocate the full numerical history only when an audit or substep export explicitly needs it.
function ReferenceTrace(times::Vector{Float64}, factors::Int, pairs::Int)
    points = length(times)
    return ReferenceTrace(copy(times), zeros(points), zeros(points - 1), zeros(factors, points),
        zeros(factors, points), zeros(factors, points), zeros(factors, points), zeros(factors, points),
        zeros(points), zeros(factors, points), zeros(factors, points), zeros(factors, points),
        zeros(factors, points), zeros(2 * pairs, points), zeros(pairs, points), zeros(pairs, points))
end

# Save the post-event state and its variance decomposition without changing the recursion.
function record_reference_substep!(trace::ReferenceTrace, column::Int, spec::FundamentalSpec,
                                   market, levels, variances, c, b, iv, q, anchor, u, logs, targets, gaps)
    trace.market_log_prices[column] = market
    trace.factor_levels[:, column] = levels
    trace.factor_variances[:, column] = variances
    trace.continuous_innovations[:, column] = c
    trace.variance_brownian[:, column] = b
    trace.integrated_variance[:, column] = iv
    trace.jump_variation[column] = q
    trace.asset_log_prices[:, column] = logs
    trace.spread_targets[:, column] = targets
    trace.gaps[:, column] = gaps
    for (index, factor) in enumerate(spec.factors)
        channel = factor.variance
        trace.variance_baseline[index, column] = (1 - u) * anchor[index] + u * (channel.omega + channel.beta * anchor[index])
        trace.continuous_feedback[index, column] = channel.alpha * c[index]^2
        trace.jump_feedback[index, column] = channel.eta * q
        trace.brownian_feedback[index, column] = channel.zeta * b[index]^2
    end
    return
end

# Event snapshots distinguish a direct price jump from target retention and variance feedback.
struct MarketEventRecord
    event::MarketEvent
    market_before::Float64
    market_after::Float64
    asset_logs_before::Vector{Float64}
    asset_logs_after::Vector{Float64}
    variance_before::Vector{Float64}
    variance_after::Vector{Float64}
    spread_before::Vector{Float64}
    spread_after::Vector{Float64}
    target_before::Vector{Float64}
    target_after::Vector{Float64}
    gap_before::Vector{Float64}
    gap_after::Vector{Float64}
end

# Public reference states and researcher diagnostics use columns time + 1.
struct ReferencePath
    primitive_seed::UInt64  # Actual root used for the named primitive streams
    reference_prices::Matrix{Float64}
    asset_log_prices::Matrix{Float64}
    market_log_prices::Vector{Float64}
    market_prices::Vector{Float64}
    factor_levels::Matrix{Float64}
    factor_variances::Matrix{Float64}
    market_diffusion_variance::Vector{Float64}
    jump_variance_rate::Float64
    factor_conditional_iv::Matrix{Float64}
    market_conditional_iv::Vector{Float64}
    factor_integrated_variance::Matrix{Float64}
    continuous_innovations::Matrix{Float64}
    variance_brownian::Matrix{Float64}
    jump_variation::Vector{Float64}
    market_jump_returns::Vector{Float64}
    spreads::Matrix{Float64}
    spread_targets::Matrix{Float64}
    gaps::Matrix{Float64}
    asset_diffusion_variance::Matrix{Float64}
    spread_diffusion_variance::Matrix{Float64}
    events::Vector{MarketEvent}
    retention_marks::Matrix{Bool}
    event_records::Vector{MarketEventRecord}
    provenance::DGPProvenance
    trace::Union{Nothing,ReferenceTrace}  # Absent unless full numerical diagnostics were requested
end

# Public time is independent of Julia's one-based column indices.
simulation_timestamps(path::ReferencePath) = 0:size(path.reference_prices, 2)-1

# Expose the specified instantaneous log and price variance units to researcher diagnostics.
function asset_variance_rates(path::ReferencePath, config::RunConfig, asset::Int, time::Int)
    column = time_index(time)
    pair = config.pairs[cld(asset, 2)]
    loading = isodd(asset) ? pair.loading_1 : pair.loading_2
    diffusion = path.asset_diffusion_variance[asset, column]
    jump = loading^2 * path.jump_variance_rate
    return (diffusion_log_variance_rate = diffusion, jump_log_variance_rate = jump,
        total_log_variance_rate = diffusion + jump,
        price_diffusion_variance_rate = path.reference_prices[asset, column]^2 * diffusion)
end

# Reject incompatible public reference inputs before any agent acts.
function validate_reference_path(path::ReferencePath, config::RunConfig)
    path.provenance.identity == dgp_identity(config) || throw(ArgumentError("reference process/row identity mismatch"))
    columns, pairs = config.periods + 1, length(config.pairs)
    size(path.reference_prices) == (2 * pairs, columns) || throw(ArgumentError("reference price dimensions disagree with config"))
    size(path.spread_targets) == (pairs, columns) && length(path.market_log_prices) == columns ||
        throw(ArgumentError("reference diagnostic dimensions disagree with config"))
    all(price -> isfinite(price) && price > 0, path.reference_prices) ||
        throw(ArgumentError("reference prices must be finite and positive"))
    return
end

# Derive the pair identity from current asset logs and its current latent target.
function pair_spreads(config::RunConfig, logs::AbstractVector)
    return [logs[first_asset(index)] - pair.hedge_ratio * logs[first_asset(index) + 1]
        for (index, pair) in enumerate(config.pairs)]
end

# Generate the coupled exogenous process with Euler returns and algebraic anchored variance.
function reference_path(config::RunConfig, draws::PrimitivePaths; retain_trace::Bool = false)
    validate(config)
    validate_draws(draws, config)
    spec = config.fundamentals
    factors, pairs = length(spec.factors), length(config.pairs)
    points, columns = length(draws.mesh), config.periods + 1

    # Euler updates require only the preceding state, not a matrix of every numerical substep.
    market = log(spec.initial_price)
    levels = zeros(factors)
    variances = [factor.variance.initial_variance for factor in spec.factors]
    logs, targets, gaps = zeros(2 * pairs), zeros(pairs), zeros(pairs)
    for (index, pair) in enumerate(config.pairs)
        asset = first_asset(index)
        logs[asset], logs[asset + 1] = log(pair.initial_price_1), log(pair.initial_price_2)
        targets[index] = pair.initial_target
        gaps[index] = logs[asset] - pair.hedge_ratio * logs[asset + 1] - targets[index]
    end

    # Public-tick observations support the simulation, forecasts, statistics, and standard figures.
    public_market = zeros(columns)
    public_levels, public_variances = zeros(factors, columns), zeros(factors, columns)
    public_logs, public_targets, public_gaps = zeros(2 * pairs, columns), zeros(pairs, columns), zeros(pairs, columns)
    innovations, brownian, integrated = zeros(factors, columns), zeros(factors, columns), zeros(factors, columns)
    variation = zeros(columns)
    public_market[1] = market
    public_variances[:, 1] = variances
    public_logs[:, 1], public_targets[:, 1], public_gaps[:, 1] = logs, targets, gaps

    # Tick anchors and cumulative innovations reset only at integer public boundaries.
    anchor = copy(variances)
    c, b, iv = zeros(factors), zeros(factors), zeros(factors)
    q = 0.0
    trace = retain_trace ? ReferenceTrace(draws.mesh, factors, pairs) : nothing
    if !isnothing(trace)
        # Initial feedback is zero; its baseline is the configured variance before any update.
        trace.market_log_prices[1] = market
        trace.factor_variances[:, 1] = variances
        trace.variance_baseline[:, 1] = variances
        trace.asset_log_prices[:, 1] = logs
        trace.spread_targets[:, 1] = targets
        trace.gaps[:, 1] = gaps
    end
    finite_variances = true  # Check every numerical endpoint even when no history is retained.
    event_index = 1
    records = MarketEventRecord[]
    for interval in 1:points-1
        left, right = draws.mesh[interval], draws.mesh[interval + 1]
        tick = floor(Int, left)
        if isinteger(left)
            anchor .= variances
            fill!(c, 0.0)
            fill!(b, 0.0)
            fill!(iv, 0.0)
            q = 0.0
        end
        dt = right - left
        u = right == tick + 1 ? 1.0 : right - tick
        market_move = spec.log_growth * dt
        for (index, factor) in enumerate(spec.factors)
            variance_left = variances[index]
            continuous = sqrt(variance_left) * draws.factor_return_increments[index, interval]
            factor_move = factor.drift * dt + continuous
            levels[index] = levels[index] + factor_move
            market_move += factor.weight * factor_move
            iv[index] += variance_left * dt
            c[index] += continuous
            b[index] += draws.factor_variance_increments[index, interval]
        end
        market = market + market_move
        for (index, pair) in enumerate(config.pairs)
            asset = first_asset(index)
            gap = gaps[index]  # Both legs read exactly the same left-endpoint gap.
            logs[asset] = logs[asset] + pair.loading_1 * market_move -
                pair.correction_1 * gap * dt + pair.residual_sigma_1 * draws.residual_increments[asset, interval]
            logs[asset + 1] = logs[asset + 1] + pair.loading_2 * market_move +
                pair.correction_2 * gap * dt + pair.residual_sigma_2 * draws.residual_increments[asset + 1, interval]
        end
        for (index, factor) in enumerate(spec.factors)
            variances[index] = channel_variance(factor.variance, anchor[index], u, c[index], b[index], q)
        end

        # Drain every event at this time in ID order, including events at a public tick boundary.
        while event_index <= length(draws.events) && draws.events[event_index].time == right
            event = draws.events[event_index]
            market_before = market
            asset_logs_before = copy(logs)
            variance_before = copy(variances)
            spread_before = pair_spreads(config, logs)
            target_before = copy(targets)
            gap_before = spread_before - target_before
            market += event.mark
            for (index, pair) in enumerate(config.pairs)
                asset = first_asset(index)
                logs[asset] += pair.loading_1 * event.mark
                logs[asset + 1] += pair.loading_2 * event.mark
                chi = pair.loading_1 - pair.hedge_ratio * pair.loading_2
                targets[index] += draws.retention_marks[index, event_index] * chi * event.mark
            end
            q += event.mark^2  # Shared jump feedback is updated once, outside every pair loop.
            for (index, factor) in enumerate(spec.factors)
                variances[index] = channel_variance(factor.variance, anchor[index], u, c[index], b[index], q)
            end
            spread_after = pair_spreads(config, logs)
            target_after = copy(targets)
            push!(records, MarketEventRecord(event, market_before, market,
                asset_logs_before, copy(logs), variance_before, copy(variances), spread_before, spread_after,
                target_before, target_after, gap_before, spread_after - target_after))
            event_index += 1
        end
        for (index, pair) in enumerate(config.pairs)
            asset = first_asset(index)
            gaps[index] = logs[asset] - pair.hedge_ratio * logs[asset + 1] - targets[index]
        end
        finite_variances &= all(isfinite, variances)
        if !isnothing(trace)
            trace.market_increments[interval] = market_move
            record_reference_substep!(trace, interval + 1, spec, market, levels, variances,
                c, b, iv, q, anchor, u, logs, targets, gaps)
        end
        if isinteger(right)
            column = time_index(Int(right))
            public_market[column] = market
            public_levels[:, column] = levels
            public_variances[:, column] = variances
            public_logs[:, column] = logs
            public_targets[:, column] = targets
            public_gaps[:, column] = gaps
            innovations[:, column], brownian[:, column], integrated[:, column] = c, b, iv
            variation[column] = q
        end
    end
    prices = exp.(public_logs)
    market_prices = exp.(public_market)
    all(price -> isfinite(price) && price > 0, prices) &&
        all(price -> isfinite(price) && price > 0, market_prices) ||
        throw(ArgumentError("log-price path exceeded finite positive price range"))
    finite_variances || throw(ArgumentError("factor variance exceeded floating-point range"))
    j2 = jump_variance_rate(spec)
    conditional_iv = [conditional_integrated_variance(factor.variance, public_variances[index, column], j2)
        for (index, factor) in enumerate(spec.factors), column in 1:columns]
    diffusion = [sum(factor.weight^2 * public_variances[index, column] for (index, factor) in enumerate(spec.factors))
        for column in 1:columns]
    market_h = [sum(factor.weight^2 * conditional_iv[index, column] for (index, factor) in enumerate(spec.factors))
        for column in 1:columns]
    asset_variance, spread_variance = zeros(2 * pairs, columns), zeros(pairs, columns)
    spreads = zeros(pairs, columns)
    for (index, pair) in enumerate(config.pairs)
        asset = first_asset(index)
        chi = pair.loading_1 - pair.hedge_ratio * pair.loading_2
        asset_variance[asset, :] = pair.loading_1^2 .* diffusion .+ pair.residual_sigma_1^2
        asset_variance[asset + 1, :] = pair.loading_2^2 .* diffusion .+ pair.residual_sigma_2^2
        spread_variance[index, :] = chi^2 .* diffusion .+ (pair.residual_sigma_1^2 + pair.hedge_ratio^2 * pair.residual_sigma_2^2)
        spreads[index, :] = public_logs[asset, :] - pair.hedge_ratio * public_logs[asset + 1, :]
    end
    jumps = zeros(columns)
    for event in draws.events
        jumps[time_index(ceil(Int, event.time))] += event.mark
    end
    return ReferencePath(draws.seed, prices, public_logs, public_market, market_prices, public_levels,
        public_variances, diffusion, j2, conditional_iv, market_h, integrated, innovations,
        brownian, variation, jumps, spreads, public_targets, public_gaps,
        asset_variance, spread_variance, copy(draws.events), copy(draws.retention_marks), records, draws.provenance, trace)
end
