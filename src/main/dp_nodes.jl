# Expand the shared grids into the standard settings before validation or serialization.
# File-based loads use the preset's directory. A raw dictionary has no source path.
function resolve_dp_nodes!(settings::AbstractDict, directory=joinpath(@__DIR__, "..", "..", "configs"))
    haskey(settings, "dp_nodes_file") || return settings
    file = pop!(settings, "dp_nodes_file")
    file isa AbstractString && !isempty(strip(file)) ||
        throw(ArgumentError("dp_nodes_file must be a nonempty path"))
    path = normpath(isabspath(file) ? file : joinpath(directory, file))
    isfile(path) || throw(ArgumentError("DP node configuration not found at $path"))
    nodes = TOML.parsefile(path)
    dealer = get(nodes, "dealer", nothing)
    specialist = dealer isa AbstractDict ? get(dealer, "model", nothing) : nothing
    arbitrageur = get(nodes, "arbitrageur", nothing)
    specialist isa AbstractDict && arbitrageur isa AbstractDict &&
        length(nodes) == 2 && length(dealer) == 1 ||
        throw(ArgumentError("$path must contain only [dealer.model] and [arbitrageur]"))

    # Inline overrides (including experiments) take precedence over shared values.
    # Existing model readers validate each count against its grid's minimum.
    model = get!(settings["dealer"], "model", Dict{String,Any}())
    arb = get!(settings, "arbitrageur", Dict{String,Any}())
    for (table, defaults, allowed) in (
        (model, specialist, ("price_nodes", "quote_nodes", "gap_nodes", "distance_nodes", "scenario_count")),
        (arb, arbitrageur, ("spread_nodes", "momentum_nodes", "utilization_nodes", "imbalance_nodes", "action_nodes")))
        table isa AbstractDict || throw(ArgumentError("invalid DP settings table"))
        for (key, count) in defaults
            key in allowed || throw(ArgumentError("unknown DP node setting $key in $path"))
            count isa Int || throw(ArgumentError("$key in $path must be an integer"))
            get!(table, key, count)
        end
    end
    return settings
end

# Also used by parameter sweeps before looking up individual grid keys.
read_settings(file::AbstractString) = resolve_dp_nodes!(TOML.parsefile(file), dirname(abspath(file)))
