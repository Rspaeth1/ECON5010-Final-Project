# Measure the active solver and explicit legacy comparison with identical DGP/flow/latency inputs.
# Usage: julia --project=. scripts/benchmark_specialist.jl [public ticks, default 120] [seed]
include(joinpath(@__DIR__,"..","src","main","FinalProject.jl"))
using .FinalProject, TOML, Random, Statistics
const F=FinalProject
function benchmark_specialist(periods::Int=120,seed::Union{Nothing,Int}=nothing)
    source=F.read_settings(joinpath(@__DIR__,"..","configs","baseline.toml"))
    source["run"]["periods"]=periods
    isnothing(seed) || (source["run"]["seed"]=seed)
    println("Julia=",VERSION," CPU=",Sys.CPU_NAME," CPU_threads=",Sys.CPU_THREADS," Julia_threads=",Threads.nthreads()," seed=",source["run"]["seed"])
    config=load_config(source)
    println("Generating reference prices for ",periods," ticks...");flush(stdout)
    generation=@timed reference_path(config,draw_primitives(Xoshiro(config.seed),config))
    path=generation.value;flow=draw_trading_inputs(config)
    println("DGP seconds=",generation.time," allocated_bytes=",generation.bytes);flush(stdout)
    for policy in ("dynamic","legacy_as")
        source["dealer"]["policy"]=policy
        config=load_config(source)
        println("Initializing ",policy," with H=",config.dealer_horizon," and ",length(config.dealers)," dealers...");flush(stdout)
        empty!(F.SHARED_DEALER_CONTINUATIONS)
        initialization=@timed prepare_run(config,path,flow)
        runtime=initialization.value
        times=Float64[];phases=zeros(4);optimization=0.0;reconciliation=0.0
        elapsed=@timed begin
            while true
                measurement=@timed step!(runtime)
                isnothing(measurement.value) && break
                push!(times,measurement.time)
                phases .+= collect(values(runtime.last_timings))
                for dealer in runtime.dealers
                    isempty(dealer.last_diagnostic) && continue
                    optimization+=dealer.last_diagnostic.optimization_seconds
                    reconciliation+=dealer.last_diagnostic.reconciliation_seconds
                end
            end
        end
        peak=try Sys.maxrss() catch;missing end
        println(policy," initialization_seconds=",initialization.time," initialization_allocated_bytes=",initialization.bytes,
            " simulation_seconds=",elapsed.time," simulation_allocated_bytes=",elapsed.bytes,
            " median_tick_seconds=",median(times)," p95_tick_seconds=",quantile(times,0.95),
            " observation_seconds=",phases[1]," planning_seconds=",phases[2]," exchange_seconds=",phases[3]," closing_seconds=",phases[4],
            " dealer_optimization_seconds=",optimization," dealer_reconciliation_seconds=",reconciliation,
            " fills=",runtime.market.fill_count," cached_bytes=",Base.summarysize([d.cache for d in runtime.dealers]),
            " retained_runtime_bytes=",Base.summarysize(runtime)," process_peak_rss_bytes=",peak,
            " cache_hits=",sum(d.cache.hits for d in runtime.dealers)," cache_misses=",sum(d.cache.misses for d in runtime.dealers))
        println("Measured-rate extrapolation to ",43201," decisions: ",elapsed.time/length(times)*43201,
            " seconds, plus initialization. This is not a completed long run; cache locality can change.")
        flush(stdout)
    end
end
if abspath(PROGRAM_FILE)==(@__FILE__)
    length(ARGS)<=2 || error("use [ticks] [seed]")
    benchmark_specialist(isempty(ARGS) ? 120 : parse(Int,ARGS[1]),length(ARGS)<2 ? nothing : parse(Int,ARGS[2]))
end
