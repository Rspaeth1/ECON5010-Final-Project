using Random,TOML
include(joinpath(pwd(),"src/main/FinalProject.jl"))
using .FinalProject
settings=TOML.parsefile("configs/baseline.toml")
settings["run"]["periods"]=2
settings["dealer"]["horizon"]=2
settings["dealer"]["limit"]=3
settings["dealer"]["quote_quantity"]=2.0
settings["dealer"]["model"]=Dict("wealth_nodes"=>9,"price_nodes"=>7,"quote_nodes"=>5,"gap_nodes"=>3,
    "specialist_noise_std"=>0.0,"integrated_noise_std"=>0.0,"distance_nodes"=>21)
config=load_config(settings)
path=reference_path(config,draw_primitives(Xoshiro(config.seed),config))
println("preparing dynamic dealers...");flush(stdout)
initial=@timed prepare_run(config,path)
println("init seconds=",initial.time," bytes=",initial.bytes);flush(stdout)
result=simulate(initial.value)
println("fills=",length(result.fills)," final dealer inventory=",result.dealer_inventory[:,end])
println("posterior=",initial.value.dealers[1].belief)
println("last diagnostic=",initial.value.dealers[1].last_diagnostic)
