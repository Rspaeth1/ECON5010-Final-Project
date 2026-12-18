using Test, Random, TOML
project_root=pwd()
include(joinpath(project_root,"src/main/FinalProject.jl"))
using .FinalProject
include(joinpath(project_root,"scripts/write_outputs.jl"))
include(joinpath(project_root,"scripts/add_performance_figures.jl"))
function state_bytes(state)
    io=IOBuffer()
    FinalProject.serialize(io,state)
    return take!(io)
end
@testset "Normal exports and saved-ledger performance reporting" begin
    settings=TOML.parsefile("configs/baseline.toml")
    settings["run"]["periods"]=3
    config=load_config(settings)
    path=reference_path(config,draw_primitives(Xoshiro(config.seed),config))
    result=simulate(config,path)
    before=state_bytes(result.continuation)
    root=mktempdir(mkpath(".cache/performance_reporting/integration");cleanup=false)
    write_outputs(root,sprint(TOML.print,settings),config,path,result)
    @test length(readdir(joinpath(root,"figures")))==8
    @test state_bytes(result.continuation)==before
    loaded=read_performance_inputs(root)
    @test loaded.reference_prices==path.reference_prices
    @test isequal(loaded.quotes,result.closing_quotes)
    direct=FinalProject.agent_performance_metrics(result.fills,result.accounts,path.reference_prices;quantity_tick=config.quantity_tick)
    replay=FinalProject.agent_performance_metrics(loaded.fills,loaded.accounts,loaded.reference_prices;quantity_tick=config.quantity_tick)
    @test isequal(direct,replay)
    @test sum(direct.trades)==2length(result.fills)
    @test sum(direct.final_pnl)≈-last(result.venue_cash) atol=1e-8
    only_figures=joinpath(root,"additional_only")
    write_performance_figures(only_figures,loaded.reference_prices,loaded.quotes,loaded.accounts,loaded.fills;quantity_tick=config.quantity_tick)
    @test Set(readdir(only_figures))==Set(["agent_performance.png","asset_performance.png"])
    for name in readdir(only_figures)
        @test read(joinpath(only_figures,name))[1:8]==UInt8[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]
    end
    csv=joinpath(root,"quoted.csv")
    values=["comma,name","quote\"name","multi\nline","unicode α"]
    open(csv,"w") do io
        write_row(io,"name","value")
        foreach(value->write_row(io,value,3),values)
    end
    read_values=String[]
    foreach_report_csv(csv) do row,header
        push!(read_values,row[header["name"]])
        @test row[header["value"]]=="3"
    end
    @test read_values==values
    println("Integrated reporting artifacts: ",root)
end
