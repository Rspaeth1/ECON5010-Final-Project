using .FinalProject: sample_plot_series

@testset "Variance contribution plots work without a substep history" begin
    config = dgp_fixture(periods = 3)
    events = [MarketEvent(1, 0.25, 1, 2, 0.02), MarketEvent(2, 1.0, -1, 3, -0.03),
        MarketEvent(3, 1.0, 1, 1, 0.01), MarketEvent(4, 3.0, 1, 1, 0.01)]
    draws = draw_primitives(Xoshiro(11), config; events)
    compact, audited = reference_path(config, draws), reference_path(config, draws; retain_trace = true)
    public = searchsortedfirst.(Ref(draws.mesh), Float64.(simulation_timestamps(config)))
    for factor in eachindex(config.fundamentals.factors)
        compact_series = FinalProject.variance_contribution_series(compact, config, factor)
        audit_series = FinalProject.variance_contribution_series(audited, config, factor)
        @test collect(compact_series.times) == audit_series.times[public]
        for component in (:baseline, :continuous, :jump, :brownian)
            @test getproperty(compact_series, component) == getproperty(audit_series, component)[public]
        end
        @test compact_series.baseline + compact_series.continuous + compact_series.jump + compact_series.brownian ≈
            compact.factor_variances[factor, :]
    end
end

@testset "Display sampling preserves extrema and gaps" begin
    times = collect(0:999)
    values = zeros(1000)
    values[137], values[284], values[661], values[930] = 9.0, -7.0, 13.0, -11.0
    x, y = sample_plot_series(times, values, 40)
    @test length(x) == length(y) <= 40
    @test issorted(x) && allunique(x)
    @test first(x) == first(times) && last(x) == last(times)
    @test all(time -> time in x, [136, 283, 660, 929])
    @test extrema(y) == extrema(values)
    @test collect(y) == values[x .+ 1]
    @test sample_plot_series(times, values, 0) === (times, values)
    @test sample_plot_series(times, values, 1000) === (times, values)
    @test_throws ArgumentError sample_plot_series(times, values, 3)
    @test_throws DimensionMismatch sample_plot_series(times[2:end], values, 40)

    values[80:85] .= NaN
    values[501:900] .= NaN
    x, y = sample_plot_series(times, values, 40)
    @test all(time -> time in x, [78, 79, 84, 85, 499, 500, 899, 900])
    @test all(index -> isequal(y[index], values[x[index] + 1]), eachindex(x))
    @test any(isnan, y)
    @test sample_plot_series(Int[], Float64[], 40) == (Int[], Float64[])
    # Excess missing-data boundaries are retained even when the display budget is very small.
    alternating = [isodd(index) ? NaN : 1.0 for index in 1:1000]
    @test length(first(sample_plot_series(times, alternating, 4))) == 1000
end

@testset "Output settings do not change simulation inputs" begin
    defaults = dgp_fixture(periods = 3, mutate = settings -> delete!(settings, "output"))
    @test !defaults.output.write_substep_csv
    @test defaults.output.plot_max_points == 5000
    full = dgp_fixture(periods = 3, mutate = settings ->
        (settings["output"] = Dict("write_substep_csv" => true, "plot_max_points" => 0)))
    @test full.output.write_substep_csv && iszero(full.output.plot_max_points)
    draws = draw_primitives(Xoshiro(defaults.seed), defaults)
    full_draws = draw_primitives(Xoshiro(full.seed), full)
    @test reference_path(full, full_draws).trace === nothing  # Storage is an explicit caller choice.
    @test draws.factor_return_increments == full_draws.factor_return_increments
    @test draws.factor_variance_increments == full_draws.factor_variance_increments
    @test reference_path(defaults, draws).reference_prices == reference_path(full, full_draws).reference_prices
    for output in (Dict("write_substep_csv" => "false"), Dict("plot_max_points" => 3),
                   Dict("plot_max_points" => -1), Dict("plot_max_points" => true))
        @test_throws ArgumentError dgp_fixture(mutate = settings -> (settings["output"] = output))
    end
end
