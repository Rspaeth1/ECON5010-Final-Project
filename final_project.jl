# Run both markets sequentially with the same exogenous inputs.
println("Loading simulator and plotting dependencies...")
flush(stdout)
using Random, TOML
import Pkg

project_root = @__DIR__
if !isdefined(@__MODULE__, :FinalProject)
    include(joinpath(project_root, "src", "main", "FinalProject.jl"))
elseif !isdefined(FinalProject, :resolve_dp_nodes!)
    # A VS Code session can still have the simulator from before the grid file was introduced.
    Base.include(FinalProject, joinpath(project_root, "src", "main", "dp_nodes.jl"))
end
using .FinalProject

Pkg.activate(project_root; io=devnull)
include(joinpath(project_root,"scripts","write_outputs.jl"))
include(joinpath(project_root,"scripts","paired_run.jl"))
include(joinpath(project_root,"scripts","paper_metrics.jl"))
include(joinpath(project_root,"scripts","paper_tables.jl"))
include(joinpath(project_root,"scripts","comparison_figure.jl"))

config_file = isempty(ARGS) ? joinpath(project_root,"configs","baseline.toml") : ARGS[1]
primary, counterfactual = experiment_settings(read(config_file,String);config_dir=dirname(abspath(config_file)))
config = primary.config
paired = !isnothing(counterfactual)
if paired
    println("DP grids use ",config.dealers[1].model.quote_nodes," specialist quote nodes and ",
            config.arbitrageur.spread_nodes," arbitrageur spread nodes.")
end
outdir = length(ARGS) < 2 ? joinpath(project_root,"outputs","garch_ito_baseline") : ARGS[2]

println("Preparing reference data and trading inputs...")
flush(stdout)
path_seconds = @elapsed reference = prepare_reference_data(config;retain_trace=config.output.write_substep_csv)
path = reference.dataset.path
flow_seconds = @elapsed flow = draw_trading_inputs(config)
println(reference.reused ? "Reused compatible reference data." : "Generated reference data.")

# Each prepare_run creates fresh agents, books, and random streams. Retain the usual
# result binding for interactive users and keep the original layout for active exports.
primary_run = run_market_case(config,path,flow,paired ? "1/2 With arbitrageur" : "Without arbitrageur")
result = primary_run.run
simulation_seconds = primary_run.simulation.time
inactive_run = paired ? run_market_case(counterfactual.config,path,flow,"2/2 Without arbitrageur") : nothing
result_without_arbitrageur = paired ? inactive_run.run : result
comparison = nothing
if paired
    check_matched_runs(result,result_without_arbitrageur)
    active_metrics = paper_arm(result,path.reference_prices)
    inactive_metrics = paper_arm(result_without_arbitrageur,path.reference_prices)
    comparison = paper_comparison(config,path.reference_prices,inactive_metrics,active_metrics,
                                  FinalProject.arbitrageur_realizations(result))
end

println("Writing tables and figures...")
flush(stdout)
save_market_case(outdir,primary,path,primary_run,path_seconds,flow_seconds)
if paired
    save_market_case(joinpath(outdir,"without_arbitrageur"),counterfactual,path,inactive_run,path_seconds,flow_seconds)
    write_comparison_figure(joinpath(outdir,"figures"),inactive_metrics.assets,active_metrics.assets)
    table_dir = write_paper_tables(outdir,comparison)
    println("Matched ",comparison.sample.common_closes," of ",comparison.sample.closes,
            " closes. Paper tables in ",abspath(table_dir))
end
