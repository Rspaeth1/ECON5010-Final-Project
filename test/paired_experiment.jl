include(joinpath(@__DIR__,"..","scripts","paired_run.jl"))
include(joinpath(@__DIR__,"..","scripts","paper_metrics.jl"))

@testset "Paired experiment and paper denominators" begin
    source = TOML.parsefile(joinpath(@__DIR__,"..","configs","baseline.toml"))
    source["arbitrageur"]["diagnostic_interval"] = 5
    source["run"]["periods"] = 3
    on,off = experiment_settings(sprint(io->TOML.print(io,source)))
    @test on.config.arbitrageur.enabled && !off.config.arbitrageur.enabled
    @test on.config.arbitrageur.diagnostic_interval == 1
    @test on.config.seed == off.config.seed
    expected = TOML.parse(on.text)
    expected["arbitrageur"]["enabled"] = false
    @test TOML.parse(off.text) == expected
    @test isnothing(last(experiment_settings(off.text)))

    decision(t,z) = (time=t,current_observation_valid=true,skipped=false,reducing_only=false,
        converged=true,public_spread=z,spread_movement=0.0,inventory_1=0,inventory_2=0,
        target_1=2,target_2=-2,no_trade=false,selected_alpha=0.2,
        valuation_mark_1=100.0,valuation_mark_2=100.0,closing_inventory_1=2,closing_inventory_2=-2,
        iterations=1,bellman_residual=0.0,fixed_point_error_bound=0.0,boundary_overshoot=0.0)
    q = F.Quote(99.0,101.0)
    missing_side = F.Quote(99.0,NaN)
    rows = [decision(0,0.0),decision(1,-0.01),
            merge(decision(2,0.012),(closing_inventory_2=0,)),
            merge(decision(3,0.012),(no_trade=true,))]
    books = fill(q,2,4)
    books[1,3] = F.Quote(98.0,102.0)
    entries = paper_entries(rows,books,1,1.0,10.0)
    @test entries[3].ticks == entries[3].attempts == 2
    @test entries[3].target_pct == 20 && entries[3].filled_pct == 10
    @test entries[4].entry_pct == 0 && isnan(entries[4].target_pct)
    @test entries[4].avg_spread_1 == 4 && entries[4].avg_spread_2 == 2
    @test isnan(entries[1].entry_pct)
    @test_throws ErrorException paper_entries(rows[2:end],books,1,1.0,10.0)
    bad = [rows[1],merge(rows[2],(current_observation_valid=false,)),rows[3],
           merge(rows[4],(converged=false,))]
    @test all(r->r.ticks==0,paper_entries(bad,books,1,1.0,10.0))

    prices = fill(100.0,2,4)
    arm(qs,p) = (quotes=qs,inventory=fill(p,2,4),pnl=Dict(:arbitrageur=>p),
                 assets=F.asset_performance_metrics(qs,prices))
    other = fill(q,2,4)
    other[1,1] = missing_side
    books[2,1] = F.Quote(199.0,201.0) # excluded by a missing quote in the opposite run
    books[1,4] = missing_side
    books[1,2] = F.Quote(100.0,102.0)
    results = paper_comparison(on.config,prices,arm(other,0.0),arm(books,-2.0),rows)
    @test results.sample.common_closes == 2
    @test isapprox(results.outcomes[1].change,(1e4*log(1.01))^2/2)
    @test results.outcomes[2].change == 0
    @test results.outcomes[4].active == results.outcomes[4].inactive == 75
    @test results.outcomes[5].active == 8/3
    @test results.outcomes[7].change == 2
    @test results.outcomes[8].change == -2
    empty_result = paper_comparison(on.config,prices,arm(fill(missing_side,2,4),0.0),arm(books,0.0),rows)
    @test empty_result.sample.common_closes == 0
    @test isnan(empty_result.outcomes[3].change)
end
