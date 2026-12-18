# Provenance compares the resolved numerical process, independently of policies, fees and display units.
function dgp_identity(config::RunConfig; resolution::Bool = true)
    spec = config.fundamentals
    factors = Tuple((id = f.id, weight = f.weight, drift = f.drift,
        variance = NamedTuple{fieldnames(VarianceChannel)}(Tuple(getfield(f.variance, key) for key in fieldnames(VarianceChannel)))) for f in spec.factors)
    pairs = Tuple(NamedTuple{fieldnames(PairSpec)}(Tuple(getfield(p, key) for key in fieldnames(PairSpec))) for p in config.pairs)
    return (model = "project_garch_ito", schema = 2, periods = config.periods, requested_seed = config.seed,
        max_substep = resolution ? spec.max_substep : 0.0, initial_price = spec.initial_price,
        log_growth = spec.log_growth, jump_rate = spec.jump_rate, jump_up_probability = spec.jump_up_probability,
        jump_magnitude_mean = spec.jump_magnitude_mean, jump_scale = spec.jump_scale, factors = factors, pairs = pairs)
end
struct DGPProvenance
    identity::NamedTuple
    root_seed::UInt64
    forced_events::Bool
    forced_retention::Bool
    controlled::String
    input_units::NamedTuple
end
function dgp_provenance(config::RunConfig, seed::UInt64; events::Bool = false, retention::Bool = false, controlled::String = "")
    units = (parameter_horizon_ticks = config.time.parameter_horizon_ticks,
        reporting_horizon_ticks = config.time.reporting_horizon_ticks, tick_duration_seconds = config.time.tick_duration_seconds)
    return DGPProvenance(dgp_identity(config), seed, events, retention, controlled, units)
end
# Convert immutable provenance records into readable TOML while retaining exact resolved coefficients.
function provenance_table(value)
    value isa Symbol && return string(value)
    if value isa NamedTuple || value isa AbstractDict
        return Dict(string(key) => provenance_table(item) for (key,item) in pairs(value) if !isnothing(item))
    elseif value isa Tuple || value isa AbstractArray
        return [provenance_table(item) for item in value]
    end
    return value
end
