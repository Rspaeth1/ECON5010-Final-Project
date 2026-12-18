@testset "Actual policy observation ownership and neutral exchange boundaries" begin
    config = dgp_fixture(periods = 1)
    draws = draw_primitives(Xoshiro(1),config)
    state = prepare_run(config,reference_path(config,draws),draws)
    for agent in state.agents
        context = F.agent_context(state,agent)
        check_private_boundary(context)
        @test !hasproperty(agent,:account) && !hasproperty(agent,:forecast_dealers)
        @test !hasproperty(context,:draws) && !hasproperty(context,:market)
        if agent isa F.Dealer
            @test propertynames(context.information)==(:log_price_observation,:paired_public_midpoint)
            @test context.information.log_price_observation==state.dealer_observations.current[agent.asset]
            @test all(isempty(F.visible_orders(context.books[i],1)) && isempty(F.visible_orders(context.books[i],-1)) for i in eachindex(context.books) if i!=agent.asset)
        elseif agent isa F.LiquidityTrader
            @test propertynames(context.information)==(:arrival,:direction,:size,:concession,:log_price_observation)
            @test context.information==(arrival=state.flow.arrivals[agent.asset,1],
                direction=state.flow.directions[agent.asset,1],size=state.flow.sizes[agent.asset,1],concession=state.flow.concessions[agent.asset,1],
                log_price_observation=state.liquidity_observations.current[agent.asset])
        elseif agent isa F.InformedTrader
            @test propertynames(context.information) == (:time,:event_id,:event_time,:jump_time,:midpoints)
        elseif agent isa F.Arbitrageur
            @test context.information===nothing
            @test agent.hedge_ratios==Tuple(pair.hedge_ratio for pair in config.pairs)
        end
    end
    @test all(agent -> !hasproperty(agent,:exit_dates), state.agents)
    @test fieldnames(F.OrderPlan) == (:owner,:messages)
    @test all(message -> !ismutabletype(typeof(message)), Iterators.flatten(plan.messages for plan in F.plan_tick!(state)))
end

