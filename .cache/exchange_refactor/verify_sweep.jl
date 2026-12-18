using Test, TOML
empty!(ARGS)
append!(ARGS,[".cache/exchange_refactor/short_source.toml","configs/sensitivity.toml",".cache/exchange_refactor/final_sweep"])
include(joinpath(pwd(),"scripts/run_sensitivity.jl"))
@testset "Actual sensitivity entry point and reusable data" begin
    @test !isdefined(Main,:Plots)
    @test all(id -> id.name != "Plots",keys(Base.loaded_modules))
    rows=split.(readlines(joinpath(outdir,"data/summary.csv")),',')
    @test length(rows)==7
    cache_column=findfirst(==("reference_cache_reused"),first(rows))
    @test count(row -> row[cache_column]=="true",rows[2:end])>=4
    for row in rows[2:end]
        directory=joinpath(outdir,first(row))
        for name in ("config.toml","resolved_config.toml","unit_metadata.toml","reference_provenance.toml","flow_provenance.toml")
            @test isfile(joinpath(directory,name))
        end
        source=TOML.parsefile(joinpath(directory,"config.toml"))
        resolved=TOML.parsefile(joinpath(directory,"resolved_config.toml"))
        units=TOML.parsefile(joinpath(directory,"unit_metadata.toml"))
        reference=TOML.parsefile(joinpath(directory,"reference_provenance.toml"))
        flow=TOML.parsefile(joinpath(directory,"flow_provenance.toml"))
        @test source["time"]["parameter_horizon_ticks"]==525600.0
        @test resolved["time"]["parameter_horizon_ticks"]==1.0
        @test units["reporting_horizon_ticks"]==1440.0
        @test units["regular_substep_seconds"]==1.0
        @test reference["resolved_dgp"]["periods"]==3
        @test reference["resolved_dgp"]["log_growth"]==resolved["fundamentals"]["log_growth"]
        @test flow["generating_law"]["distribution"]=="uniform"
        replay=load_config(joinpath(directory,"resolved_config.toml"))
        @test replay.periods==3
    end
end
println("Verified sensitivity artifacts: ",outdir)
