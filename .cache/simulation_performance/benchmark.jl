
using Random, TOML, Profile
root, config_file, result_file = abspath.(ARGS[1:3])
include(joinpath(root, "src", "FinalProject.jl"))
using .FinalProject
settings = TOML.parsefile(config_file)
# Build each size through the normal loader while preserving the user's other parameters.
function measured_config(periods)
    case = deepcopy(settings)
    case["run"]["periods"] = periods
    return mktemp() do file, io
        TOML.print(io, case)
        close(io)
        load_config(file)
    end
end
function measure(periods; profile = false)
    config = measured_config(periods)
    GC.gc()
    primitives = @timed draw_primitives(Xoshiro(config.seed), config)
    generated = @timed reference_path(config, primitives.value)
    traded = @timed simulate(config, generated.value, primitives.value)
    if profile
        Profile.clear()
        @profile reference_path(config, primitives.value)
        open(result_file * ".reference_profile.txt", "w") do io
            Profile.print(io; format = :flat, sortedby = :count, mincount = 10)
        end
        Profile.clear()
        @profile simulate(config, generated.value, primitives.value)
        open(result_file * ".agents_profile.txt", "w") do io
            Profile.print(io; format = :flat, sortedby = :count, mincount = 10)
        end
    end
    result = Dict("ticks" => periods, "intervals" => length(primitives.value.mesh)-1,
        "draw_seconds" => primitives.time, "reference_seconds" => generated.time,
        "agent_seconds" => traded.time, "draw_allocated_bytes" => primitives.bytes,
        "reference_allocated_bytes" => generated.bytes, "agent_allocated_bytes" => traded.bytes,
        "draw_retained_bytes" => Base.summarysize(primitives.value),
        "path_retained_bytes" => Base.summarysize(generated.value), "fills" => length(traded.value.fills))
    println(result)
    flush(stdout)
    return result
end
# Compile the paths before recording steady-state timings.
measure(60)
results = [measure(3600; profile = true), measure(43200)]
open(result_file, "w") do io
    TOML.print(io, Dict("runs" => results); sorted = true)
end
