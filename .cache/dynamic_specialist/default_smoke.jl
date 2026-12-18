using Random,TOML
include(joinpath(pwd(),"src/main/FinalProject.jl"))
using .FinalProject
settings=TOML.parsefile("configs/baseline.toml")
settings["run"]["periods"]=0
config=load_config(settings)
path=reference_path(config,draw_primitives(Xoshiro(config.seed),config))
println("Preparing default ten-tick dynamic dealers...");flush(stdout)
timed=@timed prepare_run(config,path)
state=timed.value
println("Initialization seconds=",timed.time," allocated=",timed.bytes);flush(stdout)
for dealer in state.dealers
    println(dealer.id," quotes=",FinalProject.best_bid_ask(state.books[dealer.asset])," root=",dealer.last_diagnostic)
end
tick=@timed step!(state)
println("First public tick seconds=",tick.time," allocated=",tick.bytes," fills=",state.market.fill_count)
