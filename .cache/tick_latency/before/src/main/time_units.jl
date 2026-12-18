# Validate numeric unit inputs before Float64 conversion can hide overflow, underflow, or booleans.
function checked_unit_number(value, name; positive::Bool = false, nonnegative::Bool = false)
    value isa Real && !(value isa Bool) && isfinite(value) ||
        throw(ArgumentError("$name must be a finite real number, excluding Bool"))
    result = Float64(value)
    isfinite(result) && (iszero(value) || !iszero(result)) ||
        throw(ArgumentError("$name is not representable as a nonzero finite Float64"))
    positive && !(result > 0) && throw(ArgumentError("$name must be strictly positive"))
    nonnegative && result < 0 && throw(ArgumentError("$name must be nonnegative"))
    return result
end

# Rescale without losing representable results to an overflowing or underflowing intermediate ratio.
function checked_unit_scale(value, numerator::Float64, denominator::Float64, name)
    number = checked_unit_number(value, name)
    # An exact zero needs no arithmetic, even if the ratio of valid horizons overflows.
    (iszero(number) || numerator == denominator) && return number
    ratio = numerator / denominator
    result = if numerator == 1.0
        number / denominator
    elseif denominator == 1.0
        number * numerator
    else
        number * ratio
    end
    # Subnormal ratios lose significant digits before multiplication can restore a normal result.
    if numerator != 1.0 && denominator != 1.0 &&
        (!isfinite(ratio) || ratio < floatmin(Float64) || !isfinite(result) || iszero(result))
        fraction, exponent = frexp(number)
        top, top_exponent = frexp(numerator)
        bottom, bottom_exponent = frexp(denominator)
        result = ldexp(fraction * top / bottom, exponent + top_exponent - bottom_exponent)
    end
    isfinite(result) && (iszero(number) || !iszero(result)) ||
        throw(ArgumentError("$name conversion overflows or underflows Float64"))
    return result
end

# Researcher unit metadata never changes the public-tick clock or low-level constructor units.
struct TimeScaleSpec
    tick_duration_seconds::Union{Nothing,Float64}  # Nothing leaves the physical tick interpretation unspecified.
    parameter_horizon_ticks::Float64  # Horizon used by dimensional source coefficients before loading
    reporting_horizon_ticks::Float64  # Independent horizon for derived rate displays and exports

    function TimeScaleSpec(tick_duration_seconds = nothing, parameter_horizon_ticks = 1.0,
                           reporting_horizon_ticks = parameter_horizon_ticks)
        parameter = checked_unit_number(parameter_horizon_ticks, "time.parameter_horizon_ticks"; positive = true)
        reporting = checked_unit_number(reporting_horizon_ticks, "time.reporting_horizon_ticks"; positive = true)
        seconds = isnothing(tick_duration_seconds) ? nothing :
            checked_unit_number(tick_duration_seconds, "time.tick_duration_seconds"; positive = true)
        if !isnothing(seconds)
            checked_unit_scale(parameter, seconds, 1.0, "parameter horizon duration in seconds")
            checked_unit_scale(reporting, seconds, 1.0, "reporting horizon duration in seconds")
        end
        return new(seconds, parameter, reporting)
    end
end

# Reject misspelled unit keys; omitted reporting units inherit the effective source horizon.
function load_time_scale(settings::AbstractDict)
    table = get(settings, "time", Dict{String,Any}())
    table isa AbstractDict || throw(ArgumentError("time must be a TOML table"))
    allowed = ("tick_duration_seconds", "parameter_horizon_ticks", "reporting_horizon_ticks")
    unknown = setdiff(collect(keys(table)), allowed)
    isempty(unknown) || throw(ArgumentError("unknown time setting(s): $(join(unknown, ", "))"))
    seconds = haskey(table, "tick_duration_seconds") ?
        checked_unit_number(table["tick_duration_seconds"], "time.tick_duration_seconds"; positive = true) : nothing
    parameter = get(table, "parameter_horizon_ticks", 1.0)
    return TimeScaleSpec(seconds, parameter, get(table, "reporting_horizon_ticks", parameter))
end

