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

@testset "Agent performance is reconstructed read-only from fills and reference marks" begin
    marks=reshape([100.0,110.0,90.0],1,3)
    fills=[(time=0,asset=1,quantity=2.0,price=100.0,buyer=:a,seller=:b,buyer_fee=1.0,seller_fee=2.0),
        (time=1,asset=1,quantity=1.0,price=110.0,buyer=:b,seller=:a,buyer_fee=1.5,seller_fee=0.5)]
    accounts=[(id=:a,cash=908.5,inventory=[1.0],limit=2.0),
        (id=:b,cash=86.5,inventory=[-1.0],limit=nothing),
        (id=:inactive,cash=25.0,inventory=[0.0],limit=200.0),
        (id=:zero_limit,cash=0.0,inventory=[0.0],limit=0.0),
        (id=:venue,cash=5.0,inventory=[0.0],limit=nothing)]
    before=unit_snapshot((fills,accounts,marks))
    metrics=F.agent_performance_metrics(fills,accounts,marks)
    @test isequal(unit_snapshot((fills,accounts,marks)),before)
    @test metrics.ids==[:a,:b,:inactive,:zero_limit]
    @test metrics.final_pnl==[-1.5,-3.5,0.0,0.0]
    @test vec(metrics.final_inventory)==[1.0,-1.0,0.0,0.0]
    @test metrics.average_inventory_ratio[1,1]≈2/3
    @test isnan(metrics.average_inventory_ratio[2,1]) && isnan(metrics.average_inventory_ratio[4,1])
    @test metrics.average_inventory_ratio[3,1]==0
    @test metrics.trades==[2,2,0,0]
    @test metrics.sharpe[1]≈-0.5/sqrt(390.25)
    @test all(isnan,metrics.sharpe[3:4])
    @test metrics.max_drawdown[1]≈20.0
    @test metrics.max_drawdown_percent[1]≈100*20/18.5
    @test metrics.max_drawdown[2]≈23.5 && isnan(metrics.max_drawdown_percent[2])
    @test metrics.max_drawdown_percent[3:4]==[0.0,0.0]
    @test sum(metrics.final_pnl)==-5.0  # All participant P&L sums to the venue's fee receipts.
    @test_throws ArgumentError F.agent_performance_metrics(reverse(fills),accounts,marks)
    @test_throws ArgumentError F.agent_performance_metrics(fills,accounts,zeros(1,3))
    # A fractional quantity tick stays physical, and one close cannot define sample volatility.
    fractional=[merge(first(fills),(quantity=0.5,))]
    small_accounts=[(id=:a,inventory=[0.5],limit=1.0),(id=:b,inventory=[-0.5],limit=1.0)]
    small=F.agent_performance_metrics(fractional,small_accounts,reshape([100.0],1,1);quantity_tick=0.5)
    @test small.final_pnl==[-1.0,-2.0]
    @test all(isnan,small.sharpe)
    @test vec(small.average_inventory_ratio)==[0.5,-0.5]
end

@testset "Asset performance preserves quote missingness and uses the public BBO midpoint" begin
    quotes=[F.Quote(100,102) F.Quote(98,104) F.Quote(99,NaN);
        F.Quote(9,11) F.Quote(11,10) F.Quote(-1,2)]
    marks=[100.0 104.0 100.0; NaN 10.0 10.0]
    metrics=F.asset_performance_metrics(quotes,marks)
    @test metrics.average_spread==[4.0,2.0]
    @test metrics.midpoint_rmse[1]≈sqrt(5.0)
    @test isnan(metrics.midpoint_rmse[2])
    @test metrics.valid_observations==[2,1] && metrics.rmse_observations==[2,0]
    @test_throws DimensionMismatch F.asset_performance_metrics(quotes,marks[:,1:2])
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
