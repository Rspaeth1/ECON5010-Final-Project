using Random, TOML, Test
const project_root = pwd()
module Before
    include(joinpath(pwd(), ".cache", "substep_memory", "before", "src", "FinalProject.jl"))
    using .FinalProject
    include(joinpath(pwd(), ".cache", "substep_memory", "before", "write_outputs.jl"))
end
using FinalProject
include(joinpath(project_root, "scripts", "write_outputs.jl"))
settings = TOML.parsefile(joinpath(project_root, "configs", "baseline.toml"))
settings["run"]["periods"] = 60
mktemp() do file, io
    TOML.print(io, settings)
    close(io)
    old_config, config = Before.FinalProject.load_config(file), load_config(file)
    old_draws, draws = Before.FinalProject.draw_primitives(Xoshiro(old_config.seed), old_config),
        draw_primitives(Xoshiro(config.seed), config)
    old_path = Before.FinalProject.reference_path(old_config, old_draws)
    path, audited = reference_path(config, draws), reference_path(config, draws; retain_trace = true)
    old_run, run = Before.FinalProject.simulate(old_config, old_path, old_draws), simulate(config, path, draws)
    original = mktempdir(joinpath(project_root, ".cache", "substep_memory"))
    current = mktempdir(joinpath(project_root, ".cache", "substep_memory"))
    Before.write_diagnostics(original, old_config, old_path, old_run; write_substeps = true)
    write_diagnostics(current, config, audited, run; write_substeps = true)
    @testset "Optional full CSV exports preserve every byte" begin
        for name in readdir(original)
            @test read(joinpath(original, name)) == read(joinpath(current, name))
        end
        @test_throws ArgumentError write_substep_diagnostics(current, config, path)
    end
    settings["output"]["write_substep_csv"] = true
    open(file, "w") do output
        TOML.print(output, settings)
    end
    configured = load_config(file)
    @testset "Full tracing requires an explicit request" begin
        @test path.trace === nothing
        @test reference_path(configured, draws).trace === nothing
        @test reference_path(configured, draws; retain_trace = configured.output.write_substep_csv).trace isa FinalProject.ReferenceTrace
        @test reference_path(configured, draws; retain_trace = false).trace === nothing
    end
end

# Re-run the direct equation and reporting checks after the final initialization change.
using FinalProject: PrimitivePaths, TradingContext, initialize_market, OrderBook
include(joinpath(project_root, "test", "reference_prices.jl"))
include(joinpath(project_root, "test", "reporting.jl"))
