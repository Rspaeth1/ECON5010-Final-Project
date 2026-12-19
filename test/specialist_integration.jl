@testset "Dealer cancellation, replacement probability and released commitments" begin
    config=dynamic_fixture(horizon=3)
    dealer=F.Dealer(config,1);dealer.id=:a
    market,books=exchange_fixture(;n=4,limits=(3.0,200.0,200.0))
    low=send!(market,books,:a,F.LimitOrder(-2,200))
    bid=send!(market,books,:a,F.LimitOrder(2,90))
    likely=send!(market,books,:a,F.LimitOrder(-1,100.2))
    send!(market,books,:b,F.LimitOrder(2,99))
    send!(market,books,:c,F.LimitOrder(-2,101))
    context=test_context(market,books,:a;information=(log_price_observation=log(100.0),paired_public_midpoint=105.0))
    retention=F.dealer_order_probabilities(context,dealer.problem,1,0.0,100.0)
    @test low ∉ retention[1] && (-1,200.0) in retention[2]
    messages,_=F.dealer_reconcile(context,dealer.problem,1,99.5,100.1,0.0,100.0,retention)
    @test any(m->m isa F.CancelOrder && m.order_id==low,messages)
    @test !any(m->m isa F.NewOrder && m.order.price==200,messages)
    @test likely in retention[1]
    @test any(m->m isa F.CancelOrder && m.order_id==likely,messages)
    @test only(m.order.signed_quantity for m in messages if m isa F.NewOrder && m.order.price==100.1)==-2
    fresh_retention=F.dealer_order_probabilities(context,dealer.problem,1,0.0,100.0)
    retained,_=F.dealer_reconcile(context,dealer.problem,1,99.5,100.2,0.0,100.0,fresh_retention)
    @test only(m.order.signed_quantity for m in retained if m isa F.NewOrder && m.order.price==100.2)==-1
    @test !any(m->m isa F.CancelOrder && m.order_id==likely,retained)
    @test all(row->0<=row.cumulative_fill_probability<=1,retention[3])
    @test F.dealer_queue_ahead(context,1,1,90.0;order=only(o for o in context.own.orders if o.id==bid))==2
    @test F.dealer_queue_ahead(context,1,1,90.0;exclude_ids=(bid,),reductions=Dict(first(books[1].bids).id=>1))==1
    # Planned removal releases each side independently; capacity is not netted between opposing orders.
    plan=F.materialize_plan(:a,F.reconcile_sides(context,1,3,3,99.5,100.5,F.GTC();retain_order_ids=Set{Int}()))
    @test count(m->m isa F.NewOrder,plan.messages)==2
    for m in plan.messages
        F.execute_message!(market,books[1],:a,0,3,4,m)
    end
    @test F.market_account(market,:a).open_bids[1]==3 && F.market_account(market,:a).open_asks[1]==3
    check_exchange(market,books)
    # An exactly constant subjective distance has the closed-form Bernoulli survival probability.
    p=dealer.problem;m=p.moments
    constant=F.StructuralPairMoments((field in (:unconditional_drifts,:process_variances) ? (0.0,0.0) : getfield(m,field)
        for field in fieldnames(F.StructuralPairMoments))...)
    fixed=F.DealerProblem((field===:moments ? constant : getfield(p,field) for field in fieldnames(F.DealerProblem))...)
    lambda=F.dealer_positive_fill_probability(fixed,1,0.001,0)
    @test F.dealer_cumulative_fill_probability(fixed,1,100exp(-0.001),100.0,0.0)≈1-(1-lambda)^3
end

