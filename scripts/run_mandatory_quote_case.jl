# Run either source snapshot on one frozen baseline input set, retaining comparison data outside policies.
# Usage: ... SOURCE_ROOT OUTPUT_ROOT COMMON_INPUTS [--config CONFIG_FILE] [SMOKE_TICKS]
using TOML, Serialization, SHA
(length(ARGS) in (3,4) || length(ARGS) in (5,6) && ARGS[4]=="--config") ||
    error("use SOURCE_ROOT OUTPUT_ROOT COMMON_INPUTS [--config CONFIG_FILE] [SMOKE_TICKS]")
const project_root=abspath(ARGS[1])
const case_output=abspath(ARGS[2])
const common_file=abspath(ARGS[3])
const config_file=length(ARGS)>=5 ? abspath(ARGS[5]) : joinpath(project_root,"configs","baseline.toml")
const smoke_ticks=length(ARGS)==4 ? parse(Int,ARGS[4]) : length(ARGS)==6 ? parse(Int,ARGS[6]) : nothing
include(joinpath(project_root,"src","main","FinalProject.jl"))
using .FinalProject
const F=FinalProject
include(joinpath(@__DIR__,"..","src","main","dp_nodes.jl"))

function run_comparison_case()
    text=read(config_file,String)
    settings=TOML.parse(text)
    if haskey(settings,"dp_nodes_file") || !isnothing(smoke_ticks)
        resolve_dp_nodes!(settings,dirname(config_file))
        isnothing(smoke_ticks) || (settings["run"]["periods"]=smoke_ticks)
        text=sprint(io->TOML.print(io,settings;sorted=true))
    end
    config=load_config(settings)
    config_hash=bytes2hex(sha256(text))
    mkpath(dirname(common_file));mkpath(case_output);mkpath(joinpath(case_output,"data"))
    println("Source=",project_root," cache_version=",F.DEALER_CONTINUATION_VERSION,
        " periods=",config.periods," seed=",config.seed," H=",config.dealer_horizon," latency=",config.latency.mode)
    println("Preparing identical reference/flow inputs...");flush(stdout)
    if isfile(common_file)
        common=deserialize(common_file)
        common.config_hash==config_hash || error("comparison configuration changed")
    else
        reference=prepare_reference_data(config;directory=joinpath(dirname(common_file),"reference_data"))
        common=(config_hash=config_hash,path=reference.dataset.path,flow=draw_trading_inputs(config))
        serialize(common_file,common)
    end
    F.validate_reference_path(common.path,config);F.validate_trading_inputs(common.flow,config)
    input_hash=bytes2hex(sha256(read(common_file)))
    println("Common input SHA256=",input_hash,"; initializing specialists...");flush(stdout)
    initialization=@timed prepare_run(config,common.path,common.flow)
    runtime=initialization.value
    fields=(:bid,:ask,:expected_utility,:no_fill_value,:bid_marginal,:ask_marginal,
        :bid_fill_probability,:ask_fill_probability,:quote_grid_boundary,:quote_range_expansions,
        :inventory,:bid_threshold_conflict,:ask_threshold_conflict,:feasible_bid_quantity,:feasible_ask_quantity)
    decisions=fill(NaN,length(fields),length(config.dealers),config.periods+1)
    resting_bids=zeros(length(config.dealers),config.periods+1)
    resting_asks=similar(resting_bids)
    monitor=F.SimulationProgress(config.periods+1;report_interval=30.0)
    println("Running public decisions; initialization seconds=",initialization.time);flush(stdout)
    elapsed=@elapsed while runtime.next_tick<=config.periods
        started=time_ns()
        step!(runtime)
        column=runtime.next_tick
        for (asset,dealer) in enumerate(runtime.dealers), (row,name) in enumerate(fields)
            decisions[row,asset,column]=get(dealer.last_diagnostic,name,NaN)
        end
        for (asset,dealer) in enumerate(runtime.dealers)
            resting_bids[asset,column]=sum(order.quantity for order in runtime.books[asset].bids if order.owner==dealer.id;init=0)*config.quantity_tick
            resting_asks[asset,column]=sum(order.quantity for order in runtime.books[asset].asks if order.owner==dealer.id;init=0)*config.quantity_tick
        end
        last_report=monitor.last_report_seconds
        F.update_simulation_progress!(monitor,(time_ns()-started)/1e9)
        if monitor.last_report_seconds!=last_report
            println("Research monitor: inventories=",[F.market_account(runtime.market,d.id).inventory[d.asset] for d in runtime.dealers],
                " cache_hits=",sum(d.cache.hits for d in runtime.dealers)," cache_misses=",sum(d.cache.misses for d in runtime.dealers))
            flush(stdout)
        end
    end
    result=simulation_result(runtime)
    account_records=[NamedTuple{fieldnames(typeof(a))}(Tuple(getfield(a,name) for name in fieldnames(typeof(a)))) for a in result.accounts]
    fill_records=[NamedTuple{fieldnames(typeof(f))}(Tuple(getfield(f,name) for name in fieldnames(typeof(f)))) for f in result.fills]
    data=Dict("config_text"=>text,"config_hash"=>config_hash,"input_hash"=>input_hash,
        "cache_version"=>F.DEALER_CONTINUATION_VERSION,"periods"=>config.periods,"seed"=>config.seed,"config_file"=>config_file,
        "inventory_limits"=>[F.tick_count(d.limit,config.quantity_tick)*config.quantity_tick for d in config.dealers],
        "inventory"=>result.dealer_inventory,"bid"=>getfield.(result.closing_quotes,Ref(:bid)),
        "ask"=>getfield.(result.closing_quotes,Ref(:ask)),"indications"=>result.indicative_midpoints,
        "decision_fields"=>fields,"decisions"=>decisions,"accounts"=>account_records,"fills"=>fill_records,
        "dealer_resting_bid_quantity"=>resting_bids,"dealer_resting_ask_quantity"=>resting_asks,
        "agent_metrics"=>F.agent_performance_metrics(result.fills,result.accounts,common.path.reference_prices;quantity_tick=config.quantity_tick),
        "asset_metrics"=>F.asset_performance_metrics(result.closing_quotes,common.path.reference_prices),
        "initialization_seconds"=>initialization.time,"simulation_seconds"=>elapsed,
        "cache_hits"=>sum(d.cache.hits for d in runtime.dealers),"cache_misses"=>sum(d.cache.misses for d in runtime.dealers))
    serialize(joinpath(case_output,"data","comparison.bin"),data)
    open(joinpath(case_output,"run_identity.toml"),"w") do io
        TOML.print(io,Dict("source_root"=>project_root,"config_file"=>config_file,"config_sha256"=>config_hash,"input_sha256"=>input_hash,
            "cache_version"=>F.DEALER_CONTINUATION_VERSION,"periods"=>config.periods,"seed"=>config.seed,
            "initialization_seconds"=>initialization.time,"simulation_seconds"=>elapsed))
    end
    println("Simulation finished: seconds=",elapsed," fills=",result.fill_count,". Writing tables and figures...");flush(stdout)
    Base.include(Main,joinpath(project_root,"scripts","write_outputs.jl"))
    Base.invokelatest() do
        write_outputs(case_output,text,config,common.path,result)
    end
    open(joinpath(case_output,"data","dealer_cutoff_quotes.csv"),"w") do io
        println(io,"time,asset,",join(string.(fields),','))
        for column in axes(decisions,3),asset in axes(decisions,2)
            println(io,column-1,',',asset,',',join(view(decisions,:,asset,column),','))
        end
    end
    open(joinpath(case_output,"data","dealer_resting_liquidity.csv"),"w") do io
        println(io,"time,asset,bid_quantity,ask_quantity")
        for column in axes(resting_bids,2),asset in axes(resting_bids,1)
            println(io,column-1,',',asset,',',resting_bids[asset,column],',',resting_asks[asset,column])
        end
    end
    println("Completed comparison case: ",case_output);flush(stdout)
end
run_comparison_case()
