using Random, TOML, Serialization, Test
include(joinpath(pwd(), "src", "main", "FinalProject.jl"))
using .FinalProject

function plain_snapshot(value)
    if value isa Number || value isa AbstractString || value isa Symbol || value === nothing
        return value
    elseif value isa AbstractArray
        return eltype(value) <: Number ? copy(value) : map(plain_snapshot, value)
    elseif value isa AbstractDict
        return Dict(key => plain_snapshot(item) for (key, item) in value)
    end
    names = fieldnames(typeof(value))
    return NamedTuple{names}(map(name -> plain_snapshot(getfield(value, name)), names))
end

function compare_record(old, new, label)
    isequal(old, new) && return
    if old isa Number && new isa Number
        @test isapprox(old, new; rtol = 4e-15, atol = 1e-12)
    elseif old isa AbstractArray
        @test size(old) == size(new)
        for index in eachindex(old)
            compare_record(old[index], new[index], "$label[$index]")
        end
    elseif old isa NamedTuple
        for key in keys(old)
            compare_record(getproperty(old, key), getproperty(new, key), "$label.$key")
        end
    elseif old isa AbstractDict
        @test keys(old) == keys(new)
        for key in keys(old)
            compare_record(old[key], new[key], "$label.$key")
        end
    else
        error("Replay mismatch at $label: $old versus $new")
    end
end

before = deserialize(joinpath(@__DIR__, "before_results.bin"))
@testset "Saved pre-migration replays" begin
    for filename in ("baseline.toml", "single_pair.toml", "retention.toml")
        source = TOML.parsefile(joinpath(pwd(), "configs", filename))
        config = load_config(source)
        compare_record(before[filename].config, plain_snapshot(config), filename * ".config")
        source["run"]["periods"] = 12
        config = load_config(source)
        draws = draw_primitives(Xoshiro(config.seed), config)
        path = reference_path(config, draws)
        result = simulate(config, path, draws)
        @test isequal(before[filename].draws, plain_snapshot(draws))
        compare_record(before[filename].path, plain_snapshot(path), filename * ".path")
        @test isequal(before[filename].result, plain_snapshot(result))
        error = maximum(abs, before[filename].path.reference_prices - path.reference_prices)
        println(filename, ": max reference-price difference = ", error, "; ", length(result.fills), " fills and all trading records identical")
    end
end