@testset "DGP provenance, compatible data reuse and independent realized metadata" begin
    config = dgp_fixture(periods = 3)
    event = F.MarketEvent(1,0.5,1,2,0.02)
    draws = draw_primitives(Xoshiro(1),config; events=[event],retention_marks=trues(2,1))
    path = reference_path(config,draws)
    expected = copy(path.reference_prices)
    draws.events[1] = F.MarketEvent(1,0.5,-1,2,-0.02)
    draws.retention_marks .= false
    @test path.events[1] == event && all(path.retention_marks)
    @test path.reference_prices == expected
    @test path.provenance.forced_events && path.provenance.forced_retention
    controlled = F.controlled_primitives(draws,"documented altered equation fixture")
    @test controlled.provenance.controlled == "documented altered equation fixture"
    changed = unit_fixture_settings()
    changed["fundamentals"]["jump_rate"] *= 2
    @test_throws ArgumentError F.validate_reference_path(path,load_config(changed))
    @test_throws ArgumentError F.validate_draws(draws,load_config(changed))
    row_changed = unit_fixture_settings()
    reverse!(row_changed["fundamentals"]["factors"])
    @test_throws ArgumentError F.validate_reference_path(path,load_config(row_changed))
    @test_throws ArgumentError F.coarsen_primitives(controlled,load_config(row_changed))
    flow = draw_trading_inputs(config)
    changed_flow = unit_fixture_settings(); changed_flow["flow"]["liquidity_max_size"] = 4
    @test_throws ArgumentError F.validate_trading_inputs(flow,load_config(changed_flow))
    other_flow = draw_trading_inputs(config;seed=UInt64(99))
    @test flow.arrivals != other_flow.arrivals
    @test path.reference_prices == expected
    mktempdir() do directory
        F.write_flow_metadata(directory,flow)
        @test TOML.parsefile(joinpath(directory,"flow_provenance.toml"))["generating_law"]["distribution"] == "uniform"
        first = prepare_reference_data(config;directory)
        again = prepare_reference_data(config;directory)
        @test !first.reused && again.reused && first.file == again.file
        changed_agent = unit_fixture_settings()
        changed_agent["fundamentals"]["log_growth"] = 0.0
        changed_agent["fundamentals"]["max_substep"] = config.fundamentals.max_substep
        changed_agent["dealer"]["gamma"] *= 2
        changed_agent["time"]["reporting_horizon_ticks"] = 1440.0
        compatible = prepare_reference_data(load_config(changed_agent);directory)
        @test compatible.reused && compatible.file == first.file
        incompatible = prepare_reference_data(load_config(changed);directory)
        @test !incompatible.reused && incompatible.file != first.file
        forced = prepare_reference_data(config;directory,events=[event])
        @test forced.file != first.file && forced.dataset.path.provenance.forced_events
        # Same-law payloads copied under a wrong cache key must not relabel realized experiments.
        F.serialize(forced.file,first.dataset)
        repaired = @test_logs (:warn,r"Regenerating incompatible reference cache") prepare_reference_data(config;directory,events=[event])
        @test !repaired.reused && repaired.dataset.path.events == [event]
        @test repaired.dataset.path.provenance.forced_events
        F.serialize(first.file,repaired.dataset)
        ordinary = @test_logs (:warn,r"Regenerating incompatible reference cache") prepare_reference_data(config;directory)
        @test !ordinary.reused && !ordinary.dataset.path.provenance.forced_events
        traced = prepare_reference_data(config;directory,retain_trace=true)
        F.serialize(traced.file,ordinary.dataset)
        trace_repaired = @test_logs (:warn,r"Regenerating incompatible reference cache") prepare_reference_data(config;directory,retain_trace=true)
        @test !trace_repaired.reused && !isnothing(trace_repaired.dataset.path.trace)
        @test again.dataset.path.reference_prices == first.dataset.path.reference_prices
        @test isfile(replace(first.file,".bin"=>".toml"))
    end
end

# Policies may own mutable caches, but none may alias private runtime arrays or another policy/world.
function check_policy_cache(value, forbidden_arrays; root::Bool = false)
    forbidden = value isa Union{F.Market,F.Account,F.OrderBook,F.RestingOrder,F.PreparedRun,F.PrimitivePaths,F.ReferencePath,F.RuntimeReference,F.RunConfig,F.DealerObservationState,F.TradingInputs,F.ResearchDiagnostics} ||
        (!root && value isa F.TradingAgent)
    @test !forbidden
    forbidden && return
    value isa Union{Number,Symbol,AbstractString,Nothing} && return
    if value isa AbstractDict
        for (key,item) in value
            check_policy_cache(key,forbidden_arrays)
            check_policy_cache(item,forbidden_arrays)
        end
    elseif value isa AbstractArray
        @test all(array -> value !== array, forbidden_arrays)
        backing = parent(value)
        backing !== value && check_policy_cache(backing,forbidden_arrays)
        foreach(item -> check_policy_cache(item,forbidden_arrays),value)
    elseif value isa Tuple
        foreach(item -> check_policy_cache(item,forbidden_arrays),value)
    else
        for field in fieldnames(typeof(value))
            check_policy_cache(getfield(value,field),forbidden_arrays)
        end
    end
end
@testset "Policy caches have independent private ownership" begin
    config=dgp_fixture(periods=1)
    draws=draw_primitives(Xoshiro(1),config)
    runtime=prepare_run(config,reference_path(config,draws),draws)
    arrays=Any[runtime.reference.prices,runtime.flow.arrivals,runtime.flow.directions,runtime.flow.sizes]
    for account in runtime.market.accounts
        append!(arrays,(account.inventory,account.open_bids,account.open_asks))
    end
    for book in runtime.books
        append!(arrays,(book.bids,book.asks,book.pending))
    end
    for agent in runtime.agents
        check_policy_cache(agent,arrays;root=true)
    end
end
