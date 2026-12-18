# Retain every internal state needed to inspect numerical ordering and replay diagnostics.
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
    trace::ReferenceTrace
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
function reference_path(config::RunConfig, draws::PrimitivePaths)
    validate(config)
    validate_draws(draws, config)
    spec = config.fundamentals
    factors, pairs = length(spec.factors), length(config.pairs)
    points = length(draws.mesh)
    market = zeros(points)
    increments = zeros(points - 1)
    levels, variances = zeros(factors, points), zeros(factors, points)
    innovations, brownian, integrated = zeros(factors, points), zeros(factors, points), zeros(factors, points)
    variation = zeros(points)
    baseline, alpha_part = zeros(factors, points), zeros(factors, points)
    eta_part, zeta_part = zeros(factors, points), zeros(factors, points)
    logs, targets, gaps = zeros(2 * pairs, points), zeros(pairs, points), zeros(pairs, points)
    market[1] = log(spec.initial_price)
    variances[:, 1] = [factor.variance.initial_variance for factor in spec.factors]
    baseline[:, 1] = variances[:, 1]
    for (index, pair) in enumerate(config.pairs)
        asset = first_asset(index)
        logs[asset, 1], logs[asset + 1, 1] = log(pair.initial_price_1), log(pair.initial_price_2)
        targets[index, 1] = pair.initial_target
        gaps[index, 1] = logs[asset, 1] - pair.hedge_ratio * logs[asset + 1, 1] - targets[index, 1]
    end

    # These small accumulators reset only at integer public boundaries.
    anchor = zeros(factors)
    c, b, iv = zeros(factors), zeros(factors), zeros(factors)
    q = 0.0
    event_index = 1
    records = MarketEventRecord[]
    for interval in 1:points-1
        left, right = draws.mesh[interval], draws.mesh[interval + 1]
        tick = floor(Int, left)
        if isinteger(left)
            anchor .= view(variances, :, interval)
            fill!(c, 0.0)
            fill!(b, 0.0)
            fill!(iv, 0.0)
            q = 0.0
        end
        dt = right - left
        u = right == tick + 1 ? 1.0 : right - tick
        market_move = spec.log_growth * dt
        for (index, factor) in enumerate(spec.factors)
            variance_left = variances[index, interval]
            continuous = sqrt(variance_left) * draws.factor_return_increments[index, interval]
            factor_move = factor.drift * dt + continuous
            levels[index, interval + 1] = levels[index, interval] + factor_move
            market_move += factor.weight * factor_move
            iv[index] += variance_left * dt
            c[index] += continuous
            b[index] += draws.factor_variance_increments[index, interval]
        end
        increments[interval] = market_move
        market[interval + 1] = market[interval] + market_move
        for (index, pair) in enumerate(config.pairs)
            asset = first_asset(index)
            gap = gaps[index, interval]  # Both legs read exactly the same left-endpoint gap.
            logs[asset, interval + 1] = logs[asset, interval] + pair.loading_1 * market_move -
                pair.correction_1 * gap * dt + pair.residual_sigma_1 * draws.residual_increments[asset, interval]
            logs[asset + 1, interval + 1] = logs[asset + 1, interval] + pair.loading_2 * market_move +
                pair.correction_2 * gap * dt + pair.residual_sigma_2 * draws.residual_increments[asset + 1, interval]
            targets[index, interval + 1] = targets[index, interval]
        end
        for (index, factor) in enumerate(spec.factors)
            variances[index, interval + 1] = channel_variance(factor.variance, anchor[index], u, c[index], b[index], q)
        end

        # Drain every event at this time in ID order, including events at a public tick boundary.
        while event_index <= length(draws.events) && draws.events[event_index].time == right
            event = draws.events[event_index]
            market_before = market[interval + 1]
            asset_logs_before = logs[:, interval + 1]
            variance_before = variances[:, interval + 1]
            spread_before = pair_spreads(config, view(logs, :, interval + 1))
            target_before = targets[:, interval + 1]
            gap_before = spread_before - target_before
            market[interval + 1] += event.mark
            for (index, pair) in enumerate(config.pairs)
                asset = first_asset(index)
                logs[asset, interval + 1] += pair.loading_1 * event.mark
                logs[asset + 1, interval + 1] += pair.loading_2 * event.mark
                chi = pair.loading_1 - pair.hedge_ratio * pair.loading_2
                targets[index, interval + 1] += draws.retention_marks[index, event_index] * chi * event.mark
            end
            q += event.mark^2  # Shared jump feedback is updated once, outside every pair loop.
            for (index, factor) in enumerate(spec.factors)
                variances[index, interval + 1] = channel_variance(factor.variance, anchor[index], u, c[index], b[index], q)
            end
            spread_after = pair_spreads(config, view(logs, :, interval + 1))
            target_after = targets[:, interval + 1]
            push!(records, MarketEventRecord(event, market_before, market[interval + 1],
                asset_logs_before, logs[:, interval + 1], variance_before, variances[:, interval + 1], spread_before, spread_after,
                target_before, target_after, gap_before, spread_after - target_after))
            event_index += 1
        end
        for (index, pair) in enumerate(config.pairs)
            asset = first_asset(index)
            gaps[index, interval + 1] = logs[asset, interval + 1] -
                pair.hedge_ratio * logs[asset + 1, interval + 1] - targets[index, interval + 1]
        end
        for (index, factor) in enumerate(spec.factors)
            channel = factor.variance
            baseline[index, interval + 1] = (1 - u) * anchor[index] + u * (channel.omega + channel.beta * anchor[index])
            alpha_part[index, interval + 1] = channel.alpha * c[index]^2
            eta_part[index, interval + 1] = channel.eta * q
            zeta_part[index, interval + 1] = channel.zeta * b[index]^2
            innovations[index, interval + 1] = c[index]
            brownian[index, interval + 1] = b[index]
            integrated[index, interval + 1] = iv[index]
        end
        variation[interval + 1] = q
    end
    trace = ReferenceTrace(draws.mesh, market, increments, levels, variances, innovations,
        brownian, integrated, variation, baseline, alpha_part, eta_part, zeta_part, logs, targets, gaps)
    public = searchsortedfirst.(Ref(draws.mesh), Float64.(simulation_timestamps(config)))
    public_logs = logs[:, public]
    prices = exp.(public_logs)
    market_prices = exp.(market[public])
    all(price -> isfinite(price) && price > 0, prices) &&
        all(price -> isfinite(price) && price > 0, market_prices) ||
        throw(ArgumentError("log-price path exceeded finite positive price range"))
    all(isfinite, variances) || throw(ArgumentError("factor variance exceeded floating-point range"))
    public_variance = variances[:, public]
    j2 = jump_variance_rate(spec)
    conditional_iv = [conditional_integrated_variance(factor.variance, public_variance[index, column], j2)
        for (index, factor) in enumerate(spec.factors), column in eachindex(public)]
    diffusion = [sum(factor.weight^2 * public_variance[index, column] for (index, factor) in enumerate(spec.factors))
        for column in eachindex(public)]
    market_h = [sum(factor.weight^2 * conditional_iv[index, column] for (index, factor) in enumerate(spec.factors))
        for column in eachindex(public)]
    asset_variance, spread_variance = zeros(2 * pairs, length(public)), zeros(pairs, length(public))
    spreads = zeros(pairs, length(public))
    for (index, pair) in enumerate(config.pairs)
        asset = first_asset(index)
        chi = pair.loading_1 - pair.hedge_ratio * pair.loading_2
        asset_variance[asset, :] = pair.loading_1^2 .* diffusion .+ pair.residual_sigma_1^2
        asset_variance[asset + 1, :] = pair.loading_2^2 .* diffusion .+ pair.residual_sigma_2^2
        spread_variance[index, :] = chi^2 .* diffusion .+ (pair.residual_sigma_1^2 + pair.hedge_ratio^2 * pair.residual_sigma_2^2)
        spreads[index, :] = public_logs[asset, :] - pair.hedge_ratio * public_logs[asset + 1, :]
    end
    jumps = zeros(length(public))
    for event in draws.events
        jumps[time_index(ceil(Int, event.time))] += event.mark
    end
    tick_iv = integrated[:, public]
    tick_iv[:, 1] .= 0.0
    return ReferencePath(draws.seed, prices, public_logs, market[public], market_prices, levels[:, public],
        public_variance, diffusion, j2, conditional_iv, market_h, tick_iv, innovations[:, public],
        brownian[:, public], variation[public], jumps, spreads, targets[:, public], gaps[:, public],
        asset_variance, spread_variance, draws.events, draws.retention_marks, records, trace)
end
