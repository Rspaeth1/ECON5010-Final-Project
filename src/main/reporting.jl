# Closing reports distinguish executable liquidity from a read-only policy indication.
struct PublicObservation{Q<:AbstractVector{Quote},I<:AbstractVector{Float64}}
    time::Int
    quotes::Q
    indicative_midpoints::I
end

# History references the same matrices as SimulationResult rather than duplicating quote vectors.
struct ObservationHistory <: AbstractVector{PublicObservation}
    quotes::Matrix{Quote}
    indications::Matrix{Float64}
end
Base.IndexStyle(::Type{ObservationHistory}) = IndexLinear()
Base.size(history::ObservationHistory) = (size(history.quotes, 2),)
Base.getindex(history::ObservationHistory, index::Int) = PublicObservation(index - 1, view(history.quotes, :, index), view(history.indications, :, index))

# Missing or nonpositive executable observations are excluded consistently from both reporting paths.
valid_midpoint(quote_record::Quote) = isfinite(quote_record.bid) && isfinite(quote_record.ask) && 0 < quote_record.bid <= quote_record.ask ? quote_record.bid / 2 + quote_record.ask / 2 : NaN
function valid_log_spread(first::Float64, second::Float64, hedge::Float64)
    return isfinite(first) && isfinite(second) && first > 0 && second > 0 ? log(first) - hedge * log(second) : NaN
end
function valid_rmse(errors)
    total, count = 0.0, 0
    for value in errors
        isfinite(value) || continue
        total += value^2
        count += 1
    end
    return count == 0 ? NaN : sqrt(total / count)
end

# Compare the realized integral over (n,n+1] with the forecast formed at n on that same interval.
function aligned_tick_integrated_variance(path::ReferencePath, factor::Int)
    columns = size(path.factor_integrated_variance, 2)
    return (ending_times = 1:columns-1,
        numerical = view(path.factor_integrated_variance, factor, 2:columns),
        conditional = view(path.factor_conditional_iv, factor, 1:columns-1))
end

# Plot the variance decomposition at public closes unless a full audit trace was requested.
function variance_contribution_series(path::ReferencePath, config::RunConfig, factor::Int)
    trace = path.trace
    if !isnothing(trace)
        return (times = trace.times, baseline = view(trace.variance_baseline, factor, :),
            continuous = view(trace.continuous_feedback, factor, :),
            jump = view(trace.jump_feedback, factor, :), brownian = view(trace.brownian_feedback, factor, :))
    end
    channel = config.fundamentals.factors[factor].variance
    baseline = Vector{Float64}(undef, size(path.factor_variances, 2))
    baseline[1] = path.factor_variances[factor, 1]
    for column in 2:length(baseline)
        # Each close uses the preceding tick's variance as its fixed interpolation anchor.
        baseline[column] = channel.omega + channel.beta * path.factor_variances[factor, column - 1]
    end
    return (times = simulation_timestamps(path), baseline = baseline,
        continuous = channel.alpha .* view(path.continuous_innovations, factor, :).^2,
        jump = channel.eta .* path.jump_variation,
        brownian = channel.zeta .* view(path.variance_brownian, factor, :).^2)
end

# Reduce display work by keeping each bin's endpoints and extrema; leave numerical data intact.
function sample_plot_series(times::AbstractVector, values::AbstractVector, max_points::Int)
    length(times) == length(values) || throw(DimensionMismatch("plot times and values must align"))
    max_points == 0 || max_points >= 4 || throw(ArgumentError("plot budget must be zero or at least four"))
    Base.require_one_based_indexing(times, values)
    n = length(values)
    (max_points == 0 || n <= max_points) && return (times, values)
    bins = div(max_points, 4)
    indices = Int[]
    sizehint!(indices, max_points)
    for bin in 1:bins
        first_point = fld((bin - 1) * n, bins) + 1
        last_point = fld(bin * n, bins)
        lowest, highest = first_point, first_point
        minimum_value, maximum_value = Inf, -Inf
        for point in first_point:last_point
            value = values[point]
            if isfinite(value)
                value < minimum_value && (lowest = point; minimum_value = value)
                value > maximum_value && (highest = point; maximum_value = value)
            end
            # Keep both edges of missing-data runs so a line never bridges an absent quote.
            if point > 1 && isfinite(value) != isfinite(values[point - 1])
                push!(indices, point - 1, point)
            end
        end
        append!(indices, (first_point, lowest, highest, last_point))
    end
    sort!(indices)
    unique!(indices)
    # Missing-data boundaries may exceed the budget; preserving gaps takes precedence.
    return (view(times, indices), view(values, indices))
end

# Diagnostic series share validity rules across regular exports and parameter sweeps.
function closing_spread_series(run, pair::PairSpec, index::Int; indicative::Bool = true)
    asset = first_asset(index)
    mids = indicative ? run.indicative_midpoints : valid_midpoint.(run.closing_quotes)
    return [valid_log_spread(mids[asset,column], mids[asset+1,column], pair.hedge_ratio) for column in axes(mids,2)]
end
function comparison_metrics(config::RunConfig, path::ReferencePath, run)
    price_errors = run.indicative_midpoints .- path.reference_prices
    executable_errors = valid_midpoint.(run.closing_quotes) .- path.reference_prices
    spread_errors = [closing_spread_series(run,pair,index) .- view(path.spreads,index,:) for (index,pair) in enumerate(config.pairs)]
    reference_deviations = [row .- sum(row)/length(row) for row in eachrow(path.spreads)]
    return (price_rmse = valid_rmse(price_errors), executable_price_rmse = valid_rmse(executable_errors),
        spread_rmse = valid_rmse(Iterators.flatten(spread_errors)), reference_spread_sd = valid_rmse(Iterators.flatten(reference_deviations)),
        price_by_asset = [valid_rmse(row) for row in eachrow(price_errors)],
        executable_by_asset = [valid_rmse(row) for row in eachrow(executable_errors)], spread_by_pair = valid_rmse.(spread_errors))
