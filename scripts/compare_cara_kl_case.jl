# Run one isolated source snapshot. The stage changes agents only; latent-path hashes must match.
# Usage: julia --project=. scripts/compare_cara_kl_case.jl SOURCE_ROOT STAGE OUTPUT [PERIODS] [FROZEN_CONFIG]
using TOML,Random,Serialization,SHA
const case_source=abspath(ARGS[1]);const case_stage=ARGS[2];const case_output=abspath(ARGS[3])
include(joinpath(case_source,"src/main/FinalProject.jl"))
using .FinalProject
const F=FinalProject
# A comparison can load an older simulator that predates shared node settings.
include(joinpath(@__DIR__,"..","src","main","dp_nodes.jl"))
function comparison_rows(file,rows)
    open(file,"w") do io
        isempty(rows)&&return
        names=keys(first(rows));println(io,join(names,','))
        for row in rows
            println(io,join((getproperty(row,n) for n in names),','))
        end
    end
end
function compare_case()
    config_file=length(ARGS)>=5 ? abspath(ARGS[5]) : joinpath(case_source,"configs/baseline.toml")
    s=read_settings(config_file);s["run"]["periods"]=length(ARGS)>3 ? parse(Int,ARGS[4]) : 240
    s["dealer"]["model"]["diagnostic_interval"]=1
    if case_stage!="previous"
        pop!(s["dealer"]["model"],"wealth_nodes",nothing);pop!(s["dealer"]["model"],"utility_epsilon",nothing)
        get!(s,"arbitrageur",Dict{String,Any}())["enabled"]=case_stage=="complete"
        s["dealer"]["model"]["minimum_fee_spread"]=case_stage!="cara_only"
        s["flow"]["valuation_model"]=case_stage in ("revised_liquidity","complete") ? "fundamental" : "public_midpoint"
        s["flow"]["observation_std"]=case_stage in ("revised_liquidity","complete") ? .005 : 0.0
        pop!(s["flow"],"price_tolerance_rate",nothing)
        s["flow"]["liquidity_tolerance_mean"]=case_stage in ("revised_liquidity","complete") ? .01 : .001
    end
    c=load_config(s);mkpath(joinpath(case_output,"data"));mkpath(joinpath(case_output,"figures"))
    println("Running stage=",case_stage," periods=",c.periods," seed=",c.seed);flush(stdout)
    gen=@timed reference_path(c,draw_primitives(Xoshiro(c.seed),c));path=gen.value;flow=draw_trading_inputs(c)
    identity=Dict("stage"=>case_stage,"periods"=>c.periods,"seed"=>c.seed,
        "latent_path_sha256"=>bytes2hex(sha256(reinterpret(UInt8,vec(path.reference_prices)))),
        "arrival_direction_size_sha256"=>bytes2hex(sha256(string(flow.arrivals,flow.directions,flow.sizes))),
        "generation_seconds"=>gen.time)
    init=@timed prepare_run(c,path,flow)
    sim=@timed simulate(init.value;progress=true,progress_interval=20.0);run=sim.value
    metrics=F.agent_performance_metrics(run.fills,run.accounts,path.reference_prices;quantity_tick=c.quantity_tick)
    agent_rows=NamedTuple[]
    for (i,id) in enumerate(metrics.ids)
        fees=sum(f.buyer===id ? f.buyer_fee : f.seller===id ? f.seller_fee : 0.0 for f in run.fills;init=0.0)
        push!(agent_rows,(agent=id,net_pnl=metrics.final_pnl[i],gross_pnl=metrics.final_pnl[i]+fees,fees=fees,
            sharpe=metrics.sharpe[i],fills=metrics.trades[i]))
    end
    identity["initialization_seconds"]=init.time;identity["initialization_allocated_bytes"]=init.bytes
    identity["simulation_seconds"]=sim.time;identity["simulation_allocated_bytes"]=sim.bytes
    identity["fill_count"]=run.fill_count;identity["retained_runtime_bytes"]=Base.summarysize(run.continuation)
    decisions=run.continuation.diagnostics.dealers
    comparison_rows(joinpath(case_output,"data/agents.csv"),agent_rows)
    comparison_rows(joinpath(case_output,"data/dealer_decisions.csv"),decisions)
    if isdefined(F,:research_performance)
        summary=F.research_performance(run,path,c)
        for name in keys(summary)
            comparison_rows(joinpath(case_output,"data/research_$(name).csv"),getproperty(summary,name))
        end
        comparison_rows(joinpath(case_output,"data/arbitrageur_realizations.csv"),F.arbitrageur_realizations(run))
        comparison_rows(joinpath(case_output,"data/dealer_realizations.csv"),F.dealer_realizations(run))
        serialize(joinpath(case_output,"data/completed_run.bin"),(settings=s,config=c,path=path,run=run))
    end
    # Plain arrays/records can be compared across source versions without deserializing policy structs.
    serialize(joinpath(case_output,"data/comparison.bin"),(inventory=run.dealer_inventory,
        bid=getfield.(run.closing_quotes,Ref(:bid)),ask=getfield.(run.closing_quotes,Ref(:ask)),
        reference=path.reference_prices,spreads=path.spreads,agents=agent_rows,decisions=decisions,
        bid_quantities=run.bid_quantities,ask_quantities=run.ask_quantities,
        fills=[NamedTuple{fieldnames(typeof(f))}(Tuple(getfield(f,n) for n in fieldnames(typeof(f)))) for f in run.fills]))
    open(joinpath(case_output,"run_identity.toml"),"w") do io TOML.print(io,identity;sorted=true) end
    open(joinpath(case_output,"config.toml"),"w") do io TOML.print(io,s;sorted=true) end
    println("Completed stage=",case_stage," timing=",identity);flush(stdout)
end
compare_case()
