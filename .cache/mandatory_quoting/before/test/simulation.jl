# This custom policy records its frozen inputs and plans a target before passive fills can arrive.
mutable struct ProbeAgent <: F.TradingAgent
    id::Symbol
    seen::Vector{NamedTuple}
end
F.agent_group(::ProbeAgent) = :probe
F.agent_assets(::ProbeAgent, ::Int) = 1:1
F.agent_limit(::ProbeAgent) = 10.0
F.bootstrap_plan(agent::ProbeAgent, context::F.AgentContext) = F.materialize_plan(agent.id, [F.NewOrder(1, F.LimitOrder(1, 100.0))])
function F.agent_plan(agent::ProbeAgent, context::F.AgentContext)
    push!(agent.seen, (time = context.time, inventory = context.own.inventory, quotes = F.best_bid_ask(F.observed_book(context, 1))))
    return F.materialize_plan(agent.id, F.reconcile_inventory(context, 1, 2; market = true, tif = F.TICK()))
end

@testset "All plans precede execution and cannot adapt to intervening fills" begin
    config = dgp_fixture(periods = 0, mutate = settings -> begin
        settings["flow"]["informed_enabled"] = false
        settings["latency"]["mode"] = "fixed"
        settings["latency"]["group_order"] = ["dealer", "liquidity", "informed", "arbitrageur", "probe"]
    end)
    draws = draw_primitives(Xoshiro(2), config)
    path = reference_path(config, draws)
    flow = draw_trading_inputs(config)
    flow.sizes .= 1.0
    flow.directions .= false
    flow.concessions .= 1.0
    flow = F.TradingInputs(flow.arrivals,flow.directions,flow.sizes,flow.concessions,flow.latency_seed,flow.root_seed,flow.identity,"fixed one-unit timing fixture")
    first_agent = ProbeAgent(:probe, NamedTuple[])
    first = prepare_run(config, path, flow; additional_agents = [first_agent])
    bootstrap = only(order for order in values(first.books[1].active) if order.owner === :probe)
    @test bootstrap.time == -1 && bootstrap.rank == 0
    @test first.final_ranks == [5, 4, 4, 4]
    @test isempty(first_agent.seen)
    step!(first)
    @test length(first_agent.seen) == 1
    @test only(first_agent.seen).inventory[1] == 0
    @test F.market_account(first.market, :probe).inventory[1] == 3
    fixed = only(filter(plan -> plan.owner === :probe, first.last_plans))
    @test last(fixed.messages).order.signed_quantity == 2
    opposite_flow = F.TradingInputs(copy(flow.arrivals), .!flow.directions, copy(flow.sizes), copy(flow.concessions), flow.latency_seed, flow.root_seed, flow.identity, "opposite-direction timing fixture")
    second_agent = ProbeAgent(:probe, NamedTuple[])
    second = prepare_run(config, path, opposite_flow; additional_agents = [second_agent])
    step!(second)
    @test F.market_account(second.market, :probe).inventory[1] == 2
    @test unit_snapshot(only(filter(plan -> plan.owner === :probe, second.last_plans))) == unit_snapshot(fixed)
    @test !isnothing(first.last_close) && first.last_close.time == 0
    @test first.next_tick == 1 && step!(first) === nothing
    check_exchange(first.market, first.books)
    check_exchange(second.market, second.books)
end

