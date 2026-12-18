using TOML, Test
include(joinpath(pwd(), "src", "main", "FinalProject.jl"))
using .FinalProject
root = @__DIR__
@testset "Main and sensitivity output contracts" begin
    main = joinpath(root, "main_run")
    @test read(joinpath(main, "config.toml")) == read(joinpath(root, "short_source.toml"))
    @test !isfile(joinpath(main, "data", "variance_substeps.csv"))
    @test !isfile(joinpath(main, "data", "pair_substeps.csv"))
    @test length(readdir(joinpath(main, "figures"))) == 6
    sweep = joinpath(root, "sensitivity", "sweep-BfbZhG")
    @test length(readlines(joinpath(sweep, "data", "summary.csv"))) == 7
    for index in 1:6
        directory = joinpath(sweep, "case_" * lpad(string(index), 4, '0'))
        @test Set(readdir(directory)) == Set(("config.toml", "resolved_config.toml", "unit_metadata.toml"))
        source = load_config(joinpath(directory, "config.toml"))
        resolved = load_config(joinpath(directory, "resolved_config.toml"))
        @test source.time.parameter_horizon_ticks == 525600.0
        @test resolved.time.parameter_horizon_ticks == 1.0
        @test source.time.reporting_horizon_ticks == resolved.time.reporting_horizon_ticks == 1440.0
        @test source.pairs[1].correction_1 == resolved.pairs[1].correction_1
        @test source.fundamentals.factors[1].variance.initial_variance == resolved.fundamentals.factors[1].variance.initial_variance
        units = TOML.parsefile(joinpath(directory, "unit_metadata.toml"))
        @test units["parameter_horizon_ticks"] == 525600.0
        @test units["elapsed_seconds"] == 180.0
        @test units["regular_substep_seconds"] == 1.0
    end
    runner = read(joinpath(pwd(), "scripts", "run_sensitivity.jl"), String)
    @test !occursin("using Plots", runner) && !occursin("write_outputs.jl", runner)
end
