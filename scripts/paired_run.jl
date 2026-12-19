# Take a single snapshot of the input file. Sampling the arbitrageur's diagnostics less
# often would lose entry attempts and break the consecutive-observation test in Table 1.
function experiment_settings(text; config_dir=joinpath(@__DIR__, "..", "configs"))
    settings = TOML.parse(text)
    render() = sprint(io -> TOML.print(io,settings;sorted=true))
    if haskey(settings,"dp_nodes_file")
        FinalProject.resolve_dp_nodes!(settings,config_dir)
        text = render()  # Both archives must replay without the shared grid file.
    end
    arb = get!(settings,"arbitrageur",Dict{String,Any}())
    if !get(arb,"enabled",true)
        return (config=load_config(settings),text=text), nothing
    end
    if get(arb,"diagnostic_interval",1) != 1
        println("Collecting every arbitrageur decision for the paper tables.")
        arb["diagnostic_interval"] = 1
        text = render()
    end
    active = (config=load_config(settings),text=text)
    arb["enabled"] = false
    inactive = (config=load_config(settings),text=render())
    return active, inactive
end

function run_market_case(config, path, flow, label)
    println(label," (seed ",config.seed,")")
    flush(stdout)
    initialization = @timed prepare_run(config,path,flow)
    simulation = @timed simulate(initialization.value;progress=true)
    run = simulation.value
    run.continuation.next_tick == config.periods+1 || error("Incomplete simulation")
    println("Completed ",config.periods+1," closes in ",round(simulation.time;digits=3)," seconds.")
    return (;run,initialization,simulation)
end

function check_matched_runs(active, inactive)
    active.continuation.flow === inactive.continuation.flow || error("Trading inputs differ")
    a,b = active.latency_history,inactive.latency_history
    a.roster == b.roster && a.ranks == b.ranks || error("Arrival priorities differ")
    iszero(inactive.continuation.message_counts[:arbitrageur]) || error("Inactive arbitrageur sent orders")
    return nothing
end

function save_market_case(dir, settings, path, result, path_seconds, flow_seconds)
    seconds = @elapsed write_outputs(dir,settings.text,settings.config,path,result.run)
    open(joinpath(dir,"runtime_metadata.toml"),"w") do io
        TOML.print(io,Dict("reference_preparation_seconds"=>path_seconds,"flow_preparation_seconds"=>flow_seconds,
            "initialization_seconds"=>result.initialization.time,"initialization_allocated_bytes"=>result.initialization.bytes,
            "simulation_seconds"=>result.simulation.time,"simulation_allocated_bytes"=>result.simulation.bytes,
            "output_seconds"=>seconds,"public_steps"=>settings.config.periods+1,
            "full_simulation_completed"=>true);sorted=true)
    end
    println("Wrote ",result.run.fill_count," fills and diagnostics to ",abspath(dir))
    return nothing
end
