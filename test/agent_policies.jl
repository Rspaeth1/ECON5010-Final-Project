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
    config = dgp_fixture(periods = 2)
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
    liquidation = F.agent_plan(agent, next_context)
    request = only(filter(message -> message isa F.NewOrder, liquidation.messages))
    @test request.order isa F.MarketOrder && request.order.signed_quantity == -15
    @test request.order.tif isa F.TICK
    F.execute_message!(market, books[1], :a, 2, 1, 4, request)
    @test account.inventory[1] == 5 && account.open_asks[1] == 5
    F.end_latency_step!(market, books[1], 2, 4, 4)
    @test account.inventory[1] == 5 && account.open_asks[1] == 0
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
