using Random, TOML, Test
const project_root = pwd()
include(joinpath(project_root, "src", "FinalProject.jl"))
using .FinalProject
module OriginalWriter
    const FinalProject = Main.FinalProject
    using .FinalProject
    include(joinpath(pwd(), ".cache", "simulation_performance", "before", "write_outputs.jl"))
end
module CurrentWriter
    const FinalProject = Main.FinalProject
    using .FinalProject
    include(joinpath(pwd(), "scripts", "write_outputs.jl"))
end
function output_case(periods)
    settings = TOML.parsefile(joinpath(project_root, "configs", "baseline.toml"))
    settings["run"]["periods"] = periods
    config = mktemp() do file, io
        TOML.print(io, settings)
        close(io)
        load_config(file)
    end
    draws = draw_primitives(Xoshiro(config.seed), config)
    path = reference_path(config, draws)
    return config, path, simulate(config, path, draws)
end
old_dir = mktempdir(joinpath(project_root, ".cache", "simulation_performance"))
new_dir = mktempdir(joinpath(project_root, ".cache", "simulation_performance"))
config, path, result = output_case(60)
OriginalWriter.write_diagnostics(old_dir, config, path, result)
CurrentWriter.write_diagnostics(new_dir, config, path, result; write_substeps = true)
config, path, result = output_case(3600)
GC.gc()
old = @timed OriginalWriter.write_diagnostics(old_dir, config, path, result)
new = @timed CurrentWriter.write_diagnostics(new_dir, config, path, result; write_substeps = true)
@testset "CSV exports are byte-identical" begin
    for filename in readdir(old_dir)
        @test read(joinpath(old_dir, filename)) == read(joinpath(new_dir, filename))
    end
    old_text, new_text = IOBuffer(), IOBuffer()
    fields = ("comma,value", "quote\"value", "new\nline", :symbol, "", 10, -0.0, 1.5, NaN, Inf)
    OriginalWriter.write_row(old_text, fields...)
    CurrentWriter.write_row(new_text, fields...)
    @test take!(old_text) == take!(new_text)
end
@testset "Disabled substep exports leave older files untouched" begin
    # A pre-existing export stays intact and is identified as stale in the new run's summary.
    for name in ("variance_substeps.csv", "pair_substeps.csv")
        write(joinpath(new_dir, name), "previous run\n")
    end
    CurrentWriter.write_diagnostics(new_dir, config, path, result)
    CurrentWriter.write_summary(new_dir, config, path, result)
    summary = read(joinpath(new_dir, "summary.txt"), String)
    for name in ("variance_substeps.csv", "pair_substeps.csv")
        @test read(joinpath(new_dir, name), String) == "previous run\n"
        @test occursin(name * " was not updated; it is from an earlier run.", summary)
    end
end
record = Dict("ticks" => 3600, "old_csv_seconds" => old.time, "new_csv_seconds" => new.time,
    "old_allocated_bytes" => old.bytes, "new_allocated_bytes" => new.bytes)
println(record)
open(joinpath(project_root, ".cache", "simulation_performance", "csv_comparison.toml"), "w") do io
    TOML.print(io, record)
end
