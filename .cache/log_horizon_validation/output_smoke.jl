using Random, TOML, Test
project_root = pwd()
include(joinpath(project_root, "src", "main", "FinalProject.jl"))
using .FinalProject

# Observe real plot series while still exercising the unchanged on-disk panel saver.
function observe_saver(expression)
    if expression isa Expr && expression.head === :function && expression.args[1] isa Expr &&
        expression.args[1].head === :call && expression.args[1].args[1] === :save_panels
        expression.args[1].args[1] = :save_panels_to_disk
    end
    return expression
end
Base.include(observe_saver, Main, joinpath(project_root, "scripts", "write_outputs.jl"))
const observed_panels = Dict{String,Any}()
function save_panels(outdir, filename, panels)
    observed_panels[filename] = panels
    save_panels_to_disk(outdir, filename, panels)
end

function read_csv(file)
    rows = split.(readlines(file), ',')
    return first(rows), rows[2:end]
end

parent = mkpath(joinpath(project_root, ".cache", "log_horizon_validation", "exports"))
destination = mktempdir(parent; prefix = "smoke-", cleanup = false)
records = Dict{String,Any}()
@testset "Real CSV, figure, and metadata exports" begin
    for filename in ("baseline.toml", "single_pair.toml", "retention.toml"), daily in (true, false)
        daily || filename == "baseline.toml" || continue
        settings = TOML.parsefile(joinpath(project_root, "configs", filename))
        settings["run"]["periods"] = 3
        settings["time"]["reporting_horizon_ticks"] = daily ? 1440.0 : 525600.0
        get!(settings, "output", Dict{String,Any}())["write_substep_csv"] = true
        config = load_config(settings)
        # Force individual marks so the output audit covers nonzero Q as well as C and B.
        events = [FinalProject.MarketEvent(1, 0.25, 1, 2, 0.02), FinalProject.MarketEvent(2, 1.0, -1, 1, -0.01)]
        draws = draw_primitives(Xoshiro(config.seed), config; events)
        path = reference_path(config, draws; retain_trace = true)
        run = simulate(config, path, draws)
        name = first(splitext(filename)) * (daily ? "_day" : "_year")
        directory = joinpath(destination, "missing_parent", name)
        @test !ispath(directory)
        source = "# Exact submitted source text must survive export.\n" * sprint(TOML.print, settings)
        write_outputs(directory, source, config, path, run)
        @test isdir(joinpath(directory, "data")) && isdir(joinpath(directory, "figures"))
        @test read(joinpath(directory, "config.toml"), String) == source
        @test TOML.parsefile(joinpath(directory, "resolved_config.toml"))["time"]["parameter_horizon_ticks"] == 1.0
        replay = load_config(joinpath(directory, "resolved_config.toml"))
        @test replay.fundamentals.factors[1].variance.initial_variance == config.fundamentals.factors[1].variance.initial_variance
        metadata = TOML.parsefile(joinpath(directory, "unit_metadata.toml"))
        @test metadata["reporting_horizon_ticks"] == config.time.reporting_horizon_ticks
        @test metadata["regular_substep_seconds"] == (filename == "baseline.toml" ? 1.0 : 3.0)
        for filename in ("Project.toml", "Manifest.toml")
            @test read(joinpath(directory, filename)) == read(joinpath(project_root, filename))
        end
        files = ("reference_prices.csv", "market_reference.csv", "factor_variance.csv", "pair_spreads.csv", "variance_substeps.csv")
        base_counts = (8, 10, 8, 8, 10)
        rate_indices = ((5, 6, 7, 8), (4, 5, 6), (4,), (8,), (3, 4, 5, 6, 7))
        for (file, count, rates) in zip(files, base_counts, rate_indices)
            header, rows = read_csv(joinpath(directory, "data", file))
            @test length(header) == count + length(rates)
            @test all(endswith.(header[count+1:end], "_per_horizon"))
            for row in rows, (offset, index) in enumerate(rates)
                @test parse(Float64, row[count + offset]) == parse(Float64, row[index]) * config.time.reporting_horizon_ticks
            end
        end
        R = config.time.reporting_horizon_ticks
        variance_panels = observed_panels["factor_variances.png"]
        @test collect(variance_panels[1].series_list[1][:y]) == R .* path.factor_variances[1, :]
        @test occursin(reporting_horizon_label(config), variance_panels[1].subplots[1][:yaxis][:guide])
        market_panel = variance_panels[length(config.fundamentals.factors) + 1]
        @test collect(market_panel.series_list[1][:y]) == R .* path.market_diffusion_variance
        iv_panel = last(variance_panels)
        @test collect(iv_panel.series_list[1][:x]) == collect(1:config.periods)
        @test collect(iv_panel.series_list[1][:y]) == path.factor_integrated_variance[1, 2:end]
        @test collect(iv_panel.series_list[2][:y]) == path.factor_conditional_iv[1, 1:end-1]
        components = FinalProject.variance_contribution_series(path, config, 1)
        for (index, component) in enumerate((:baseline, :continuous, :jump, :brownian))
            panel = only(observed_panels["variance_contributions.png"])
            @test collect(panel.series_list[index][:y]) == R .* getproperty(components, component)
        end
        spread_panels = observed_panels["spreads_and_targets.png"]
        standard_deviation = spread_panels[length(config.pairs) + 1]
        @test collect(standard_deviation.series_list[1][:y]) == sqrt(R) .* sqrt.(path.market_diffusion_variance)
        @test length(readdir(joinpath(directory, "figures"))) == 6
        @test all(file -> filesize(joinpath(directory, "figures", file)) > 1000, readdir(joinpath(directory, "figures")))
        records[name] = directory
        println("Exported and checked ", name)
    end
    for file in readdir(joinpath(records["baseline_day"], "data"))
        header_a, rows_a = read_csv(joinpath(records["baseline_day"], "data", file))
        header_b, rows_b = read_csv(joinpath(records["baseline_year"], "data", file))
        @test header_a == header_b
        count = findfirst(endswith("_per_horizon"), header_a)
        raw_count = isnothing(count) ? length(header_a) : count - 1
        @test getindex.(rows_a, Ref(1:raw_count)) == getindex.(rows_b, Ref(1:raw_count))
    end
end
println("Smoke artifacts: ", destination)
