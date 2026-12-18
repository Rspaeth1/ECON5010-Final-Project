# One shared compound-Poisson event keeps its independent sign and magnitude marks.
struct MarketEvent
    id::Int
    time::Float64  # Continuous time in public tick units
    sign::Int
    magnitude::Int  # Plain Poisson magnitude, including zero
    mark::Float64  # Signed market log-price jump
end

# Prepared primitive drivers are researcher inputs, never runtime agent information.
struct PrimitivePaths
    seed::UInt64
    mesh::Vector{Float64}
    events::Vector{MarketEvent}
    retention_marks::Matrix{Bool}  # Pair by event
    factor_return_increments::Matrix{Float64}  # Brownian increments by factor and interval
    factor_variance_increments::Matrix{Float64}
    residual_increments::Matrix{Float64}  # Independent Brownian increments by asset and interval
    provenance::DGPProvenance
end

# FNV-1a over UTF-8 stream names gives stable seeds without session-dependent hashing.
function named_seed(seed::UInt64, name::AbstractString)
    value = UInt64(0xcbf29ce484222325) ⊻ seed
    for byte in codeunits(name)
        value = (value ⊻ UInt64(byte)) * UInt64(0x100000001b3)
    end
    return value
end

# Count arrivals of a unit-rate Poisson process over its mean-length interval.
function poisson_magnitude(rng::AbstractRNG, mean::Float64)
    mean == 0 && return 0
    count = 0
    arrival = randexp(rng)
    while arrival <= mean
        count += 1
        arrival += randexp(rng)
    end
    return count
end

# Draw event times once and retain every independent signed mark, including zero marks.
function draw_market_events(seed::UInt64, config::RunConfig)
    spec = config.fundamentals
    events = MarketEvent[]
    iszero(spec.jump_rate) && return events
    arrivals = Xoshiro(named_seed(seed, "market/arrivals"))
    marks = Xoshiro(named_seed(seed, "market/marks"))
    time = randexp(arrivals) / spec.jump_rate
    while time <= config.periods
        sign = rand(marks) < spec.jump_up_probability ? 1 : -1
        magnitude = poisson_magnitude(marks, spec.jump_magnitude_mean)
        push!(events, MarketEvent(length(events) + 1, time, sign, magnitude, spec.jump_scale * sign * magnitude))
        time += randexp(arrivals) / spec.jump_rate
    end
    return events
end

# Public boundaries cap intervals at one tick even when a larger maximum is requested.
function subdivisions_per_tick(max_substep::Float64)
    inverse = 1 / max_substep
    isfinite(inverse) && inverse < Float64(typemax(Int)) ||
        throw(ArgumentError("max_substep is too small for an integer-indexed mesh"))
    return max(1, ceil(Int, inverse))
end

# Only fixed subdivisions, public boundaries and common events determine the shared mesh.
function reference_mesh(config::RunConfig, events::Vector{MarketEvent})
    subdivisions = subdivisions_per_tick(config.fundamentals.max_substep)
    mesh = [Float64(tick) + part / subdivisions for tick in 0:config.periods-1 for part in 0:subdivisions-1]
    push!(mesh, Float64(config.periods))
    append!(mesh, (event.time for event in events))
    sort!(mesh)
    unique!(mesh)
    return mesh
end

# Each named Brownian stream uses the exact lengths of the common jump-free intervals.
function brownian_increments(seed::UInt64, names, mesh::Vector{Float64})
    increments = Matrix{Float64}(undef, length(names), length(mesh) - 1)
    for (index, name) in enumerate(names)
        rng = Xoshiro(named_seed(seed, name))
        for interval in axes(increments, 2)
            increments[index, interval] = sqrt(mesh[interval + 1] - mesh[interval]) * randn(rng)
        end
    end
    return increments
end

# Validate event metadata before constructing the mesh or consuming an event.
function validate_events(events::Vector{MarketEvent}, config::RunConfig)
    allunique(event.id for event in events) || throw(ArgumentError("event IDs must be unique"))
    issorted(events; by = event -> (event.time, event.id)) ||
        throw(ArgumentError("events must be ordered by time and then ID"))
    for event in events
        event.id > 0 && isfinite(event.time) && 0 < event.time <= config.periods ||
            throw(ArgumentError("event times must lie in (0, periods] and IDs must be positive"))
        event.sign in (-1, 1) && event.magnitude >= 0 && isfinite(event.mark) ||
            throw(ArgumentError("invalid market event marks"))
        event.mark == config.fundamentals.jump_scale * event.sign * event.magnitude ||
            throw(ArgumentError("event mark must equal jump_scale * sign * magnitude"))
    end
    return
end

