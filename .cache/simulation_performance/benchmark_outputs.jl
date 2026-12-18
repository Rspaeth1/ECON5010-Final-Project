
using Random, TOML
const project_root = pwd()
include(joinpath(project_root, "src", "FinalProject.jl"))
using .FinalProject
include(ARGS[1])
settings = TOML.parsefile(joinpath(project_root, ".cache", "simulation_performance", "user_config.toml"))
full = length(ARGS) >= 3 && ARGS[3] == "full"
settings["output"] = Dict("write_substep_csv" => full, "plot_max_points" => full ? 0 : 5000)
periods = length(ARGS) >= 4 ? parse(Int, ARGS[4]) : 3600
function output_case(periods)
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
config, path, result = output_case(60)
outdir = mktempdir(joinpath(project_root, ".cache", "simulation_performance"))
# Warm up the plotting/compiler and CSV code before recording comparable output times.
warm_plots = @elapsed write_figures(outdir, config, path, result)
println("Initial figure compilation/rendering seconds = ", warm_plots)
flush(stdout)
write_diagnostics(outdir, config, path, result)
config, path, result = output_case(periods)
GC.gc()
serial = @timed write_diagnostics(outdir, config, path, result)
figures = @timed write_figures(outdir, config, path, result)
files = Dict(basename(file) => filesize(file) for file in readdir(outdir; join = true) if endswith(file, ".csv"))
record = Dict("csv_seconds" => serial.time, "csv_allocated_bytes" => serial.bytes,
    "figure_seconds" => figures.time, "figure_allocated_bytes" => figures.bytes,
    "initial_figures_seconds" => warm_plots, "files" => files, "outdir" => outdir,
    "ticks" => periods, "full" => full)
println(record)
open(ARGS[2], "w") do io
    TOML.print(io, record; sorted = true)
end
