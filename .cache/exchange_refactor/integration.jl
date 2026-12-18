using Random, TOML, Test
project_root=pwd()
include(joinpath(project_root,"src/main/FinalProject.jl"))
using .FinalProject
include(joinpath(project_root,"scripts/write_outputs.jl"))
root=mktempdir(mkpath(joinpath(project_root,".cache/exchange_refactor/integration"));cleanup=false)
@testset "Real experiment exports and unit isolation" begin
    saved=Dict{String,Any}()
    for (name,R,trace) in (("baseline.toml",1440.0,false),("baseline.toml",525600.0,true),("single_pair.toml",1440.0,false),("retention.toml",1440.0,false))
        settings=TOML.parsefile(joinpath(project_root,"configs",name))
        settings["run"]["periods"]=3
        settings["time"]["reporting_horizon_ticks"]=R
        get!(settings,"output",Dict{String,Any}())["write_substep_csv"]=trace
        config=load_config(settings)
        event=FinalProject.MarketEvent(1,0.5,1,2,0.02)
        data=prepare_reference_data(config;directory=joinpath(root,"reference_data"),events=[event],retain_trace=trace)
        path=data.dataset.path
        flow=draw_trading_inputs(config)
        result=simulate(config,path,flow)
        text="# exact source text\n"*sprint(TOML.print,settings)
        directory=joinpath(root,first(splitext(name))*"_"*string(Int(R)))
        write_outputs(directory,text,config,path,result)
        @test read(joinpath(directory,"config.toml"),String)==text
        @test isdir(joinpath(directory,"data")) && isdir(joinpath(directory,"figures"))
        @test length(readdir(joinpath(directory,"figures")))==6
        @test isfile(joinpath(directory,"reference_provenance.toml")) && isfile(joinpath(directory,"flow_provenance.toml"))
        @test isfile(joinpath(directory,"data/orders_terminal.csv"))
        @test occursin("indicative_midpoint",first(readlines(joinpath(directory,"data/public_quotes.csv"))))
        @test occursin("unlimited",read(joinpath(directory,"data/account_constraints_terminal.csv"),String))
        @test isfile(joinpath(directory,"data/variance_substeps.csv"))==trace
        @test FinalProject.comparison_metrics(config,path,result).price_rmse >= 0
        resolved=load_config(joinpath(directory,"resolved_config.toml"))
        @test resolved.time.parameter_horizon_ticks==1.0 && resolved.time.reporting_horizon_ticks==R
        for file in ("reference_prices.csv","market_reference.csv","factor_variance.csv","pair_spreads.csv","variance_substeps.csv")
            isfile(joinpath(directory,"data",file)) || continue
            rows=split.(readlines(joinpath(directory,"data",file)),',')
            headers=first(rows)
            for (column,header) in enumerate(headers)
                endswith(header,"_per_horizon") || continue
                raw=findfirst(==(replace(header,"_per_horizon"=>"")),headers)
                @test !isnothing(raw)
                for row in rows[2:end]
                    @test parse(Float64,row[column])==parse(Float64,row[raw])*R
                end
            end
        end
        saved[name*string(R)]=(directory,path,result)
        println("Checked ",name," reporting=",R," fills=",result.fill_count," live=",length(result.terminal_orders))
    end
    a=saved["baseline.toml1440.0"]; b=saved["baseline.toml525600.0"]
    @test a[2].reference_prices==b[2].reference_prices
    @test a[3].fills==b[3].fills
    @test a[3].indicative_midpoints==b[3].indicative_midpoints
    @test isequal(a[3].closing_quotes,b[3].closing_quotes)
end
@testset "Grid limits and absent executable liquidity remain explicit in exports" begin
    settings=TOML.parsefile("configs/baseline.toml")
    settings["run"]["periods"]=0
    settings["book"]["quantity_tick"]=0.5
    settings["dealer"]["limit"]=2.4
    settings["flow"]["informed_enabled"]=false
    settings["flow"]["liquidity_min_size"]=3.0
    settings["flow"]["liquidity_max_size"]=3.0
    config=load_config(settings)
    path=reference_path(config,draw_primitives(Xoshiro(3),config))
    sample=draw_trading_inputs(config)
    flow=FinalProject.TradingInputs(sample.arrivals,trues(size(sample.directions)),sample.sizes,sample.latency_seed,sample.root_seed,sample.identity,"all-buy export check")
    result=simulate(config,path,flow)
    directory=joinpath(root,"fractional_grid")
    write_outputs(directory,sprint(TOML.print,settings),config,path,result)
    rows=split.(readlines(joinpath(directory,"data/price_and_inventory_diagnostics.csv")),',')
    for row in rows[2:end]
        @test parse(Float64,last(row))==2.0
        @test parse(Int,row[end-1])==1
    end
    @test all(result.dealer_inventory .== -2.0)
    @test length(readdir(joinpath(directory,"figures")))==6
    settings["dealer"]["quote_quantity"]=0.0
    quiet=load_config(settings)
    empty_run=simulate(quiet,path,draw_trading_inputs(quiet))
    @test all(bbo -> isnan(bbo.bid) && isnan(bbo.ask),empty_run.closing_quotes)
    @test all(iszero,empty_run.bid_quantities) && all(iszero,empty_run.ask_quantities)
    @test all(mid -> isfinite(mid) && mid>0,empty_run.indicative_midpoints)
    @test isnan(FinalProject.comparison_metrics(quiet,path,empty_run).executable_price_rmse)
    quotes=joinpath(root,"empty_quotes")
    mkpath(quotes)
    write_public_quotes(quotes,empty_run)
    for row in split.(readlines(joinpath(quotes,"public_quotes.csv")),',')[2:end]
        @test row[3:8]==["NaN","NaN","0.0","0.0","false","false"]
    end
end
println("Artifacts: ",root)
