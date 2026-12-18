# Saved reference datasets contain exogenous diagnostics, not exchange or policy state.
struct ReferenceDataset
    path::ReferencePath
    schema::Int
end

# Runtime keeps only public-tick latent midpoints and exact compact event midpoint snapshots.
struct RuntimeReference
    prices::Matrix{Float64}
    events::Tuple{Vararg{MarketEvent}}
    event_midpoints::Tuple{Vararg{Tuple{Vararg{Float64}}}}
    provenance::DGPProvenance
end
simulation_timestamps(reference::RuntimeReference) = 0:size(reference.prices, 2)-1
function runtime_reference(path::ReferencePath)
    event_midpoints = Tuple(Tuple(exp.(record.asset_logs_after)) for record in path.event_records)
    all(midpoints -> all(price -> isfinite(price) && price > 0, midpoints), event_midpoints) ||
        throw(ArgumentError("exact event midpoints must be finite and positive"))
    return RuntimeReference(path.reference_prices, Tuple(path.events),
        event_midpoints, path.provenance)
end

# Serialize exact resolved process identity; units and policy/reporting options do not set compatibility.
function reference_cache_key(config::RunConfig; retain_trace::Bool = false, events = nothing, retention_marks = nothing)
    io = IOBuffer()
    serialize(io, (dgp_identity(config), retain_trace, events, retention_marks))
    return bytes2hex(sha256(take!(io)))
end

# A requested dataset is either compatible or regenerated; dimensions alone never certify reuse.
function prepare_reference_data(config::RunConfig; directory::AbstractString = joinpath(dirname(dirname(@__DIR__)), "reference_data"),
                                reuse::Bool = true, retain_trace::Bool = false, events = nothing, retention_marks = nothing)
    mkpath(directory)
    key = reference_cache_key(config; retain_trace, events, retention_marks)
    file = joinpath(directory, "dgp-" * key * ".bin")
    if reuse && isfile(file)
        try
            dataset = deserialize(file)
            dataset isa ReferenceDataset && dataset.schema == 2 || throw(ArgumentError("dataset schema mismatch"))
            validate_reference_path(dataset.path, config)
            # A matching process and filename do not certify the requested realized controls or trace mode.
            path = dataset.path
            provenance = path.provenance
            provenance.root_seed == path.primitive_seed == rand(Xoshiro(config.seed), UInt64) ||
                throw(ArgumentError("cached primitive root does not match this request"))
            isempty(provenance.controlled) && provenance.forced_events == !isnothing(events) &&
                provenance.forced_retention == !isnothing(retention_marks) ||
                throw(ArgumentError("cached controlled-input provenance does not match this request"))
            (isnothing(events) || path.events == events) &&
                (isnothing(retention_marks) || path.retention_marks == retention_marks) ||
                throw(ArgumentError("cached realized controls do not match this request"))
            !isnothing(path.trace) == retain_trace || throw(ArgumentError("cached trace mode does not match this request"))
            return (dataset = dataset, reused = true, file = file)
        catch error
            @warn "Regenerating incompatible reference cache" file exception = error
        end
    end
    # Fine drivers have local ownership and disappear once the compact/public path has been built.
    drivers = draw_primitives(Xoshiro(config.seed), config; events, retention_marks)
    path = reference_path(config, drivers; retain_trace)
    dataset = ReferenceDataset(path, 2)
    serialize(file, dataset)
    metadata = Dict("schema" => 2, "model" => "project_garch_ito", "julia_version" => string(VERSION),
        "root_seed" => string(path.primitive_seed), "requested_seed" => config.seed,
        "periods" => config.periods, "max_substep" => config.fundamentals.max_substep,
        "regular_substep_ticks" => 1 / subdivisions_per_tick(config.fundamentals.max_substep),
        "factor_ids" => [factor.id for factor in config.fundamentals.factors],
        "pair_ids" => [pair.id for pair in config.pairs],
        "asset_ids" => ["$(pair.id)/asset/$leg" for pair in config.pairs for leg in 1:2],
        "forced_events" => !isnothing(events), "forced_retention" => !isnothing(retention_marks),
        "parameter_horizon_ticks" => config.time.parameter_horizon_ticks,
        "reporting_horizon_ticks" => config.time.reporting_horizon_ticks)
    metadata["resolved_dgp"] = provenance_table(path.provenance.identity)
    isnothing(config.time.tick_duration_seconds) || (metadata["tick_duration_seconds"] = config.time.tick_duration_seconds)
    open(replace(file, ".bin" => ".toml"), "w") do io
        TOML.print(io, metadata; sorted = true)
    end
    return (dataset = dataset, reused = false, file = file)
end

# Deliberate experiments label their altered drivers instead of presenting them as fresh sampling.
function controlled_primitives(draws::PrimitivePaths, reason::AbstractString)
    isempty(reason) && throw(ArgumentError("controlled drivers need a description"))
    old = draws.provenance
    provenance = DGPProvenance(old.identity, old.root_seed, old.forced_events, old.forced_retention, String(reason), old.input_units)
    return PrimitivePaths(draws.seed, draws.mesh, draws.events, draws.retention_marks,
        draws.factor_return_increments, draws.factor_variance_increments, draws.residual_increments, provenance)
end
# Experiment outputs retain the actual reference process and controlled-input provenance independently of flow.
function write_reference_metadata(directory::AbstractString, path::ReferencePath)
    provenance = path.provenance
    record = (resolved_dgp = provenance.identity, root_seed = string(provenance.root_seed),
        forced_events = provenance.forced_events, forced_retention = provenance.forced_retention,
        controlled = provenance.controlled, input_units = provenance.input_units)
    mkpath(directory)
    open(joinpath(directory,"reference_provenance.toml"),"w") do io
        TOML.print(io,provenance_table(record);sorted=true)
    end
    return nothing
end
