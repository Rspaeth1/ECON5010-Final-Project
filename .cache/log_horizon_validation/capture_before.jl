using Random, TOML, Serialization
include(joinpath(pwd(), "src", "main", "FinalProject.jl"))
using .FinalProject

# Store ordinary Julia values so later comparisons do not depend on the original module's types.
function plain_snapshot(value)
    if value isa Number || value isa AbstractString || value isa Symbol || value === nothing
        return value
    elseif value isa AbstractArray
        return eltype(value) <: Number ? copy(value) : map(plain_snapshot, value)
    elseif value isa AbstractDict
        return Dict(key => plain_snapshot(item) for (key, item) in value)
    else
        names = fieldnames(typeof(value))
        return NamedTuple{names}(map(name -> plain_snapshot(getfield(value, name)), names))
    end
end

records = Dict{String,Any}()
for name in ("baseline.toml", "single_pair.toml", "retention.toml")
    source = TOML.parsefile(joinpath(pwd(), "configs", name))
    full_config = load_config(joinpath(pwd(), "configs", name))
    source["run"]["periods"] = 12
    short_config = mktemp() do file, io
        TOML.print(io, source)
        close(io)
        load_config(file)
    end
    draws = draw_primitives(Xoshiro(short_config.seed), short_config)
    path = reference_path(short_config, draws)
    result = simulate(short_config, path, draws)
    records[name] = (config = plain_snapshot(full_config), short_settings = source,
        draws = plain_snapshot(draws), path = plain_snapshot(path), result = plain_snapshot(result))
    println(name, ": captured ", full_config.periods, " configured ticks and a 12-tick replay (", length(result.fills), " fills)")
end
serialize(joinpath(pwd(), ".cache", "log_horizon_validation", "before_results.bin"), records)
