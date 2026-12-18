using Random, TOML
include(joinpath(pwd(),"src/main/FinalProject.jl"))
using .FinalProject
settings=TOML.parsefile("configs/baseline.toml")
config=load_config(settings)
println("Julia=",VERSION," CPU=",Sys.CPU_NAME," threads=",Threads.nthreads()," ticks=",config.periods," factors=",length(config.fundamentals.factors)," pairs=",length(config.pairs))
first_drivers=@timed draw_primitives(Xoshiro(config.seed),config)
drivers=first_drivers.value
first_path=@timed reference_path(config,drivers)
path=first_path.value
flow=draw_trading_inputs(config)
first_run=@timed simulate(config,path,flow)
simulate(config,path,flow;collection=:light)
GC.gc()
warm_drivers=@timed draw_primitives(Xoshiro(config.seed),config)
warm_path=@timed reference_path(config,warm_drivers.value)
warm_full=@timed simulate(config,path,flow)
warm_light=@timed simulate(config,path,flow;collection=:light)
for (name,result) in (("drivers first",first_drivers),("path first",first_path),("run first",first_run),("drivers warm",warm_drivers),("path warm",warm_path),("run full warm",warm_full),("run light warm",warm_light))
    println(name,": seconds=",result.time," allocated_bytes=",result.bytes," gc_seconds=",result.gctime)
end
for (name,value) in (("fine drivers",drivers),("public/diagnostic path",path),("compact reference",FinalProject.runtime_reference(path)),("compact flow",flow),("full result/state",warm_full.value),("light result/state",warm_light.value))
    println(name,": reachable_bytes=",Base.summarysize(value))
end
println("full fills=",warm_full.value.fill_count," live=",length(warm_full.value.terminal_orders)," light fills=",warm_light.value.fill_count," light ledger length=",length(warm_light.value.fills))
println("same accounts=",[(a.id,a.cash,a.inventory) for a in warm_full.value.accounts]==[(a.id,a.cash,a.inventory) for a in warm_light.value.accounts])