# Produce isolated named streams, with forced events and retention available for mechanism tests.
function draw_primitives(rng::AbstractRNG, config::RunConfig; events = nothing, retention_marks = nothing)
    validate(config)
    seed = rand(rng, UInt64)
    schedule = isnothing(events) ? draw_market_events(seed, config) : events
    validate_events(schedule, config)
    mesh = reference_mesh(config, schedule)
    n_pairs, n_assets = length(config.pairs), 2 * length(config.pairs)
    columns = length(simulation_timestamps(config))
    retained = Matrix{Bool}(undef, n_pairs, length(schedule))
    for (pair_index, pair) in enumerate(config.pairs)
        retention_rng = Xoshiro(named_seed(seed, "pair/$(pair.id)/retention"))
        for event in eachindex(schedule)
            retained[pair_index, event] = rand(retention_rng) < pair.retention_probability
        end
    end
    if !isnothing(retention_marks)
        size(retention_marks) == size(retained) || throw(ArgumentError("retention marks must be pair by event"))
        retained .= retention_marks
    end
    factor_names = ["factor/$(factor.id)" for factor in config.fundamentals.factors]
    residual_names = ["pair/$(pair.id)/asset/$leg/residual" for pair in config.pairs for leg in 1:2]
    return PrimitivePaths(seed, mesh, copy(schedule), retained,
        brownian_increments(seed, factor_names .* "/return", mesh),
        brownian_increments(seed, factor_names .* "/variance", mesh),
        brownian_increments(seed, residual_names, mesh),
        dgp_provenance(config, seed; events = !isnothing(events), retention = !isnothing(retention_marks)))
end

# Reject incompatible dimensions and malformed meshes before running the coupled recursion.
function validate_draws(draws::PrimitivePaths, config::RunConfig)
    draws.provenance.identity == dgp_identity(config) || throw(ArgumentError("primitive process/row identity mismatch"))
    validate_events(draws.events, config)
    mesh = draws.mesh
    !isempty(mesh) && first(mesh) == 0 && last(mesh) == config.periods || throw(ArgumentError("invalid mesh endpoints"))
    for index in 2:length(mesh)
        interval = mesh[index] - mesh[index - 1]
        isfinite(interval) && 0 < interval <= config.fundamentals.max_substep + 16eps(Float64(config.periods)) ||
            throw(ArgumentError("mesh intervals must increase within max_substep"))
    end
    for time in Iterators.flatten((simulation_timestamps(config), (event.time for event in draws.events)))
        index = searchsortedfirst(mesh, time)
        index <= length(mesh) && mesh[index] == time ||
            throw(ArgumentError("mesh must contain every public tick and market event"))
    end
    factors, pairs = length(config.fundamentals.factors), length(config.pairs)
    intervals, columns = length(mesh) - 1, config.periods + 1
    shapes = ((:retention_marks, (pairs, length(draws.events))),
        (:factor_return_increments, (factors, intervals)), (:factor_variance_increments, (factors, intervals)),
        (:residual_increments, (2 * pairs, intervals)))
    for (name, shape) in shapes
        values = getfield(draws, name)
        size(values) == shape || throw(ArgumentError("$name must have dimensions $shape"))
        all(isfinite, values) || throw(ArgumentError("$name must contain finite values"))
    end
    return
end

# Couple nested meshes by summing fine increments, preserving the same Brownian path and events.
function coarsen_primitives(fine::PrimitivePaths, coarse_config::RunConfig)
    validate(coarse_config)
    merge(fine.provenance.identity, (max_substep = 0.0,)) == dgp_identity(coarse_config; resolution = false) ||
        throw(ArgumentError("coarsening requires the same process and named row identities"))
    mesh = reference_mesh(coarse_config, fine.events)
    positions = searchsortedfirst.(Ref(fine.mesh), mesh)
    all(index -> positions[index] <= length(fine.mesh) && fine.mesh[positions[index]] == mesh[index], eachindex(mesh)) ||
        throw(ArgumentError("coarse mesh must be a subset of the supplied fine mesh"))
    # Sum existing Brownian increments instead of redrawing endpoints on the coarse mesh.
    function aggregate(increments)
        result = zeros(size(increments, 1), length(mesh) - 1)
        for interval in axes(result, 2), index in positions[interval]:positions[interval + 1]-1
            result[:, interval] .+= view(increments, :, index)
        end
        return result
    end
    provenance = dgp_provenance(coarse_config, fine.seed; events = fine.provenance.forced_events,
        retention = fine.provenance.forced_retention, controlled = fine.provenance.controlled)
    return PrimitivePaths(fine.seed, mesh, copy(fine.events), copy(fine.retention_marks),
        aggregate(fine.factor_return_increments), aggregate(fine.factor_variance_increments),
        aggregate(fine.residual_increments), provenance)
end
