# Runtime flow is compact and has a separate generating-law identity from the reference process.
struct TradingInputs
    arrivals::Matrix{Float64}
    directions::Matrix{Bool}
    sizes::Matrix{Float64}
    concessions::Matrix{Float64}  # Independent exponential log-price tolerance, revealed only at its tick.
    latency_seed::UInt64
    root_seed::UInt64
    identity::NamedTuple
    controlled::String
end
function flow_identity(config::RunConfig)
    flow = config.flow
    return (periods = config.periods, assets = Tuple("$(pair.id)/asset/$leg" for pair in config.pairs for leg in 1:2),
        quantity_tick = config.quantity_tick, probability = flow.liquidity_probability, min_size = flow.liquidity_min_size,
        max_size = flow.liquidity_max_size, distribution = flow.liquidity_volume_distribution, weights = Tuple(flow.liquidity_volume_weights),
        buy_probability=flow.liquidity_buy_probability,tolerance_mean=flow.liquidity_tolerance_mean)
end

# An older controlled-input constructor reproduces the new independent concession stream from its recorded law/root.
function TradingInputs(arrivals,directions,sizes,latency_seed,root_seed,identity,controlled)
    hasproperty(identity,:tolerance_mean) || throw(ArgumentError("legacy flow metadata lacks the concession law; redraw trading inputs"))
    concessions=zeros(size(sizes))
    for (asset,name) in enumerate(identity.assets)
        rng=Xoshiro(named_seed(root_seed,"pair/"*name*"/residual/liquidity/concession"))
        concessions[asset,:]=randexp(rng,size(sizes,2)).*identity.tolerance_mean
    end
    return TradingInputs(arrivals,directions,sizes,concessions,latency_seed,root_seed,identity,controlled)
end

# This sampler belongs to run preparation, not DGP mathematics or an executable policy.
function weighted_liquidity_index(weights, draw::Float64)
    threshold, cumulative = draw * sum(weights), 0.0
    for index in eachindex(weights)
        cumulative += weights[index]
        threshold < cumulative && return index
    end
    return findlast(>(0.0), weights)::Int
end
function draw_trading_inputs(config::RunConfig; seed::UInt64 = rand(Xoshiro(config.seed), UInt64))
    validate(config)
    n, columns = 2 * length(config.pairs), config.periods + 1
    arrivals, directions, sizes = zeros(n, columns), falses(n, columns), zeros(n, columns)
    quantities = liquidity_size_ticks(config.flow, config.quantity_tick)
    for (asset, name) in enumerate("pair/$(pair.id)/asset/$leg/residual" for pair in config.pairs for leg in 1:2)
        arrivals[asset, :] = rand(Xoshiro(named_seed(seed, name * "/liquidity/arrival")), columns)
        direction_rng=Xoshiro(named_seed(seed,name*"/liquidity/direction"))
        directions[asset,:]=config.flow.liquidity_buy_probability==0.5 ? rand(direction_rng,Bool,columns) :
            rand(direction_rng,columns).<config.flow.liquidity_buy_probability
        rng = Xoshiro(named_seed(seed, name * "/liquidity/size"))
        sampled = config.flow.liquidity_volume_distribution === :uniform ? rand(rng, quantities, 1, columns) :
            [quantities[weighted_liquidity_index(config.flow.liquidity_volume_weights, rand(rng))] for asset in 1:1, time in 1:columns]
        sizes[asset, :] = vec(sampled) .* config.quantity_tick
    end
    return TradingInputs(arrivals, Matrix(directions), sizes, named_seed(seed, "agents/latency"), seed, flow_identity(config), "")
end
function validate_trading_inputs(flow::TradingInputs, config::RunConfig)
    flow.identity == flow_identity(config) || throw(ArgumentError("trading inputs do not match their generating law/asset identities"))
    shape = (2 * length(config.pairs), config.periods + 1)
    size(flow.arrivals) == size(flow.directions) == size(flow.sizes) == size(flow.concessions) == shape || throw(ArgumentError("flow dimensions disagree"))
    all(x -> isfinite(x) && x>=0,flow.concessions) || throw(ArgumentError("invalid log-price concessions"))
    all(x -> isfinite(x) && 0 <= x <= 1, flow.arrivals) && all(x -> isfinite(x) && x > 0, flow.sizes) || throw(ArgumentError("invalid realized flow"))
    for quantity in flow.sizes
        canonical_ticks(quantity, config.quantity_tick) > 0 || throw(ArgumentError("flow quantity is not canonical"))
    end
    return flow
end
liquidity_observation(flow::TradingInputs, asset::Int, time::Int) =
    (arrival = flow.arrivals[asset, time_index(time)], direction = flow.directions[asset, time_index(time)],
        size = flow.sizes[asset, time_index(time)],concession=flow.concessions[asset,time_index(time)])
# Both experiment exporters record the same realized flow law and explicit controlled-input label.
function write_flow_metadata(directory::AbstractString, flow::TradingInputs)
    mkpath(directory)
    open(joinpath(directory,"flow_provenance.toml"),"w") do io
        TOML.print(io,Dict("root_seed"=>string(flow.root_seed),"latency_seed"=>string(flow.latency_seed),
            "controlled"=>flow.controlled,"generating_law"=>provenance_table(flow.identity));sorted=true)
    end
    return nothing
end
