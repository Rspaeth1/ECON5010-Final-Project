# Hold the closing bid and ask reported for each asset at a timestamp.
struct PublicObservation
    time::Int  # Timestamp of the closing report
    quotes::Vector{Quote}  # In asset order, with dealer indications allowed for empty sides
end

# Collect the public close and the records needed to check what happened in the market.
struct SimulationResult
    observations::Vector{PublicObservation}  # Public closing reports by timestamp
    closing_quotes::Matrix{Quote}  # Same reported quotes indexed by asset and timestamp
    dealer_inventory::Matrix{Float64}  # Each specialist's closing holding in asset units
    venue_cash::Vector{Float64}  # Cumulative fees collected through each close
    fills::Vector{Fill}  # Private ledger in execution order
    accounts::Vector{AccountSnapshot}  # Terminal balances including the venue
    latency_schedule::Vector{Vector{LatencyTurn}}  # Agent turns grouped by their per-asset rank
end

# Use the same timestamp axis as the model for the simulated closing quotes.
simulation_timestamps(run::SimulationResult) = 0:size(run.closing_quotes, 2)-1

# Compare the realized integral over (n,n+1] with the forecast formed at n on that same interval.
function aligned_tick_integrated_variance(path::ReferencePath, factor::Int)
    columns = size(path.factor_integrated_variance, 2)
    return (ending_times = 1:columns-1,
        numerical = view(path.factor_integrated_variance, factor, 2:columns),
        conditional = view(path.factor_conditional_iv, factor, 1:columns-1))
end

# Use the live prices where available and the dealer's indication to report an empty side.
function reporting_bid_ask(book::OrderBook, indication::Quote)
    executable = best_bid_ask(book)
    return Quote(isnan(executable.bid) ? indication.bid : executable.bid,
        isnan(executable.ask) ? indication.ask : executable.ask)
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

