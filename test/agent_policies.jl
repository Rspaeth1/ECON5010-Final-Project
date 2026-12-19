@testset "Informed holding period defaults, overrides and replay" begin
    settings = unit_fixture_settings()
    flow = settings["flow"]
    delete!(flow, "informed_hold_ticks")
    for lookahead in (0, 1, 3)
        flow["informed_lookahead"] = lookahead
        @test load_config(settings).flow.informed_hold_ticks == lookahead
    end
    flow["informed_hold_ticks"] = "lookahead"
    @test load_config(settings).flow.informed_hold_ticks == 3
    flow["informed_lookahead"] = 2
    for (value, expected) in (("lookahead", 2), (0, 0), (5, 5))
        flow["informed_hold_ticks"] = value
        config = load_config(settings)
        @test config.flow.informed_hold_ticks == expected
        resolved = F.resolved_settings(config, settings)
        @test resolved["flow"]["informed_hold_ticks"] === expected
        @test load_config(resolved).flow.informed_hold_ticks == expected
        @test flow["informed_hold_ticks"] == value
    end
    for bad in (-1, true, false, 1.5, "2", "unknown")
        flow["informed_hold_ticks"] = bad
        @test_throws ArgumentError load_config(settings)
    end
end

@testset "Informed signal uses exact post-event midpoints" begin
    config = dgp_fixture(periods = 2, mutate = settings -> (settings["fundamentals"]["log_growth"] = 0.01))
    event = F.MarketEvent(7, 0.5, 1, 2, 0.02)
    drivers = zero_brownian!(draw_primitives(Xoshiro(3), config; events = [event]))
    path = reference_path(config, drivers)
    signal = F.informed_jump_signal(path, 0, 1)
    @test signal.event_id == 7 && signal.event_time == 0.5
    @test collect(signal.midpoints) == exp.(path.event_records[1].asset_logs_after)
    @test collect(signal.midpoints) != path.reference_prices[:, 2]
    compact = F.runtime_reference(path)
    @test F.informed_jump_signal(compact, 0, 1).midpoints == signal.midpoints
    @test F.informed_jump_signal(compact, 1, 1).event_id == 0
end

@testset "Informed limits, maker remainders, cached spreads and target-zero liquidation" begin
    config = dgp_fixture(periods = 4)
    agent = F.InformedTrader(config)
    market, books = exchange_fixture(; n = 4)
    # Use the baseline account identity with an independent venue fixture.
    account = F.market_account(market, :a)
    agent.id = :a
    for asset in 1:4
        send!(market, books, :b, F.LimitOrder(10, 100); asset)
        send!(market, books, :c, F.LimitOrder(-10, 102); asset)
    end
    signal = F.ShockSignal(0, 11, 1.5, 2, (110.0, 90.0, 110.0, 90.0))
    context = test_context(market, books, :a; information = signal)
    plan = F.agent_plan(agent, context)
    requests = [message for message in plan.messages if message isa F.NewOrder]
    @test length(requests) == 4
    @test getfield.(getfield.(requests, :order), :signed_quantity) == [200.0, -200.0, 200.0, -200.0]
    @test all(message -> message.order.tif == F.DATE(1), requests)
    @test unit_snapshot(F.agent_plan(agent, context)) == unit_snapshot(plan)
    @test agent.spreads == fill(2.0, 4) && agent.spread_times == zeros(Int, 4)
    first_request = only(filter(message -> message.asset == 1, requests))
    p = first_request.order.price
    f = max(market.fees.maker_rate, market.fees.taker_rate)
    @test (1-f) * 109 - (1+f) * p > 0
    @test (1-f) * 109 - (1+f) * (p + 0.01) <= 0
    id = F.execute_message!(market, books[1], :a, 0, 2, 4, first_request)
    @test books[1].active[id].quantity == 190
    @test last(market.fills).buyer_fee == market.fees.taker_rate * 102 * 10
    @test books[1].active[id].kind === :marketable_limit
    F.end_latency_step!(market,books[1],0,4,4)
    send!(market, books, :b, F.MarketOrder(-5); time=1,rank = 3)
    @test last(market.fills).maker_order_id == id
    @test last(market.fills).buyer_fee == market.fees.maker_rate * p * 5
    F.end_latency_step!(market, books[1], 1, 4, 4)
    @test account.inventory[1] == 15 && account.open_bids[1] == 0
    @test agent.spread_times == zeros(Int, 4)  # Intra-tick fills/expiry never refresh policy caches.
    empty_signal = F.ShockSignal(2, 0, NaN, 0, ())
    next_context = test_context(market, books, :a; time = 2, information = empty_signal, published = fill(101.0, 4))
    # The default delay holds the filled fifteen units, never the original 200-unit request.
    for _ in 1:2
        @test isempty(F.agent_plan(agent, next_context).messages)
        @test agent.last_diagnostics[1].holding && agent.last_diagnostics[1].target_ticks == 15
        @test !agent.last_diagnostics[2].holding && agent.last_diagnostics[2].target_ticks == 0
    end
    # A new event still takes precedence, even when it reverses the previous target.
    revised = deepcopy(agent)
    fresh = F.ShockSignal(2, 12, 3.0, 3, ntuple(_ -> 90.0, 4))
    reversal = F.agent_plan(revised, test_context(market, books, :a; time = 2, information = fresh))
    @test any(m -> m isa F.NewOrder && m.asset == 1 && m.order.signed_quantity == -215, reversal.messages)
    @test revised.jump_tick == 3
    inactive(t) = test_context(market, books, :a; time = t, information = F.ShockSignal(t, 0, NaN, 0, ()))
    @test isempty(F.agent_plan(revised, inactive(3)).messages)
    liquidation = F.agent_plan(agent, inactive(3))
    @test !agent.last_diagnostics[1].holding
    request = only(filter(message -> message isa F.NewOrder, liquidation.messages))
    @test request.order isa F.MarketOrder && request.order.signed_quantity == -15
    @test request.order.tif isa F.TICK
    F.execute_message!(market, books[1], :a, 3, 1, 4, request)
    @test account.inventory[1] == 5 && account.open_asks[1] == 5
    F.end_latency_step!(market, books[1], 3, 4, 4)
    @test account.inventory[1] == 5 && account.open_asks[1] == 0
    retry = only(m for m in F.agent_plan(agent, inactive(4)).messages if m isa F.NewOrder)
    @test retry.order isa F.MarketOrder && retry.order.signed_quantity == -5
    @test F.informed_entry_price(1.0, 3.0, 1, market.fees, 0.01) === nothing
    @test F.informed_entry_price(100.0, 2.0, -1, F.FeeSchedule(1.0, 1.0), 0.01) === nothing
    check_exchange(market, books)