@testset "Dynamic specialists screen and post the same quote levels" begin
    p=F.Dealer(dynamic_fixture(horizon=3),1).problem
    market,books=exchange_fixture(;n=4,limits=(3.0,200.0,200.0))
    bid=send!(market,books,:a,F.LimitOrder(2,99.5))
    ask=send!(market,books,:a,F.LimitOrder(-2,100.5))
    context=test_context(market,books,:a)
    retention=F.dealer_order_probabilities(context,p,1,0.0,100.0)
    @test retention[1]==Set([bid,ask])
    probabilities=Dict(row.order_id=>row.cumulative_fill_probability for row in retention[3])
    # The two resting orders are eligible and large enough, but at different prices.
    for (side,old,desired) in ((1,99.5,99.75),(-1,100.5,100.25))
        same=F.dealer_quote_fill_estimate(context,p,1,side,2,old,100.0,0.0,retention,(bid,ask),probabilities)
        changed=F.dealer_quote_fill_estimate(context,p,1,side,2,desired,100.0,0.0,retention,(bid,ask),probabilities)
        @test same.covered_by_resting && same.replacement_ticks==0
        @test !changed.covered_by_resting && changed.replacement_ticks==2 && changed.queue_ahead==0
    end
    messages,rows=F.dealer_reconcile(context,p,1,99.75,100.25,0.0,100.0,retention)
    @test length(messages)==4
    @test Set(m.order_id for m in messages if m isa F.CancelOrder)==Set([bid,ask])
    @test all(m->m isa F.CancelOrder,messages[1:2])
    @test all(row->row.action===:cancel,rows)
    for message in messages
        F.execute_message!(market,books[1],:a,1,2,4,message)
    end
    @test [(o.price,o.quantity) for o in books[1].bids]==[(99.75,2)]
    @test [(o.price,o.quantity) for o in books[1].asks]==[(100.25,2)]
    # One unchanged side keeps its ID and priority. Reprice only the other side.
    old=only(books[1].bids)
    priority=old.resting_priority
    context=test_context(market,books,:a;time=2)
    retention=F.dealer_order_probabilities(context,p,1,0.0,100.0)
    messages,_=F.dealer_reconcile(context,p,1,99.75,100.5,0.0,100.0,retention)
    @test length(messages)==2
    for message in messages
        F.execute_message!(market,books[1],:a,2,2,4,message)
    end
    @test only(books[1].bids).id==old.id && only(books[1].bids).resting_priority==priority
    @test only(books[1].asks).price==100.5
    check_exchange(market,books)
end

@testset "Frozen dynamic information, price concepts and default policy selection" begin
    config=dynamic_fixture(horizon=2,periods=3)
    path=reference_path(config,draw_primitives(Xoshiro(12),config))
    first=prepare_run(config,path)
    changed=dynamic_fixture(horizon=2,periods=3,mutate=s->begin
        s["dealer"]["gamma"]=0.0;s["dealer"]["sigma"]=-20.0;s["dealer"]["k"]=0.0
    end)
    second=prepare_run(changed,path)
    @test all(d->d.spec.model.policy===:dynamic,first.dealers)
    seeded=dynamic_fixture(horizon=2,periods=3,mutate=s->(s["dealer"]["model"]["observation_seed"]=98765))
    seeded_agent=F.Dealer(seeded,1)
    @test seeded.dealers[1].model.observation_seed==98765
    @test seeded_agent.spec.model.observation_seed===nothing && seeded_agent.problem.model.observation_seed===nothing
    @test [F.best_bid_ask(b) for b in first.books]==[F.best_bid_ask(b) for b in second.books]
    for i in 1:4
        c=F.agent_context(first,first.dealers[i]);paired=isodd(i) ? i+1 : i-1
        @test isequal(c.information.paired_public_midpoint,F.valid_midpoint(F.best_bid_ask(first.books[paired])))
        @test all(isempty(F.visible_orders(c.books[a],1)) && isempty(F.visible_orders(c.books[a],-1)) for a in 1:4 if a!=i)
        @test !hasproperty(first.dealers[i],:reference) && !hasproperty(first.dealers[i].problem,:flow)
        before=copy(first.dealer_observations.current)
        F.plan_tick!(first)
        @test first.dealer_observations.current==before
    end
    for t in 0:3
        step!(first);step!(second)
        @test [F.best_bid_ask(b) for b in first.books]==[F.best_bid_ask(b) for b in second.books]
        @test first.market.fill_count==second.market.fill_count
    end
    result=simulation_result(first)
    @test length(first.diagnostics.dealers)>=4
    @test all(row->hasproperty(row,:true_reference) && hasproperty(row,:noisy_log_observation) && hasproperty(row,:public_midpoint),first.diagnostics.dealers)
    @test isequal(result.indicative_midpoints,simulation_result(second).indicative_midpoints)
    # Post-report/export routines do not request future y or advance the scalar filters.
    times=[d.belief.time for d in first.dealers]
    F.informed_pnl_decomposition(result.fills,path.reference_prices)
    @test [d.belief.time for d in first.dealers]==times
    unperturbed=prepare_run(config,path)
    perturbed=prepare_run(config,path)
    # Replace actual future runtime prices while keeping all information through the cutoff identical.
    reference=perturbed.reference
    future=copy(reference.prices);future[:,2:end].*=2
    perturbed.reference=F.RuntimeReference(future,reference.events,reference.event_midpoints,reference.provenance)
    step!(unperturbed);step!(perturbed)
    @test unit_snapshot(unperturbed.last_plans)==unit_snapshot(perturbed.last_plans)
    @test [d.belief.log_price for d in unperturbed.dealers]==[d.belief.log_price for d in perturbed.dealers]
    forbidden=Any[first.reference.prices,first.flow.arrivals,first.flow.sizes,first.flow.concessions]
    check_policy_cache(first.dealers[1],forbidden;root=true)
