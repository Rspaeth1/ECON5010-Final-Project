using Random, TOML, Test
const project_root = pwd()
module Before
    include(joinpath(pwd(), ".cache", "substep_memory", "before", "src", "FinalProject.jl"))
end
include(joinpath(project_root, "src", "FinalProject.jl"))

# Compare values across the separate Julia modules used to load the two implementations.
function same_content(before, after)
    if before isa AbstractDict
        keys(before) == keys(after) || return false
        return all(same_content(value, after[key]) for (key, value) in before)
    elseif before isa AbstractArray
        axes(before) == axes(after) || return false
        return isbitstype(eltype(before)) && eltype(before) === eltype(after) ? isequal(before, after) :
            all(same_content(before[index], after[index]) for index in eachindex(before))
    elseif before isa Number || before isa Symbol || before isa AbstractString || before === nothing
        return isequal(before, after)
    else
        fieldnames(typeof(before)) == fieldnames(typeof(after)) || return false
        return all(same_content(getfield(before, field), getfield(after, field)) for field in fieldnames(typeof(before)))
    end
end

# Compile all three paths before measuring the full research run.
settings = TOML.parsefile(joinpath(project_root, "configs", "baseline.toml"))
settings["run"]["periods"] = 60
mktemp() do file, io
    TOML.print(io, settings)
    close(io)
    old_config, new_config = Before.FinalProject.load_config(file), FinalProject.load_config(file)
    old_draws = Before.FinalProject.draw_primitives(Xoshiro(old_config.seed), old_config)
    new_draws = FinalProject.draw_primitives(Xoshiro(new_config.seed), new_config)
    Before.FinalProject.reference_path(old_config, old_draws)
    FinalProject.reference_path(new_config, new_draws)
    FinalProject.reference_path(new_config, new_draws; retain_trace = true)
end
old_config = Before.FinalProject.load_config(joinpath(project_root, ".cache", "substep_memory", "before", "baseline.toml"))
new_config = FinalProject.load_config(joinpath(project_root, "configs", "baseline.toml"))
@test same_content(old_config, new_config)
old_draws = Before.FinalProject.draw_primitives(Xoshiro(old_config.seed), old_config)
new_draws = FinalProject.draw_primitives(Xoshiro(new_config.seed), new_config)
@test same_content(old_draws, new_draws)
GC.gc()
old = @timed Before.FinalProject.reference_path(old_config, old_draws)
compact = @timed FinalProject.reference_path(new_config, new_draws)
audited = @timed FinalProject.reference_path(new_config, new_draws; retain_trace = true)
@testset "Full research run preserves prices, diagnostics, and trades" begin
    @test compact.value.trace === nothing
    for field in fieldnames(typeof(old.value))
        field === :trace && continue
        @test same_content(getfield(old.value, field), getfield(compact.value, field))
        @test same_content(getfield(old.value, field), getfield(audited.value, field))
    end
    @test same_content(old.value.trace, audited.value.trace)
    original_result = Before.FinalProject.simulate(old_config, old.value, old_draws)
    compact_result = FinalProject.simulate(new_config, compact.value, new_draws)
    @test same_content(original_result, compact_result)
    println("Exact trading comparison: ", length(compact_result.fills), " fills")
end
measurements = Dict("ticks" => new_config.periods, "substeps" => length(new_draws.mesh) - 1,
    "old_reference_seconds" => old.time, "compact_reference_seconds" => compact.time,
    "old_reference_allocated_bytes" => old.bytes, "compact_reference_allocated_bytes" => compact.bytes,
    "old_path_bytes" => Base.summarysize(old.value), "compact_path_bytes" => Base.summarysize(compact.value),
    "old_combined_bytes" => Base.summarysize((old_draws, old.value)),
    "compact_combined_bytes" => Base.summarysize((new_draws, compact.value)))
println(measurements)
open(joinpath(project_root, ".cache", "substep_memory", "measurements.toml"), "w") do io
    TOML.print(io, measurements; sorted = true)
end
