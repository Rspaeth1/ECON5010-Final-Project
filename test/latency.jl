# Compare assigned agent order without coupling the tests to rank-group vector layout.
function assigned_order(schedule, asset::Int)
    turns = [turn for batch in schedule for turn in batch if turn.asset == asset]
    sort!(turns;by=turn->turn.rank)
    return Tuple(turn.agent for turn in turns)
end

@testset "Uniform asset permutations and explicit latency overrides" begin
    roster = [[:a=>:dealer,:b=>:liquidity,:c=>:informed] for _ in 1:2]
    spec = F.LatencySpec(:random,[:dealer,:liquidity,:informed],Dict{Int,Vector{Symbol}}(),nothing)
    rng = Xoshiro(42)
    counts = [Dict{Tuple{Symbol,Symbol,Symbol},Int}() for _ in 1:2]
    agreements = 0
    for _ in 1:6000
        schedule = F.latency_schedule(spec,roster,rng)
        orders = [assigned_order(schedule,asset) for asset in 1:2]
        for asset in 1:2
            order = orders[asset]
            counts[asset][order] = get(counts[asset],order,0)+1
        end
        agreements += orders[1] == orders[2]
    end
    # Each of the six permutations has probability 1/6, independently across assets.
    @test all(count -> length(count)==6 && all(value -> 800 <= value <= 1200,values(count)),counts)
    @test 800 <= agreements <= 1200
    pinned = F.LatencySpec(:random,spec.group_order,Dict(1=>[:c,:b,:a]),nothing)
    first_rng, second_rng = Xoshiro(7), Xoshiro(7)
    for _ in 1:8
        regular = F.latency_schedule(spec,roster,first_rng)
        override = F.latency_schedule(pinned,roster,second_rng)
        @test assigned_order(override,1)==(:c,:b,:a)
        @test assigned_order(override,2)==assigned_order(regular,2)
    end
end

@testset "Random ranks refresh at every tick without reprioritizing live orders" begin
    config = dgp_fixture(periods=12,mutate=settings->begin
        settings["latency"]["mode"]="random"
        settings["latency"]["seed"]=123
        settings["flow"]["liquidity_probability"]=0.0
        settings["flow"]["informed_enabled"]=false
    end)
    draws = zero_brownian!(draw_primitives(Xoshiro(8),config;events=F.MarketEvent[]))
    path, flow = reference_path(config,draws), draw_trading_inputs(config)
    state = prepare_run(config,path,flow)
    @test isempty(state.schedule)  # No unused pre-bootstrap random assignment.
    initial = [(order.id,order.price,order.quantity,order.time,order.rank,order.sequence)
        for book in state.books for order in [book.bids;book.asks]]
    expected_rng = Xoshiro(config.latency.seed)
    orders = [Tuple[] for _ in state.books]
    for time in 0:config.periods
        expected = F.latency_schedule(config.latency,state.latency_history.roster,expected_rng)
        step!(state)
        @test state.schedule == expected
        @test [(order.id,order.price,order.quantity,order.time,order.rank,order.sequence)
            for book in state.books for order in [book.bids;book.asks]] == initial
        for asset in eachindex(state.books)
            push!(orders[asset],assigned_order(state.schedule,asset))
            @test sort(state.latency_history.ranks[asset][:,time+1])==collect(1:state.final_ranks[asset])
        end
    end
    @test all(order -> length(unique(order))>1,orders)
    @test isempty(state.market.fills)
    rng_before = unit_snapshot(state.latency_rng)
    simulation_result(state)
    @test unit_snapshot(state.latency_rng)==rng_before
    @test step!(state)===nothing && unit_snapshot(state.latency_rng)==rng_before
end

@testset "Latency mode and seed do not change reference or flow draws" begin
    settings=unit_fixture_settings()
    settings["run"]["periods"]=2
    settings["latency"]["mode"]="fixed"
    fixed=load_config(settings)
    settings["latency"]["mode"]="random"
    settings["latency"]["seed"]=4321
    random=load_config(settings)
    old_draws=draw_primitives(Xoshiro(11),fixed)
    new_draws=draw_primitives(Xoshiro(11),random)
    @test unit_snapshot(old_draws)==unit_snapshot(new_draws)
    @test isequal(unit_snapshot(reference_path(fixed,old_draws)),unit_snapshot(reference_path(random,new_draws)))
    @test unit_snapshot(draw_trading_inputs(fixed))==unit_snapshot(draw_trading_inputs(random))
