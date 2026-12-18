# Compare the market across a grid of settings from a separate sweep config.
using Random
using TOML

project_root = dirname(@__DIR__)  # Locate the project even when running from another folder.
if !isdefined(@__MODULE__, :FinalProject)
    include(joinpath(project_root, "src", "main", "FinalProject.jl"))
end
using .FinalProject
using .FinalProject: first_asset

# Read one setting and the values it should take across the runs.
function sweep_axis(spec)
    parameter = get(spec, "parameter", nothing)
    parameter isa AbstractString && !isempty(parameter) ||
        throw(ArgumentError("each sweep needs a parameter such as dealer.gamma"))

    if haskey(spec, "values")
        Set(keys(spec)) == Set(("parameter", "values")) ||
            throw(ArgumentError("use either values or start/stop/step for $parameter"))
        values = spec["values"]
        values isa AbstractVector && !isempty(values) ||
            throw(ArgumentError("values for $parameter must be a nonempty array"))
        return (parameter = parameter, values = values)
    end

    # A range includes its endpoint if it falls on one of the grid points.
    Set(keys(spec)) == Set(("parameter", "start", "stop", "step")) ||
        throw(ArgumentError("specify values or all of start, stop, and step for $parameter"))
    start, stop, step = spec["start"], spec["stop"], spec["step"]
    all(x -> x isa Real && !(x isa Bool) && isfinite(x), (start, stop, step)) ||
        throw(ArgumentError("range endpoints and step for $parameter must be finite numbers"))
    step != 0 && (start == stop || (stop > start) == (step > 0)) ||
        throw(ArgumentError("step for $parameter must move from start toward stop"))
    return (parameter = parameter, values = range(start; stop = stop, step = step))
end

# Find an existing setting by walking through tables and 1-based array positions.
function sweep_setting(settings, parameter)
    parts = split(parameter, '.')
    any(isempty, parts) && throw(ArgumentError("invalid parameter path $parameter"))
    current = settings  # Start in the top-level TOML table.
    for (i, part) in enumerate(parts)
        key = if current isa AbstractDict && haskey(current, part)
            part
        elseif current isa AbstractVector
            index = tryparse(Int, part)
            index !== nothing && checkbounds(Bool, current, index) ||
                throw(ArgumentError("invalid array index $part in $parameter"))
            index
        else
            throw(ArgumentError("parameter $parameter is missing from the base config"))
        end
        i == length(parts) && return current, key
        current = current[key]  # Move into the table or array at this part of the path.
    end
end

# Quote CSV fields that contain a separator or quote, including array-valued settings.
function sweep_csv_field(value)
    field = string(value)
    return occursin(r"[,\r\n\"]", field) ? "\"" * replace(field, "\"" => "\"\"") * "\"" : field
end

# Compare quotes to fundamentals and measure how much the reference spread itself moves.
function sweep_diagnostics(config, path, result)
    midpoints = map(quote_record -> (quote_record.bid + quote_record.ask) / 2, result.closing_quotes)
    price_rmse = sqrt(sum(abs2, midpoints .- path.reference_prices) / length(midpoints))
    timestamps = simulation_timestamps(path)  # Compare prices and spreads at the same market timestamps.

    spread_squared_error = 0.0
    reference_squared_deviation = 0.0
    for (pair, spec) in enumerate(config.pairs)
        asset = first_asset(pair)
        reference = view(path.spreads, pair, :)
        reference_mean = sum(reference) / length(reference)  # Sample mean for this pair
        reference_squared_deviation += sum(z -> abs2(z - reference_mean), reference)
        for t in timestamps
            # Undo both price scalings so this comparison uses the same units as Z.
            column = t + 1
            spread = log(midpoints[asset, column]) - spec.hedge_ratio * log(midpoints[asset + 1, column])
            spread_squared_error += (spread - reference[column])^2
        end
    end
    spread_rmse = sqrt(spread_squared_error / length(path.spreads))
    reference_sd = sqrt(reference_squared_deviation / length(path.spreads))
    return price_rmse, spread_rmse, reference_sd
end

# Run the full grid, using a fresh copy of the base config for each case.
function run_sensitivity(base_file, sweep_file, output_parent)
    base = TOML.parsefile(base_file)
    specs = get(TOML.parsefile(sweep_file), "sweep", nothing)
    specs isa AbstractVector && !isempty(specs) && all(spec -> spec isa AbstractDict, specs) ||
        throw(ArgumentError("provide at least one [[sweep]] table"))
    axes_to_vary = sweep_axis.(specs)
    parameters = [axis.parameter for axis in axes_to_vary]
    for (i, parameter) in enumerate(parameters)
        sweep_setting(base, parameter)  # Catch misspellings before running any cases.
        # Replacing a table and one of its own entries in the same grid is ambiguous.
        for previous in parameters[1:i-1]
            overlaps = parameter == previous || startswith(parameter, previous * ".") ||
                startswith(previous, parameter * ".")
            overlaps && throw(ArgumentError("overlapping parameters $previous and $parameter"))
        end
    end

    # Use a new subfolder so a new sweep cannot replace an earlier run.
    outdir = mktempdir(mkpath(output_parent); prefix = "sweep-", cleanup = false)
    data_dir = mkpath(joinpath(outdir, "data"))
    combinations = Iterators.product((axis.values for axis in axes_to_vary)...)
    open(joinpath(data_dir, "summary.csv"), "w") do io
        header = ("case", parameters..., "seed", "total_fills", "venue_fees",
            "midpoint_rmse", "log_spread_rmse", "reference_spread_sd")
        println(io, join(sweep_csv_field.(header), ','))
        for (case_index, values) in enumerate(combinations)
            settings = deepcopy(base)
            for (parameter, value) in zip(parameters, values)
                container, key = sweep_setting(settings, parameter)
                container[key] = value
            end

            case_name = "case_" * lpad(string(case_index), 4, '0')
            case_dir = mkpath(joinpath(outdir, case_name))
            case_file = joinpath(case_dir, "config.toml")  # Save exactly what this case ran.
            open(case_file, "w") do case_io
                TOML.print(case_io, settings; sorted = true)
            end

            config = load_config(case_file)
            FinalProject.write_configuration_metadata(case_dir, settings, config)
            draws = draw_primitives(Xoshiro(config.seed), config)  # Same seed across cases unless varied.
            path = reference_path(config, draws)
            result = simulate(config, path, draws)
            price_rmse, spread_rmse, reference_sd = sweep_diagnostics(config, path, result)
            row = (case_name, values..., config.seed, length(result.fills), last(result.venue_cash),
                price_rmse, spread_rmse, reference_sd)
            println(io, join(sweep_csv_field.(row), ','))
        end
    end
    return outdir
end

# Accept a base config, sweep config, and parent output folder in that order.
length(ARGS) <= 3 || throw(ArgumentError("expected at most three arguments"))
base_file = isempty(ARGS) ? joinpath(project_root, "configs", "baseline.toml") : ARGS[1]
sweep_file = length(ARGS) < 2 ? joinpath(project_root, "configs", "sensitivity.toml") : ARGS[2]
output_parent = length(ARGS) < 3 ? joinpath(project_root, "outputs", "sensitivity") : ARGS[3]
outdir = run_sensitivity(base_file, sweep_file, output_parent)
println("Wrote the sensitivity summary and case configs to ", abspath(outdir))