end

@testset "Controlled signed information events, depth, fees, partial exits and FIFO P&L" begin
    for direction in (-1,1),depth in (1,3),early_competitor in (false,true),fees in (F.FeeSchedule(0,0),F.FeeSchedule())
        config=dynamic_fixture(horizon=1,mutate=s->begin
            s["flow"]["informed_enabled"]=true
            s["flow"]["informed_hold_ticks"]=0  # Preserve the immediate-exit regression.
        end)
        agent=F.InformedTrader(config);agent.id=:a
        market,books=exchange_fixture(;n=4,fees)
        for level in 0:depth-1
            send!(market,books,:b,F.LimitOrder(2,99.0-0.1level))
            send!(market,books,:c,F.LimitOrder(-2,101.0+0.1level))
        end
        signal=F.ShockSignal(0,1,1.5,2,ntuple(_->direction>0 ? 115.0 : 85.0,4))
        frozen=test_context(market,books,:a;information=signal)
        planned=F.agent_plan(agent,frozen)
        order=only(m for m in planned.messages if m isa F.NewOrder && m.asset==1)
        if early_competitor
            send!(market,books,direction>0 ? :b : :c,F.MarketOrder(direction);rank=1)
        end
        id=F.execute_message!(market,books[1],:a,0,3,4,order)
        expected=2depth-Int(early_competitor)
        @test abs(F.market_account(market,:a).inventory[1])==expected
        @test books[1].active[id].kind===:marketable_limit
        F.end_latency_step!(market,books[1],0,4,4)
        @test books[1].active[id].kind===:limit
        F.end_latency_step!(market,books[1],1,4,4)
        @test !haskey(books[1].active,id)
        for o in collect(values(books[1].active))
            F.execute_message!(market,books[1],o.owner,2,1,4,F.CancelOrder(1,o.id))
        end
        exit_bid,exit_ask=direction>0 ? (110.0,112.0) : (88.0,90.0)
        send!(market,books,:b,F.LimitOrder(1,exit_bid);time=2)
        send!(market,books,:c,F.LimitOrder(-1,exit_ask);time=2)
        none=F.ShockSignal(2,0,NaN,0,())
        liquidation=F.agent_plan(agent,test_context(market,books,:a;time=2,information=none))
        request=only(m for m in liquidation.messages if m isa F.NewOrder && m.asset==1)
        F.execute_message!(market,books[1],:a,2,3,4,request)
        F.end_latency_step!(market,books[1],2,4,4)
        reference=fill(100.0,4,3);reference[:,end].=direction>0 ? 115.0 : 85.0
        rows=F.informed_pnl_decomposition(market.fills,reference;owner=:a)
        pnl=F.market_account(market,:a).cash+sum(F.market_account(market,:a).inventory.*reference[:,end])
        @test sum(row.net_pnl for row in rows)≈pnl atol=1e-10
        @test all(row->row.net_pnl≈row.fundamental_pnl+row.entry_execution_pnl+row.exit_execution_pnl-row.fees,rows)
        @test any(row->row.realized,rows)
        if expected>1
            @test any(row->!row.realized,rows)
        end
        @test abs(F.market_account(market,:a).inventory[1])==max(0,expected-1)
        @test sum(a.cash+sum(a.inventory.*reference[:,end]) for a in market.accounts)≈-market.venue_cash atol=1e-9
        check_exchange(market,books)
    end
