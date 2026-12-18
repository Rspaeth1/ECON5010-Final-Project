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
# Reference data are cached separately from run outputs; fine generation buffers stay inside preparation.
println("Preparing reference data...")
flush(stdout)
path_seconds = @elapsed reference = prepare_reference_data(config; retain_trace = config.output.write_substep_csv)
path = reference.dataset.path
println(reference.reused ? "Reused compatible reference data in " : "Generated reference data in ", round(path_seconds;digits=3), " seconds.")
println("Preparing trading-flow inputs...")
flush(stdout)
flow_seconds = @elapsed flow = draw_trading_inputs(config)
println("Prepared compact flow inputs in ", round(flow_seconds;digits=3), " seconds.")
println("Running agents and exchange...")
flush(stdout)
initialization_timing = @timed prepare_run(config,path,flow)
println("Prepared agents and exchange in ",round(initialization_timing.time;digits=3)," seconds. Running public ticks...")
simulation_timing = @timed simulate(initialization_timing.value;progress=true)
result = simulation_timing.value
simulation_seconds = simulation_timing.time
println("Ran agents and exchange in ", round(simulation_seconds; digits = 3), " seconds.")

# Save the original parameter file with the outputs so we can reproduce the run.
println("Writing tables and figures...")
flush(stdout)
output_seconds = @elapsed write_outputs(outdir, read(config_file, String), config, path, result)
println("Wrote tables and figures in ", round(output_seconds; digits = 3), " seconds.")
open(joinpath(outdir,"runtime_metadata.toml"),"w") do io
    FinalProject.TOML.print(io,Dict("reference_preparation_seconds"=>path_seconds,"flow_preparation_seconds"=>flow_seconds,
        "initialization_seconds"=>initialization_timing.time,"initialization_allocated_bytes"=>initialization_timing.bytes,
        "simulation_seconds"=>simulation_seconds,"simulation_allocated_bytes"=>simulation_timing.bytes,
        "output_seconds"=>output_seconds,"public_steps"=>config.periods+1,
        "full_simulation_completed"=>result.continuation.next_tick==config.periods+1);sorted=true)
end
println("Wrote ", length(result.fills), " fills and the market diagnostics to ", abspath(outdir))
