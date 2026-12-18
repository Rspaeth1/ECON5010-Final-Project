using Random, TOML, Test
using FinalProject
const project_root = pwd()
include(joinpath(project_root, "scripts", "write_outputs.jl"))

module SensitivityCheck
    const FinalProject = Main.FinalProject
end

# Exercise missing subfolders independently without removing any existing user output.
mktempdir(joinpath(project_root, ".cache")) do folder
    settings = TOML.parsefile(joinpath(project_root, "configs", "baseline.toml"))
    settings["run"]["periods"] = 2
    config_file = joinpath(folder, "config.toml")
    open(config_file, "w") do io
        TOML.print(io, settings)
    end
    config = load_config(config_file)
    draws = draw_primitives(Xoshiro(config.seed), config)
    path = reference_path(config, draws; retain_trace = config.output.write_substep_csv)
    run = simulate(config, path, draws)
    @testset "Existing output roots create missing groups" begin
        for existing in ((), ("data",), ("figures",), ("data", "figures"))
            outdir = mkpath(joinpath(folder, "case_$(length(readdir(folder)))"))
            for group in existing
                mkpath(joinpath(outdir, group))
            end
            write(joinpath(outdir, "notes.txt"), "preserve these notes\n")
            write(joinpath(outdir, "manual.toml"), "preserve = true\n")
            @test isdir(joinpath(outdir, "data")) == ("data" in existing)
            @test isdir(joinpath(outdir, "figures")) == ("figures" in existing)
            write_outputs(outdir, read(config_file, String), config, path, run)
            @test isdir(joinpath(outdir, "data")) && isdir(joinpath(outdir, "figures"))
            @test count(name -> endswith(name, ".csv"), readdir(joinpath(outdir, "data"))) ==
                (config.output.write_substep_csv ? 15 : 13)
            @test count(name -> endswith(name, ".png"), readdir(joinpath(outdir, "figures"))) == 6
            @test all(isfile(joinpath(outdir, name)) for name in ("config.toml", "Project.toml", "Manifest.toml", "summary.txt"))
            @test read(joinpath(outdir, "notes.txt"), String) == "preserve these notes\n"
            @test read(joinpath(outdir, "manual.toml"), String) == "preserve = true\n"
        end
    end
    @testset "Sensitivity creates missing parents and unique run folders" begin
        parent = joinpath(folder, "missing_sensitivity_parent", "outputs")
        @test !ispath(dirname(parent)) && !ispath(parent)
        for runs in 1:2
            empty!(ARGS)
            append!(ARGS, [config_file, joinpath(project_root, "configs", "sensitivity.toml"), parent])
            Base.include(SensitivityCheck, joinpath(project_root, "scripts", "run_sensitivity.jl"))
            @test isdir(parent)
            directories = readdir(parent; join = true)
            @test length(directories) == runs
            for outdir in directories
                @test isfile(joinpath(outdir, "data", "summary.csv"))
                @test countlines(joinpath(outdir, "data", "summary.csv")) == 7
                @test all(isfile(joinpath(outdir, "case_" * lpad(string(index), 4, '0'), "config.toml")) for index in 1:6)
            end
        end
    end
end
