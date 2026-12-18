using Random, TOML, Test
const project_root = pwd()
module Before
    include(joinpath(pwd(), ".cache", "simulation_performance", "before", "src", "FinalProject.jl"))
end
include(joinpath(project_root, "src", "FinalProject.jl"))

# Compare contents across modules, whose otherwise identical structs have different Julia types.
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

old_config = Before.FinalProject.load_config(joinpath(project_root, ".cache", "simulation_performance", "user_config.toml"))
new_config = FinalProject.load_config(joinpath(project_root, "configs", "baseline.toml"))
@testset "Full 43,200-tick before/after regression" begin
    # Confirm only the new researcher output settings differ from the user's configuration.
    @test all(same_content(getfield(old_config, field), getfield(new_config, field)) for field in fieldnames(typeof(old_config)))
    old_draws = Before.FinalProject.draw_primitives(Xoshiro(old_config.seed), old_config)
    new_draws = FinalProject.draw_primitives(Xoshiro(new_config.seed), new_config)
    @test same_content(old_draws, new_draws)
    old_path = Before.FinalProject.reference_path(old_config, old_draws)
    new_path = FinalProject.reference_path(new_config, new_draws)
    @test same_content(old_path, new_path)
    old_result = Before.FinalProject.simulate(old_config, old_path, old_draws)
    new_result = FinalProject.simulate(new_config, new_path, new_draws)
    @test same_content(old_result, new_result)
    # Compare every timestamp and several lookahead widths, including the empty window and endpoint.
    for horizon in (0, 1, 5, 60, old_config.periods)
        @test all(same_content(Before.FinalProject.informed_jump_signal(old_path, time, horizon),
            FinalProject.informed_jump_signal(new_path, time, horizon)) for time in 0:old_config.periods)
    end
    println("Exact comparison: ", length(new_draws.mesh) - 1, " substeps, ", length(new_result.fills), " fills")
end
