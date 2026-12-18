using Test, Random, TOML
project_root=pwd()
include(joinpath(project_root,"src/main/FinalProject.jl"))
using .FinalProject
const F=FinalProject
include(joinpath(project_root,"scripts/write_outputs.jl"))
include(joinpath(project_root,"scripts/add_performance_figures.jl"))
struct ExtraLatencyAccount <: F.TradingAgent
    id::Symbol
end
F.agent_group(::ExtraLatencyAccount)=:extra
F.agent_assets(::ExtraLatencyAccount,::Int)=1:1
F.agent_limit(::ExtraLatencyAccount)=0.0
@testset "Per-tick rank exports use actual schedules and unequal asset counts" begin
    root=mktempdir(mkpath(".cache/tick_latency/integration");cleanup=false)
    for mode in ("random","fixed")
        settings=TOML.parsefile("configs/baseline.toml")
        settings["run"]["periods"]=5
        settings["latency"]["mode"]=mode
        settings["latency"]["seed"]=321
        settings["latency"]["group_order"]=["dealer","liquidity","informed","arbitrageur","extra"]
        config=load_config(settings)
        path=reference_path(config,draw_primitives(Xoshiro(config.seed),config))
        result=simulate(config,path;additional_agents=[ExtraLatencyAccount(:extra)])
        directory=joinpath(root,mode)
        if mode=="random"
            write_outputs(directory,sprint(TOML.print,settings),config,path,result)
            @test length(readdir(joinpath(directory,"figures")))==8
            @test occursin("Latency mode = random",read(joinpath(directory,"summary.txt"),String))
        else
            mkpath(joinpath(directory,"data"))
            write_private_trading(joinpath(directory,"data"),result,length(config.dealers))
        end
        grouped=Dict{Tuple{Int,Int},Vector{Int}}()
        foreach_report_csv(joinpath(directory,"data/latency_ranks.csv")) do row,header
            @test length(header)==5 && haskey(header,"time")
            time,asset,rank=(parse(Int,row[header[key]]) for key in ("time","asset","rank"))
            id=Symbol(row[header["agent"]])
            history=result.latency_history
            participant=history.row_index[(asset,id)]
            column=history.fixed ? 1 : time+1
            @test history.ranks[asset][participant,column]==rank
            @test last(history.roster[asset][participant])==Symbol(row[header["group"]])
            push!(get!(grouped,(time,asset),Int[]),rank)
        end
        @test length(grouped)==24
        for time in 0:5,asset in 1:4
            @test sort(grouped[(time,asset)])==collect(1:(asset==1 ? 5 : 4))
        end
        @test all(matrix->size(matrix,2)==(mode=="random" ? 6 : 1),result.latency_history.ranks)
    end
    println("Integrated latency export artifacts: ",root)
end
