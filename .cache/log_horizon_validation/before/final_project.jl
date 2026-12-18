# Set up and run the baseline market simulation.
println("Loading simulator and plotting dependencies...")
flush(stdout)  # Show progress immediately, including when console output is redirected.
using Random
import Pkg

project_root = @__DIR__  # Resolve project paths from this file, even in a REPL opened elsewhere.

# Read the simulator from this folder. Reuse it if it is already loaded in the Julia session.
if !isdefined(@__MODULE__, :FinalProject)
    include(joinpath(project_root, "src", "main", "FinalProject.jl"))
end
using .FinalProject

# Activate the project so the output code can find the recorded version of Plots.
Pkg.activate(project_root; io = devnull)
include(joinpath(project_root, "scripts", "write_outputs.jl"))

# With no arguments, use the baseline settings and save the tables and figures in outputs/garch_ito_baseline.
config_file = isempty(ARGS) ? joinpath(project_root, "configs", "baseline.toml") : ARGS[1]
outdir = length(ARGS) < 2 ? joinpath(project_root, "outputs", "garch_ito_baseline") : ARGS[2]

config = load_config(config_file)  # Read and check the parameters before drawing anything.
# The run has one set of primitive draws, independent of the execution order.
println("Preparing primitive draws...")
flush(stdout)
draw_seconds = @elapsed draws = draw_primitives(Xoshiro(config.seed), config)
println("Prepared ", length(draws.mesh) - 1, " numerical intervals in ", round(draw_seconds; digits = 3), " seconds.")
# Retain numerical history only for explicitly requested substep exports.
println("Generating reference prices...")
flush(stdout)
path_seconds = @elapsed path = reference_path(config, draws; retain_trace = config.output.write_substep_csv)
println("Generated reference prices in ", round(path_seconds; digits = 3), " seconds.")
println("Running agents and exchange...")
flush(stdout)
simulation_seconds = @elapsed result = simulate(config, path, draws)  # Execute and record the market.
println("Ran agents and exchange in ", round(simulation_seconds; digits = 3), " seconds.")

# Save the original parameter file with the outputs so we can reproduce the run.
println("Writing tables and figures...")
flush(stdout)
output_seconds = @elapsed write_outputs(outdir, read(config_file, String), config, path, result)
println("Wrote tables and figures in ", round(output_seconds; digits = 3), " seconds.")
println("Wrote ", length(result.fills), " fills and the market diagnostics to ", abspath(outdir))
