using TOML, Test
const root = pwd()

# Use the actual entry script with a relative path whose output root and two ancestors are absent.
mktempdir(joinpath(root, ".cache")) do folder
    settings = TOML.parsefile(joinpath(root, "configs", "baseline.toml"))
    settings["run"]["periods"] = 2
    file = joinpath(folder, "input.toml")
    open(file, "w") do io
        TOML.print(io, settings)
    end
    destination = relpath(joinpath(folder, "missing_parent", "outputs", "run"), root)
    @test !ispath(destination)
    @test !ispath(dirname(destination))
    @test !ispath(dirname(dirname(destination)))
    empty!(ARGS)
    append!(ARGS, [file, destination])
    Base.include(Main, joinpath(root, "final_project.jl"))
    @testset "Main runner creates all missing output directories" begin
        @test isdir(destination)
        @test isdir(joinpath(destination, "data"))
        @test isdir(joinpath(destination, "figures"))
        @test isfile(joinpath(destination, "data", "fill_ledger.csv"))
        @test isfile(joinpath(destination, "figures", "market_prices.png"))
        @test all(isfile(joinpath(destination, name)) for name in ("config.toml", "Project.toml", "Manifest.toml", "summary.txt"))
        @test isempty(filter(name -> endswith(name, ".png") || endswith(name, ".csv"), readdir(destination)))
    end
end
