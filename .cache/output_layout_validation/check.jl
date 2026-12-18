using Random, TOML, Test
using FinalProject
const project_root = pwd()
const check_run_outputs = !("--sensitivity-only" in ARGS)

module PriorWriter
    const FinalProject = Main.FinalProject
    const project_root = Main.project_root
    using .FinalProject
    include(joinpath(project_root, ".cache", "output_layout_validation", "write_outputs.jl"))
end
include(joinpath(project_root, "scripts", "write_outputs.jl"))

module SensitivityCheck
    const FinalProject = Main.FinalProject
end

# Exercise real exports in short runs and compare their contents with the previous layout.
mktempdir(joinpath(project_root, ".cache")) do folder
    settings = TOML.parsefile(joinpath(project_root, "configs", "baseline.toml"))
    settings["run"]["periods"] = 2
    open(joinpath(folder, "input.toml"), "w") do io
        TOML.print(io, settings)
    end
    if check_run_outputs
    @testset "Run output grouping preserves data and metadata" begin
        for full in (false, true)
            settings["output"]["write_substep_csv"] = full
            config_file = joinpath(folder, "input.toml")
            open(config_file, "w") do io
                TOML.print(io, settings)
            end
            config = load_config(config_file)
            draws = draw_primitives(Xoshiro(config.seed), config)
            path = reference_path(config, draws; retain_trace = full)
            run = simulate(config, path, draws)
            original = joinpath(folder, "original_$(full)")
            current = joinpath(folder, "current_$(full)")
            text = read(config_file, String)
            PriorWriter.write_outputs(original, text, config, path, run)
            write_outputs(current, text, config, path, run)
            @test Set(readdir(current)) == Set(["data", "figures", "config.toml", "Project.toml", "Manifest.toml", "summary.txt"])
            csvs = filter(name -> endswith(name, ".csv"), readdir(original))
            pngs = filter(name -> endswith(name, ".png"), readdir(original))
            @test Set(readdir(joinpath(current, "data"))) == Set(csvs)
            @test Set(readdir(joinpath(current, "figures"))) == Set(pngs)
            @test length(csvs) == (full ? 15 : 13)
            @test length(pngs) == 6
            for name in csvs
                @test read(joinpath(current, "data", name)) == read(joinpath(original, name))
            end
            for name in ("config.toml", "Project.toml", "Manifest.toml", "summary.txt")
                @test read(joinpath(current, name)) == read(joinpath(original, name))
            end
            for name in pngs
                @test read(joinpath(current, "figures", name), 8) == UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
            end
            if !full
                # Existing optional exports stay untouched, with their grouped path named in the summary.
                stale = joinpath(current, "data", "variance_substeps.csv")
                write(stale, "previous run\n")
                write_outputs(current, text, config, path, run)
                @test read(stale, String) == "previous run\n"
                @test occursin(joinpath("data", "variance_substeps.csv") * " was not updated",
                    read(joinpath(current, "summary.txt"), String))
            end
        end
    end
    end
    @testset "Sensitivity CSV grouping preserves case configuration folders" begin
        empty!(ARGS)
        append!(ARGS, [joinpath(folder, "input.toml"), joinpath(project_root, "configs", "sensitivity.toml"),
            joinpath(folder, "sensitivity")])
        Base.include(SensitivityCheck, joinpath(project_root, "scripts", "run_sensitivity.jl"))
        outdir = only(readdir(joinpath(folder, "sensitivity"); join = true))
        @test isfile(joinpath(outdir, "data", "summary.csv"))
        @test !isfile(joinpath(outdir, "summary.csv"))
        @test countlines(joinpath(outdir, "data", "summary.csv")) == 7
        for index in 1:6
            @test isfile(joinpath(outdir, "case_" * lpad(string(index), 4, '0'), "config.toml"))
        end
    end
end