end

# Reconstruct reporting statistics from the complete fill ledger of initially flat accounts.
# Cash P&L excludes starting bankroll; reference marks include unrealized gains/losses and all fees.
function agent_performance_metrics(fills, accounts, reference_prices::AbstractMatrix; quantity_tick::Float64 = 1.0)
    all(price -> isfinite(price) && price > 0, reference_prices) || throw(ArgumentError("performance marks must be finite and positive"))
    n_assets, columns = size(reference_prices)
    columns > 0 || throw(ArgumentError("performance reporting needs public closes"))
    agents = [account for account in accounts if account.id !== :venue]
    ids = [account.id for account in agents]
    allunique(ids) || throw(ArgumentError("duplicate reporting accounts"))
    index = Dict(id => row for (row,id) in enumerate(ids))
    n = length(ids)
    held = zeros(Int, n, n_assets)
    inventory_sum = zeros(Float64, n, n_assets)
    cash, previous, mean_change, squared_changes, peak, drawdown, percent_drawdown = (zeros(n) for _ in 1:7)
    had_positive_peak = falses(n)
    trades = zeros(Int,n)
    cursor = 1
    for column in 1:columns
        time = column - 1
        while cursor <= length(fills) && fills[cursor].time == time
            record = fills[cursor]
            buyer, seller = index[record.buyer], index[record.seller]
            asset, quantity = record.asset, record.quantity
            ticks = canonical_ticks(quantity,quantity_tick)
            held[buyer,asset] += ticks
            held[seller,asset] -= ticks
            cash[buyer] = cash[buyer] - record.price * quantity - record.buyer_fee
            cash[seller] = cash[seller] + record.price * quantity - record.seller_fee
            trades[buyer] += 1
            trades[seller] += 1
            cursor += 1
        end
        for row in 1:n
            pnl = cash[row]
            for asset in 1:n_assets
                quantity = held[row,asset] * quantity_tick
                inventory_sum[row,asset] += quantity
                pnl += quantity * reference_prices[asset,column]
            end
            # Welford statistics use one net P&L change per close, including time-zero trading.
            change = pnl - previous[row]
            delta = change - mean_change[row]
            mean_change[row] += delta / column
            squared_changes[row] += delta * (change - mean_change[row])
            previous[row] = pnl
            peak[row] = max(peak[row],pnl)
            drawdown[row] = max(drawdown[row],peak[row] - pnl)
            if peak[row] > 0
                had_positive_peak[row] = true
                percent_drawdown[row] = max(percent_drawdown[row],100 * (peak[row] - pnl) / peak[row])
            end
        end
    end
    cursor == length(fills)+1 || throw(ArgumentError("fill ledger is not ordered within the reporting horizon"))
    final_inventory = held .* quantity_tick
    for (row,account) in enumerate(agents)
        final_inventory[row,:] == account.inventory || throw(ArgumentError("fill history does not reconstruct $(account.id)'s terminal inventory"))
    end
    # Unlimited/zero limits have no meaningful holdings-to-limit ratio.
    average_ratio = fill(NaN,n,n_assets)
    for (row,account) in enumerate(agents)
        if !isnothing(account.limit) && account.limit > 0
            average_ratio[row,:] = inventory_sum[row,:] ./ (columns * account.limit)
        end
    end
    sharpe = fill(NaN,n)
    for row in 1:n
        deviation = columns > 1 ? sqrt(max(0.0,squared_changes[row] / (columns-1))) : 0.0
        deviation > 0 && (sharpe[row] = mean_change[row] / deviation)
        !had_positive_peak[row] && drawdown[row] > 0 && (percent_drawdown[row] = NaN)
    end
    return (ids = ids, sharpe = sharpe, max_drawdown_percent = percent_drawdown,
        max_drawdown = drawdown, final_pnl = previous, final_inventory = final_inventory,
        average_inventory_ratio = average_ratio, trades = trades, observations = columns)
end

# Asset summaries use actual two-sided public BBOs; absent sides never borrow indicative prices.
function asset_performance_metrics(quotes::AbstractMatrix{Quote}, reference_prices::AbstractMatrix)
    size(quotes) == size(reference_prices) || throw(DimensionMismatch("quote/reference histories must align"))
    n_assets, columns = size(quotes)
    spread, squared_error = zeros(n_assets), zeros(n_assets)
    count, rmse_count = zeros(Int,n_assets), zeros(Int,n_assets)
    for asset in 1:n_assets, column in 1:columns
        quote_record, reference = quotes[asset,column], reference_prices[asset,column]
        midpoint = valid_midpoint(quote_record)
        isfinite(midpoint) || continue
        spread[asset] += quote_record.ask - quote_record.bid
        count[asset] += 1
        if isfinite(reference) && reference > 0
            squared_error[asset] += (midpoint - reference)^2
            rmse_count[asset] += 1
        end
    end
    return (average_spread = [count[i] > 0 ? spread[i]/count[i] : NaN for i in 1:n_assets],
        midpoint_rmse = [rmse_count[i] > 0 ? sqrt(squared_error[i]/rmse_count[i]) : NaN for i in 1:n_assets],
        valid_observations = count, rmse_observations = rmse_count, observations = columns)
end