end

@testset "Actual isolated signed DGP events preserve informed timing under both latency modes" begin
    for direction in (-1,1),mode in ("fixed","random"),(tau,hold) in ((1.5,0),(2.0,1),(1.5,2))
        config=dgp_fixture(periods=2+hold,mutate=s->begin
            s["flow"]["informed_lookahead"]=2
            hold==2 || (s["flow"]["informed_hold_ticks"]=hold)
            s["flow"]["liquidity_probability"]=0.0
            s["latency"]["mode"]=mode
        end)
        event=F.MarketEvent(1,tau,direction,5,0.05direction)
        path=reference_path(config,zero_brownian!(draw_primitives(Xoshiro(42),config;events=[event])))
        signal=F.informed_jump_signal(path,0,2)
        @test signal.event_id==1 && signal.event_time==tau
        @test collect(signal.midpoints)==exp.(path.event_records[1].asset_logs_after)
        runtime=prepare_run(config,path)
        step!(runtime)
        initial=only(p for p in runtime.last_plans if p.owner===:informed)
        @test all(m->!(m isa F.NewOrder) || m.order.tif==F.DATE(1),initial.messages)
        @test runtime.market.fill_count>0
        step!(runtime)
        @test all(o->o.owner!==:informed,Iterators.flatten(values(b.active) for b in runtime.books))
        inventory=copy(F.market_account(runtime.market,:informed).inventory)
        @test config.flow.informed_hold_ticks==hold
        for _ in 1:hold
            step!(runtime)
            @test isempty(only(p for p in runtime.last_plans if p.owner===:informed).messages)
            @test F.market_account(runtime.market,:informed).inventory==inventory
        end
        @test runtime.next_tick==ceil(Int,tau)+hold
        step!(runtime)
        exit=only(p for p in runtime.last_plans if p.owner===:informed)
        @test all(m->!(m isa F.NewOrder) || m.order isa F.MarketOrder && m.order.tif isa F.TICK,exit.messages)
        @test !all(iszero,inventory) && any(m->m isa F.NewOrder,exit.messages)
        result=simulation_result(runtime)
        lots=F.informed_pnl_decomposition(result.fills,path.reference_prices)
        account=F.market_account(runtime.market,:informed)
        @test sum(r.net_pnl for r in lots;init=0.0)≈account.cash+sum(account.inventory.*path.reference_prices[:,end]) atol=1e-9
        check_exchange(runtime.market,runtime.books)
    end
end

@testset "Final jump leaves the held position marked without a synthetic exit" begin
    config=dgp_fixture(periods=2,mutate=s->begin
        s["flow"]["informed_lookahead"]=2
        s["flow"]["liquidity_probability"]=0.0
    end)
    event=F.MarketEvent(1,1.5,1,5,0.05)
    path=reference_path(config,zero_brownian!(draw_primitives(Xoshiro(42),config;events=[event])))
    runtime=prepare_run(config,path)
    for _ in 0:config.periods
        step!(runtime)
    end
    account=F.market_account(runtime.market,:informed)
    @test any(!iszero,account.inventory)
    @test isempty(only(p for p in runtime.last_plans if p.owner===:informed).messages)
    lots=F.informed_pnl_decomposition(runtime.market.fills,path.reference_prices)
    marked=filter(row->!row.realized,lots)
    @test !isempty(marked)
    @test all(row->row.exit_fees==0 && row.exit_price==path.reference_prices[row.asset,end],marked)
    @test sum(row.net_pnl for row in lots) ≈ account.cash+sum(account.inventory.*path.reference_prices[:,end])*account.quantity_tick atol=1e-9
end