end

@testset "Random scheduling preserves frozen plans and full-step-light reproducibility" begin
    config=dgp_fixture(periods=5,mutate=settings->begin
        settings["latency"]["mode"]="random"
        settings["latency"]["seed"]=9
        settings["flow"]["informed_enabled"]=false
    end)
    draws=draw_primitives(Xoshiro(2),config)
    path,flow=reference_path(config,draws),draw_trading_inputs(config)
    flow=F.TradingInputs(flow.arrivals,falses(size(flow.directions)),ones(size(flow.sizes)),fill(1.0,size(flow.sizes)),
        flow.latency_seed,flow.root_seed,flow.identity,"one-unit sell timing fixture")
    state=prepare_run(config,path,flow;additional_agents=[ProbeAgent(:probe,NamedTuple[])])
    step!(state)
    first_plan=only(plan for plan in state.last_plans if plan.owner===:probe)
    @test last(first_plan.messages).order.signed_quantity==2
    @test F.market_account(state.market,:probe).inventory[1]==3
    opposite=F.TradingInputs(flow.arrivals,.!flow.directions,flow.sizes,flow.concessions,flow.latency_seed,flow.root_seed,flow.identity,"one-unit buy timing fixture")
    other=prepare_run(config,path,opposite;additional_agents=[ProbeAgent(:probe,NamedTuple[])])
    step!(other)
    @test F.market_account(other.market,:probe).inventory[1]==2
    @test unit_snapshot(only(plan for plan in other.last_plans if plan.owner===:probe))==unit_snapshot(first_plan)
    @test state.schedule==other.schedule && state.final_ranks==[5,4,4,4]
    full=simulate(state)
    stepped=prepare_run(config,path,flow;additional_agents=[ProbeAgent(:probe,NamedTuple[])])
    for _ in 0:config.periods
        step!(stepped)
        rng_before=unit_snapshot(stepped.latency_rng)
        simulation_result(stepped)
        @test unit_snapshot(stepped.latency_rng)==rng_before
    end
    replay=simulation_result(stepped)
    @test isequal(unit_snapshot(full),unit_snapshot(replay))
    @test full.latency_history.ranks==replay.latency_history.ranks
    @test unit_snapshot(full.continuation.latency_rng)==unit_snapshot(stepped.latency_rng)
    light=simulate(config,path,flow;additional_agents=[ProbeAgent(:probe,NamedTuple[])],collection=:light)
    @test unit_snapshot(light.accounts)==unit_snapshot(full.accounts)
    @test light.terminal_orders==full.terminal_orders && light.fill_count==full.fill_count
    @test light.latency_schedule==full.latency_schedule
    @test all(isempty,light.latency_history.ranks)
    @test unit_snapshot(light.continuation.latency_rng)==unit_snapshot(stepped.latency_rng)
    @test size(full.latency_history.ranks[1])==(5,6)
    check_exchange(full.continuation.market,full.continuation.books)
end

@testset "IOC rollover expires after the newly randomized next rank one" begin
    roster=[[:a=>:dealer,:b=>:liquidity,:c=>:informed]]
    spec=F.LatencySpec(:random,[:dealer,:liquidity,:informed],Dict{Int,Vector{Symbol}}(),nothing)
    candidates=[let rng=Xoshiro(seed)
        (assigned_order(F.latency_schedule(spec,roster,rng),1),
            assigned_order(F.latency_schedule(spec,roster,rng),1))
    end for seed in 1:100]
    old_order,new_order=first(pair for pair in candidates if last(pair[1]) != first(pair[2]))
    owner,supplier=last(old_order),first(new_order)
    market,books=exchange_fixture(;n=1)
    id=send!(market,books,owner,F.MarketOrder(2;tif=F.IOC());rank=3,final=3)
    F.end_latency_step!(market,books[1],0,3,3)
    @test books[1].active[id].expiry==(1,1)
    @test books[1].active[id].rank==3
    send!(market,books,supplier,F.LimitOrder(-1,110);time=1,rank=1,final=3)
    F.end_latency_step!(market,books[1],1,1,3)
    @test F.market_account(market,owner).inventory[1]==1
    @test !haskey(books[1].active,id)
    @test F.market_account(market,owner).open_bids[1]==0
    check_exchange(market,books)
end