@testset "Full simulation is composition of the same one-tick transition" begin
    config = dgp_fixture(periods = 5)
    draws = draw_primitives(Xoshiro(config.seed), config; events = [F.MarketEvent(1, 0.5, 1, 2, 0.02), F.MarketEvent(2, 3.0, -1, 1, -0.01)])
    path = reference_path(config, draws)
    flow = draw_trading_inputs(config; seed = draws.seed)
    full = simulate(config, path, flow)
    stepped = prepare_run(config, path, flow)
    initial_ids = Set(keys(stepped.books[1].active))
    for tick in 0:config.periods
        before = length(stepped.market.fills)
        transition = step!(stepped)
        @test transition.observation.time == tick
        @test transition.fill_count == length(stepped.market.fills) - before
        # Collecting an intermediate report leaves economic continuation state unchanged.
        state_before = [(order.id, order.quantity) for book in stepped.books for order in values(book.active)]
        policies_before = unit_snapshot(stepped.agents)
        publication_before = copy(stepped.published_midpoints)
        accounts_before = unit_snapshot(F.account_snapshots(stepped.market))
        snapshot = simulation_result(stepped)
        @test [(order.id, order.quantity) for book in stepped.books for order in values(book.active)] == state_before
        @test length(snapshot.observations) == tick + 1
        @test isequal(unit_snapshot(stepped.agents), policies_before)
        @test isequal(stepped.published_midpoints, publication_before)
        @test isequal(unit_snapshot(F.account_snapshots(stepped.market)), accounts_before)
        check_exchange(stepped.market, stepped.books)
    end
    result = simulation_result(stepped)
    @test isequal(unit_snapshot(full), unit_snapshot(result))
    @test isequal(unit_snapshot(full.continuation.agents), unit_snapshot(stepped.agents))
    @test isequal(full.continuation.published_midpoints, stepped.published_midpoints)
    @test full.continuation.next_tick == stepped.next_tick
    @test full.latency_schedule == result.latency_schedule
    @test full.observations.quotes === full.closing_quotes
    @test full.observations.indications === full.indicative_midpoints
    @test !isempty(initial_ids)
    @test !isempty(result.terminal_orders)
    @test any(policy -> occursin("inactive", policy.policy) && policy.messages == 0, result.policies)
    @test all(result.indicative_midpoints .> 0)
    for asset in 1:4
        tick=config.periods
        inventory = result.dealer_inventory[asset, tick+1]
        dealer = result.continuation.dealers[asset]
        expected = F.dealer_indication(dealer, F.canonical_ticks(inventory, config.quantity_tick), config.quantity_tick, config.price_tick)
        @test result.indicative_midpoints[asset,tick+1] == expected.midpoint
    end
    light = simulate(config, path, flow; collection = :light)
    @test isempty(light.observations) && size(light.closing_quotes,2) == 0
    @test unit_snapshot(light.accounts) == unit_snapshot(result.accounts)
    @test light.fill_count == result.fill_count
    @test isequal(unit_snapshot(light.continuation.agents), unit_snapshot(stepped.agents))
    @test light.terminal_orders == result.terminal_orders
    @test !hasproperty(light.continuation, :draws) && !hasproperty(light.continuation, :path)
    @test fieldnames(F.PrimitivePaths) == (:seed, :mesh, :events, :retention_marks, :factor_return_increments, :factor_variance_increments, :residual_increments, :provenance)
end

@testset "Dealer target ten is persistent desired total, with no level cap" begin
    config = dgp_fixture(periods = 0, mutate = settings -> begin
        settings["flow"]["liquidity_probability"] = 0.0
        settings["flow"]["informed_enabled"] = false
    end)
    draws = draw_primitives(Xoshiro(1), config)
    state = prepare_run(config, reference_path(config,draws), draws)
    bootstrap_ids = [order.id for order in values(state.books[1].active)]
    @test F.market_account(state.market, :dealer_1).open_bids[1] == 10
    @test F.market_account(state.market, :dealer_1).open_asks[1] == 10
    step!(state)
    @test Set(keys(state.books[1].active)) == Set(bootstrap_ids)
    @test F.market_account(state.market, :dealer_1).open_bids[1] == 10
    @test F.market_account(state.market, :arbitrageur).limit == 200
    @test isempty(state.market.fills)
    dealer = state.dealers[1]
    # Partial fills plus a changed desired quote can retain old favorable quantity and add a new price.
    old_bid = first(state.books[1].bids)
    F.submit_order!(state.market, :liquidity_1, 1, 1, 4, F.MarketOrder(-4), state.books[1])
    public_books = Tuple(F.public_snapshot(book) for book in state.books)
    own = F.own_snapshot(F.market_account(state.market, dealer.id), state.books)
    context = F.AgentContext(1, public_books, own, state.market.fees, (log_price_observation=log(105.0),paired_public_midpoint=105.0), Tuple(state.published_midpoints))
    plan = F.agent_plan(dealer, context)
    for message in plan.messages
        message.asset == 1 && F.execute_message!(state.market,state.books[1],dealer.id,1,2,4,message)
    end
    @test haskey(state.books[1].active, old_bid.id)
    @test length(F.price_levels(state.books[1],1)) == 2
    @test F.market_account(state.market,dealer.id).open_bids[1] == 10
end

@testset "Fractional quantity grid remains effective throughout the runtime" begin
    config=dgp_fixture(periods=0,mutate=settings->begin
        settings["book"]["quantity_tick"]=0.5
        settings["dealer"]["limit"]=2.4
        settings["flow"]["informed_enabled"]=false
        settings["flow"]["liquidity_min_size"]=3.0
        settings["flow"]["liquidity_max_size"]=3.0
    end)
    drivers=draw_primitives(Xoshiro(3),config)
    path=reference_path(config,drivers)
    sampled=draw_trading_inputs(config)
    flow=F.TradingInputs(sampled.arrivals,trues(size(sampled.directions)),sampled.sizes,fill(1.0,size(sampled.sizes)),sampled.latency_seed,sampled.root_seed,sampled.identity,"all-buy quantity-grid fixture")
    result=simulate(config,path,flow)
    @test all(result.dealer_inventory .== -2.0)
    @test F.market_account(result.continuation.market,:dealer_1).limit==4
    @test all(fill->isinteger(fill.quantity/0.5),result.fills)
    @test all(iszero,F.market_account(result.continuation.market,:liquidity_1).open_bids)
    @test F.market_account(result.continuation.market,:informed).limit==400
    check_exchange(result.continuation.market,result.continuation.books)
end