end

@testset "Whole remainder allocation and full reversals" begin
    for seed in 1:20
        allocated = F.equal_allocation(8, [10, 10, 10], Xoshiro(seed))
        @test sort(allocated) == [2, 2, 4]
        @test allocated == F.equal_allocation(8, [10, 10, 10], Xoshiro(seed))
        @test F.equal_allocation(8, [3, 3, 10], Xoshiro(seed)) == [2, 2, 4]
    end
    recipients = [findfirst(==(4), F.equal_allocation(8, [10, 10, 10], Xoshiro(seed))) for seed in 1:600]
    @test all(count(==(asset), recipients) in 140:260 for asset in 1:3)
    market, books = exchange_fixture(; limits = (200.0, 200.0, 200.0))
    send!(market, books, :b, F.LimitOrder(200, 100))
    send!(market, books, :a, F.MarketOrder(-200))
    context = test_context(market, books, :a)
    messages = F.reconcile_inventory(context, 1, 200; price = 101.0, tif = F.DATE(0))
    request = only(filter(message -> message isa F.NewOrder, messages))
    @test request.order.signed_quantity == 400
    check_exchange(market, books)
end

@testset "Spread fallback, missing history and strict sell edges" begin
    config=dgp_fixture(periods=1)
    agent=F.InformedTrader(config); agent.id=:a
    market,books=exchange_fixture(;n=4)
    signal=F.ShockSignal(0,3,0.5,1,(110.0,110.0,110.0,110.0))
    @test isempty(F.agent_plan(agent,test_context(market,books,:a;information=signal)).messages)
    send!(market,books,:b,F.LimitOrder(1,100))
    ask=send!(market,books,:c,F.LimitOrder(-1,102))
    F.agent_plan(agent,test_context(market,books,:a;information=signal))
    @test agent.midpoints[1]==101.0 && agent.spreads[1]==2.0
    F.execute_message!(market,books[1],:c,0,2,4,F.CancelOrder(1,ask))
    F.agent_plan(agent,test_context(market,books,:a;information=signal,published=fill(105.0,4)))
    @test agent.midpoints[1]==105.0 && agent.spreads[1]==2.0 && agent.spread_times[1]==0
    F.agent_plan(agent,test_context(market,books,:a;information=signal))
    @test agent.midpoints[1]==105.0
    price=F.informed_entry_price(90.0,2.0,-1,market.fees,0.01)
    f=max(market.fees.maker_rate,market.fees.taker_rate)
    @test (1-f)*price-(1+f)*91>0
    @test (1-f)*(price-0.01)-(1+f)*91<=0
    @test F.informed_entry_price(101.0,2.0,1,F.FeeSchedule(0,0),0.01) == 9999*0.01
    # An agent with no spread cache must still construct required target-zero liquidation.
    send!(market,books,:c,F.LimitOrder(-1,103))
    send!(market,books,:a,F.MarketOrder(1))
    fresh=F.InformedTrader(config); fresh.id=:a
    none=F.ShockSignal(1,0,NaN,0,())
    plan=F.agent_plan(fresh,test_context(market,books,:a;time=1,information=none))
    request=only(message for message in plan.messages if message isa F.NewOrder)
    @test request.order isa F.MarketOrder && request.order.signed_quantity == -1
    @test all(isnan,fresh.spreads)
    @test sort(F.equal_allocation(8,[3,3,3],Xoshiro(1)))==[2,3,3]
end
