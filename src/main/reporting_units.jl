# Reporting rates are derived views; the simulator's stored rates remain per public tick.
reporting_rate(value::Real, config::RunConfig) =
    checked_unit_scale(value, config.time.reporting_horizon_ticks, 1.0, "reported variance rate")
reporting_rate(values::AbstractArray, config::RunConfig) = reporting_rate.(values, Ref(config))

# Scale a diffusion standard deviation without forming a potentially overflowing variance first.
reporting_stddev(value::Real, config::RunConfig) =
    checked_unit_scale(value, sqrt(config.time.reporting_horizon_ticks), 1.0, "reported diffusion standard deviation")
reporting_stddev(values::AbstractArray, config::RunConfig) = reporting_stddev.(values, Ref(config))

# Keep arbitrary numeric horizons visible, including when a physical tick length was not supplied.
function unit_number_label(number::Float64)
    return isinteger(number) && abs(number) < 1e15 ? string(Int64(number)) : string(number)
end

# Physical labels describe elapsed duration and impose no calendar or trading-day convention.
function reporting_horizon_label(config::RunConfig)
    ticks = config.time.reporting_horizon_ticks
    label = unit_number_label(ticks) * (ticks == 1 ? " tick" : " ticks")
    seconds = config.time.tick_duration_seconds
    isnothing(seconds) && return label
    duration = checked_unit_scale(ticks, seconds, 1.0, "reporting horizon duration in seconds")
    for (size, name) in ((86400.0, "day"), (3600.0, "hour"), (60.0, "minute"), (1.0, "second"))
        if duration >= size || size == 1.0
            count = duration / size
            return label * " (" * unit_number_label(count) * " " * name * (count == 1 ? "" : "s") * ")"
        end
    end
end

# Save source provenance separately from a reloadable per-tick resolved configuration.
function time_metadata(config::RunConfig)
    regular_step = 1 / subdivisions_per_tick(config.fundamentals.max_substep)
    metadata = Dict{String,Any}(
        "parameter_horizon_ticks" => config.time.parameter_horizon_ticks,
        "reporting_horizon_ticks" => config.time.reporting_horizon_ticks,
        "resolved_parameter_horizon_ticks" => 1.0,
        "elapsed_ticks" => config.periods,
        "requested_max_substep_ticks" => config.fundamentals.max_substep,
        "regular_substep_ticks" => regular_step,
        "reporting_horizon_label" => reporting_horizon_label(config),
        "physical_tick_specified" => !isnothing(config.time.tick_duration_seconds),
        "convention" => "Per-tick anchored GARCH-Ito recursion; alpha, beta and eta unchanged. Horizon-scaled instantaneous rates are not integrated-variance forecasts.",
        "fields" => [Dict("scope" => string(entry.scope), "field" => entry.field,
            "source_units" => entry.units, "normalization" => entry.kind === :linear ? "divide by parameter_horizon_ticks" : "divide by sqrt(parameter_horizon_ticks)")
            for entry in DGP_HORIZON_FIELDS])
    physical = physical_time_values(config.time, config.periods, regular_step)
    if !isnothing(physical)
        for (name, value) in pairs(physical)
            metadata[string(name)] = value
        end
    end
    return metadata
end

# Use actual normalized coefficients, including inferred v0, rather than normalizing twice on replay.
function resolved_settings(config::RunConfig, source::AbstractDict)
    settings = source_settings_copy(source)
    pop!(settings, "dp_nodes_file", nothing)  # The effective model tables are embedded below.
    map_dgp_fields!(settings; include_missing = true) do table, entry, index, name
        value = entry.scope === :market ? config.fundamentals :
            entry.scope === :factor ? config.fundamentals.factors[index] : config.pairs[index]
        for field in entry.runtime
            value = getproperty(value, field)
        end
        value
    end
    settings["time"] = Dict{String,Any}("parameter_horizon_ticks" => 1.0,
        "reporting_horizon_ticks" => config.time.reporting_horizon_ticks)
    isnothing(config.time.tick_duration_seconds) ||
        (settings["time"]["tick_duration_seconds"] = config.time.tick_duration_seconds)
    # Persist effective policy defaults as well as source values, so replay is fully specified.
    model_table(model)=Dict(string(field)=>(isnothing(getfield(model,field)) ? "run_seed" :
        getfield(model,field) isa Symbol ? string(getfield(model,field)) : getfield(model,field))
        for field in fieldnames(DealerModelSpec) if field!==:policy)
    dealer=settings["dealer"]
    dealer["horizon"]=config.dealer_horizon
    dealer["policy"]=string(config.dealers[1].model.policy)
    dealer["model"]=model_table(config.dealers[1].model)
    settings["dealer_overrides"]=[Dict("asset"=>asset,"gamma"=>spec.gamma,"sigma"=>spec.sigma,"k"=>spec.k,
        "limit"=>spec.limit,"quote_quantity"=>spec.quote_quantity,"policy"=>string(spec.model.policy),
        "model"=>model_table(spec.model)) for (asset,spec) in enumerate(config.dealers)]
    settings["flow"]["informed_lookahead"]=config.flow.informed_lookahead
    settings["flow"]["informed_hold_ticks"]=config.flow.informed_hold_ticks
    settings["flow"]["liquidity_buy_probability"]=config.flow.liquidity_buy_probability
    pop!(settings["flow"],"liquidity_tolerance_mean",nothing)
    settings["flow"]["price_tolerance_rate"]=inv(config.flow.liquidity_tolerance_mean)
    settings["flow"]["observation_std"]=config.flow.observation_std
    settings["flow"]["valuation_model"]=string(config.flow.valuation_model)
    settings["arbitrageur"]=Dict(string(field)=>getfield(config.arbitrageur,field) for field in fieldnames(ArbitrageurSpec))
    return settings
end

# Both the ordinary exporter and sensitivity runner share this plot-free serialization path.
function write_configuration_metadata(outdir, source::AbstractDict, config::RunConfig)
    mkpath(outdir)
    for (filename, settings) in (("resolved_config.toml", resolved_settings(config, source)),
                                 ("unit_metadata.toml", time_metadata(config)))
        open(joinpath(outdir, filename), "w") do io
            TOML.print(io, settings; sorted = true)
        end
    end
    return nothing
end