# One mapping drives loading, source rebasing, resolved serialization, migration, and unit metadata.
const DGP_HORIZON_FIELDS = (
    (scope = :market, field = "log_growth", kind = :linear, domain = :signed, runtime = (:log_growth,), units = "log-return per horizon"),
    (scope = :market, field = "jump_rate", kind = :linear, domain = :nonnegative, runtime = (:jump_rate,), units = "events per horizon"),
    (scope = :factor, field = "drift", kind = :linear, domain = :signed, runtime = (:drift,), units = "log-return per horizon"),
    (scope = :factor, field = "omega", kind = :linear, domain = :positive, runtime = (:variance, :omega), units = "log variance per horizon"),
    (scope = :factor, field = "zeta", kind = :linear, domain = :nonnegative, runtime = (:variance, :zeta), units = "log variance per horizon"),
    (scope = :factor, field = "initial_variance", kind = :linear, domain = :positive, runtime = (:variance, :initial_variance), units = "log variance per horizon"),
    (scope = :pair, field = "correction_1", kind = :linear, domain = :nonnegative, runtime = (:correction_1,), units = "inverse horizon"),
    (scope = :pair, field = "correction_2", kind = :linear, domain = :nonnegative, runtime = (:correction_2,), units = "inverse horizon"),
    (scope = :pair, field = "residual_sigma_1", kind = :diffusion, domain = :nonnegative, runtime = (:residual_sigma_1,), units = "log-return per sqrt(horizon)"),
    (scope = :pair, field = "residual_sigma_2", kind = :diffusion, domain = :nonnegative, runtime = (:residual_sigma_2,), units = "log-return per sqrt(horizon)"),
)

# Copy nested dictionaries into editable value slots while preserving all unrelated settings.
function source_settings_copy(value)
    if value isa AbstractDict
        return Dict{keytype(value),Any}(key => source_settings_copy(item) for (key, item) in value)
    elseif value isa AbstractArray
        return map(source_settings_copy, value)
    end
    return deepcopy(value)
end

# Walk the mapped source fields; omitted initial variance remains absent unless explicitly requested.
function map_dgp_fields!(transform, settings::AbstractDict; include_missing::Bool = false)
    for entry in DGP_HORIZON_FIELDS
        tables, prefix = if entry.scope === :market
            ((settings["fundamentals"],), "fundamentals")
        elseif entry.scope === :factor
            (settings["fundamentals"]["factors"], "fundamentals.factors")
        else
            (settings["pairs"], "pairs")
        end
        for (index, table) in enumerate(tables)
            haskey(table, entry.field) || include_missing || continue
            name = entry.scope === :market ? "$prefix.$(entry.field)" : "$prefix.$index.$(entry.field)"
            table[entry.field] = transform(table, entry, index, name)
        end
    end
    return settings
end

# Re-express dimensional source numbers without mutating the caller or changing runtime meaning.
function rebase_settings(settings::AbstractDict, new_parameter_horizon_ticks::Real)
    old = load_time_scale(settings)
    new_horizon = checked_unit_number(new_parameter_horizon_ticks, "new parameter horizon"; positive = true)
    result = source_settings_copy(settings)
    map_dgp_fields!(result) do table, entry, index, name
        number = checked_unit_number(table[entry.field], name;
            positive = entry.domain === :positive, nonnegative = entry.domain === :nonnegative)
        old_horizon = old.parameter_horizon_ticks
        if entry.kind === :linear
            checked_unit_scale(number, new_horizon, old_horizon, name)
        elseif new_horizon == 1.0
            checked_unit_scale(number, 1.0, sqrt(old_horizon), name)
        elseif old_horizon == 1.0
            checked_unit_scale(number, sqrt(new_horizon), 1.0, name)
        else
            ratio = new_horizon / old_horizon
            isfinite(ratio) && ratio >= floatmin(Float64) ? checked_unit_scale(number, sqrt(ratio), 1.0, name) :
                checked_unit_scale(number, sqrt(new_horizon), sqrt(old_horizon), name)
        end
    end
    table = Dict{String,Any}("parameter_horizon_ticks" => new_horizon,
        "reporting_horizon_ticks" => old.reporting_horizon_ticks)
    isnothing(old.tick_duration_seconds) || (table["tick_duration_seconds"] = old.tick_duration_seconds)
    result["time"] = table
    load_time_scale(result)  # Validate the new horizon's physical duration before returning source settings.
    return result
end

# Check physical metadata against the actual regular mesh, without using seconds in integration.
function physical_time_values(time::TimeScaleSpec, periods::Int, regular_substep::Float64)
    seconds = time.tick_duration_seconds
    isnothing(seconds) && return nothing
    return (tick_duration_seconds = seconds,
        elapsed_seconds = checked_unit_scale(periods, seconds, 1.0, "elapsed duration in seconds"),
        parameter_horizon_seconds = checked_unit_scale(time.parameter_horizon_ticks, seconds, 1.0, "parameter horizon duration in seconds"),
        reporting_horizon_seconds = checked_unit_scale(time.reporting_horizon_ticks, seconds, 1.0, "reporting horizon duration in seconds"),
        regular_substep_seconds = checked_unit_scale(regular_substep, seconds, 1.0, "regular substep duration in seconds"))
end
