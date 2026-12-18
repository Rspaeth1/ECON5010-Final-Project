# Define rank ordering and any exceptions for individual assets.
struct LatencySpec
    mode::Symbol  # Use configured group ranks or draw a random order for each asset.
    group_order::Vector{Symbol}  # Group priority before ranks are assigned on each asset
    asset_orders::Dict{Int,Vector{Symbol}}  # Account names in rank order for assets with an override
    seed::Union{Nothing,Int}  # Override the run's latency seed when comparing random assignments.
end

# Store one agent's turn so the simulation can use and report its assigned rank.
struct LatencyTurn
    asset::Int  # Asset where the agent takes this turn
    agent::Symbol  # Account name from the market roster
    group::Symbol  # Scheduling group used to assign the rank
    rank::Int  # Position in this asset's schedule, from 1 to its number of agents
end

# Check the group list and override indices before building a market.
function validate_latency(spec::LatencySpec, n_assets::Int)
    spec.mode in (:fixed, :random) || throw(ArgumentError("latency.mode must be fixed or random"))
    (isnothing(spec.seed) || spec.seed >= 0) ||
        throw(ArgumentError("latency.seed must be a nonnegative integer"))
    allunique(spec.group_order) && Symbol("") ∉ spec.group_order ||
        throw(ArgumentError("latency.group_order must contain unique, nonempty group names"))
    for (asset, agents) in spec.asset_orders
        asset in 1:n_assets || throw(ArgumentError("latency override asset $asset is outside 1:$n_assets"))
        allunique(agents) || throw(ArgumentError("latency override for asset $asset repeats an account"))
    end
    return spec
end

# Assign ranks within each asset and collect turns that share a rank across assets.
function latency_schedule(spec::LatencySpec, roster, rng::AbstractRNG)
    validate_latency(spec, length(roster))
    group_priority = Dict(group => index for (index, group) in enumerate(spec.group_order))
    highest_rank = maximum(length, roster; init = 0)  # Assets can have different numbers of agents.
    schedule = [LatencyTurn[] for _ in 1:highest_rank]
    for (asset, participants) in enumerate(roster)
        groups = Dict(participants)  # Look up each account's role on this asset.
        length(groups) == length(participants) ||
            throw(ArgumentError("latency roster for asset $asset repeats an account"))
        order = Symbol[first(participant) for participant in participants]  # Start in roster order.
        if spec.mode === :random
            # Draw a separate seed for every asset so an override leaves other ranks unchanged.
            shuffle!(Xoshiro(rand(rng, UInt64)), order)
        else
            all(group -> haskey(group_priority, group), values(groups)) ||
                throw(ArgumentError("latency roster for asset $asset contains an unknown group"))
            # Keep roster order for agents in the same group.
            sort!(order; by = agent -> group_priority[groups[agent]], alg = Base.Sort.MergeSort)
        end

        if haskey(spec.asset_orders, asset)
            order = spec.asset_orders[asset]
            length(order) == length(participants) && all(agent -> haskey(groups, agent), order) ||
                throw(ArgumentError("latency override for asset $asset must list each of its accounts once"))
        end
        for (rank, agent) in enumerate(order)
            push!(schedule[rank], LatencyTurn(asset, agent, groups[agent], rank))
        end
    end
    return schedule
end

