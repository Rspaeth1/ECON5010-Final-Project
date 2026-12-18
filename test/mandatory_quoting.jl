@testset "Mandatory Bellman actions include negative and zero marginal quotes" begin
    @test F.dealer_best_pair([99.0,100.0],[-3.0,-2.0],[101.0,102.0],[-4.0,-5.0])==(2,1,-6.0)
    @test F.dealer_best_pair([100.0],[0.0],[101.0],[0.0])==(1,1,0.0)
    @test F.dealer_best_pair([100.0,102.0],[-2.0,-1.0],[101.0,103.0],[-1.0,-2.0])==(1,1,-3.0)
    @test F.dealer_best_pair([100.0],[-3.0],[101.0],[-4.0];bid_required=false)==(0,1,-4.0)
    @test F.dealer_best_pair([100.0],[-3.0],[101.0],[-4.0];ask_required=false)==(1,0,-3.0)
    @test F.dealer_best_pair(Float64[],Float64[],[101.0],[-4.0])==(0,0,-Inf)
    @test F.dealer_threshold_fallback_pair([99.0],[-3.0],[-Inf],[101.0,102.0],[-5.0,-1.0],[-5.0,-Inf];
        bid_required=true,ask_required=true)==(1,1,-8.0)
    @test F.dealer_threshold_fallback_pair([98.0,99.0],[-1.0,-5.0],[-Inf,-5.0],[101.0],[-3.0],[-Inf];
        bid_required=true,ask_required=true)==(2,1,-8.0)
    @test F.dealer_threshold_fallback_pair([99.0],[-3.0],[-Inf],[101.0],[-4.0],[-Inf];
        bid_required=true,ask_required=true)==(1,1,-7.0)
    @test_throws ArgumentError dynamic_fixture(mutate=s->(s["dealer"]["quote_quantity"]=0.0))
    @test_throws ArgumentError dynamic_fixture(mutate=s->begin
        s["book"]["quantity_tick"]=1.0;s["dealer"]["quote_quantity"]=0.5
    end)
end

@testset "Every inventory-feasible specialist side has positive desired quantity" begin
    config=dynamic_fixture(horizon=1)
    for q in -3:3
        agent=F.Dealer(config,1)
        quotes=F.dealer_root_quotes(agent,q)
        @test isnothing(quotes.bid)==(q==3)
        @test isnothing(quotes.ask)==(q==-3)
        if -3<q<3
            @test 0<quotes.bid<quotes.ask
        end
    end
    expensive=dynamic_fixture(horizon=1,mutate=s->begin
        s["dealer"]["model"]["minimum_fee_spread"]=false
        s["exchange"]["maker_fee_rate"]=0.2;s["exchange"]["taker_fee_rate"]=0.2
    end)
    quotes=F.dealer_root_quotes(F.Dealer(expensive,1),0)
    @test !isnothing(quotes.bid) && !isnothing(quotes.ask)
    @test quotes.bid_value<0 && quotes.ask_value<0
    expensive_future=dynamic_fixture(horizon=2,mutate=s->begin
        s["dealer"]["model"]["minimum_fee_spread"]=false
        s["exchange"]["maker_fee_rate"]=0.2;s["exchange"]["taker_fee_rate"]=0.2
    end)
    # Even the no-current-fill continuation includes costly compulsory future quotes.
    future_quotes=F.dealer_root_quotes(F.Dealer(expensive_future,1),0)
    @test future_quotes.baseline<0
end

@testset "Unattainable fill thresholds preserve compulsory quotes and existing priority" begin
    config=dynamic_fixture(horizon=1,mutate=s->(s["flow"]["liquidity_probability"]=0.0))
    dealer=F.Dealer(config,1)
    quotes=F.dealer_root_quotes(dealer,0)
    @test 0<quotes.bid<quotes.ask
    @test quotes.bid_threshold_conflict && quotes.ask_threshold_conflict
    @test quotes.quote_expansions==3
    market,books=exchange_fixture(;n=4,limits=(3.0,200.0,200.0))
    dealer.id=:a
    bid=send!(market,books,:a,F.LimitOrder(2,99.0))
    ask=send!(market,books,:a,F.LimitOrder(-2,101.0))
    context=test_context(market,books,:a)
    retention=F.dealer_order_probabilities(context,dealer.problem,1,0.0,100.0)
    messages,diagnostics=F.dealer_reconcile(context,dealer.problem,1,99.0,101.0,0.0,100.0,retention;
        threshold_conflicts=(true,true))
    @test isempty(messages)
    @test all(row->row.action===:retain && row.threshold_conflict,diagnostics)
    @test haskey(books[1].active,bid) && haskey(books[1].active,ask)
    @test_throws ArgumentError F.dealer_reconcile(context,dealer.problem,1,nothing,101.0,0.0,100.0,
        F.dealer_order_probabilities(context,dealer.problem,1,0.0,100.0))
    # An adaptive search gets off an empty artificial queue without dropping an interior side.
    normal=dynamic_fixture(horizon=1)
    normal_dealer=F.Dealer(normal,1);normal_dealer.id=:a
    blocked=send!(market,books,:b,F.LimitOrder(3,99.99))
    send!(market,books,:c,F.LimitOrder(-3,100.01))
    context=test_context(market,books,:a;information=(log_price_observation=log(100.0),paired_public_midpoint=105.0))
    plan=F.agent_plan(normal_dealer,context)
    for message in plan.messages
        F.execute_message!(market,books[1],:a,0,3,4,message)
    end
    account=F.market_account(market,:a)
    @test account.open_bids[1]>0 && account.open_asks[1]>0
    @test normal_dealer.last_diagnostic.bid>=0.01 && normal_dealer.last_diagnostic.ask>normal_dealer.last_diagnostic.bid
    check_exchange(market,books)
end

@testset "Threshold search refines prices before using compulsory fallback" begin
    # Isolate the historical threshold search. The new fee-spread condition can make .45 unattainable jointly.
    config=dynamic_fixture(horizon=1,mutate=s->begin
        s["dealer"]["model"]["minimum_fill_probability"]=0.45
        s["dealer"]["model"]["minimum_fee_spread"]=false
    end)
    dealer=F.Dealer(config,1);problem=dealer.problem
    # A coarse grid with a locked midpoint has no threshold-qualified noncrossed pair.
    bids=[99.5,100.0,100.5];asks=copy(bids)
    eligible_bids=filter(p->F.dealer_cumulative_fill_probability(problem,1,p,100.0,0.0)>=0.45,bids)
    eligible_asks=filter(p->F.dealer_cumulative_fill_probability(problem,-1,p,100.0,0.0)>=0.45,asks)
    @test !any(b<a for b in eligible_bids,a in eligible_asks)
    F.dealer_adapt_quote_candidates!(bids,asks,problem,1,100.0,F.Quote(NaN,NaN),nothing)
    @test minimum(bids)==99.5 && maximum(asks)==100.5  # No remote near-zero-probability withdrawal anchor.
    eligible_bids=filter(p->F.dealer_cumulative_fill_probability(problem,1,p,100.0,0.0)>=0.45,bids)
    eligible_asks=filter(p->F.dealer_cumulative_fill_probability(problem,-1,p,100.0,0.0)>=0.45,asks)
    @test any(b<a for b in eligible_bids,a in eligible_asks)
    selected=F.dealer_root_quotes(dealer,0)
    @test selected.bid<selected.ask
    @test selected.bid_fill_probability>=0.45 && selected.ask_fill_probability>=0.45
    @test !selected.bid_threshold_conflict && !selected.ask_threshold_conflict
    @test any(p->isapprox(p,99.99),bids) && any(p->isapprox(p,100.01),asks)
    # A one-sided external queue can be outside every volatility-centered price range.
    for side in (1,-1)
        market,books=exchange_fixture(;n=4,limits=(3.0,200.0,200.0))
        external_price=side>0 ? 200.0 : 50.0
        send!(market,books,:b,F.LimitOrder(3side,external_price))
        specialist=F.Dealer(dynamic_fixture(horizon=1),1);specialist.id=:a
        selected=F.dealer_root_quotes(specialist,0;context=test_context(market,books,:a))
        @test 0<selected.bid<selected.ask
        if side>0
            @test selected.bid>external_price
            @test selected.bid_fill_probability>=specialist.problem.model.minimum_fill_probability
            @test !selected.bid_threshold_conflict
        else
            @test selected.ask<external_price
            @test selected.ask_fill_probability>=specialist.problem.model.minimum_fill_probability
            @test !selected.ask_threshold_conflict
        end
    end
end

@testset "Ten-unit desired liquidity caps each side independently" begin
    config=dynamic_fixture(horizon=1,mutate=s->begin
        s["dealer"]["limit"]=200.0;s["dealer"]["quote_quantity"]=10.0
        s["flow"]["liquidity_probability"]=0.0
    end)
    dealer=F.Dealer(config,1);dealer.id=:a
    for q in (-200,-199,0,199,200)
        market,books=exchange_fixture(;n=4,limits=(200.0,200.0,200.0))
        F.market_account(market,:a).inventory[1]=q
        F.market_account(market,:b).inventory[1]=-q
        context=test_context(market,books,:a)
        selected=F.dealer_root_quotes(dealer,q)
        messages,_=F.dealer_reconcile(context,dealer.problem,1,selected.bid,selected.ask,0.0,100.0,selected.retention;
            threshold_conflicts=(selected.bid_threshold_conflict,selected.ask_threshold_conflict))
        for message in messages
            F.execute_message!(market,books[1],:a,0,3,4,message)
        end
        account=F.market_account(market,:a)
        @test account.open_bids[1]==min(10,200-q)
        @test account.open_asks[1]==min(10,200+q)
        check_exchange(market,books)
    end
    # Keep a partial favorable GTC and add only its missing unit despite an impossible threshold.
    market,books=exchange_fixture(;n=4,limits=(200.0,200.0,200.0))
    bid=send!(market,books,:a,F.LimitOrder(4,99.0))
    ask=send!(market,books,:a,F.LimitOrder(-10,101.0))
    context=test_context(market,books,:a)
    retention=F.dealer_order_probabilities(context,dealer.problem,1,0.0,100.0)
    messages,_=F.dealer_reconcile(context,dealer.problem,1,99.0,101.0,0.0,100.0,retention;
        threshold_conflicts=(true,true))
    @test length(messages)==1 && first(messages) isa F.NewOrder
    @test first(messages).order.signed_quantity==6.0
    for message in messages
        F.execute_message!(market,books[1],:a,0,3,4,message)
    end
    @test haskey(books[1].active,bid) && haskey(books[1].active,ask)
    context=test_context(market,books,:a)
    messages,_=F.dealer_reconcile(context,dealer.problem,1,99.0,101.0,0.0,100.0,
        F.dealer_order_probabilities(context,dealer.problem,1,0.0,100.0);threshold_conflicts=(true,true))
    @test isempty(messages)
    check_exchange(market,books)
end

@testset "Old optional-action continuation caches are discarded and regenerated" begin
    config=dynamic_fixture(horizon=1)
    problem=F.DealerProblem(config,1)
    cache=F.DealerContinuationCache()
    stale=F.build_dealer_continuation(problem,0,0.0,0.02)
    old_key=(2,:previous_optional_actions)
    cache.tables[old_key]=stale;push!(cache.recent,old_key)
    F.SHARED_DEALER_CONTINUATIONS[old_key]=WeakRef(stale)
    rebuilt=F.dealer_continuation!(cache,problem,0,log(100.0),0.0,0.0)
    @test rebuilt!==stale
    @test !haskey(cache.tables,old_key) && !haskey(F.SHARED_DEALER_CONTINUATIONS,old_key)
    @test all(key->first(key)==F.DEALER_CONTINUATION_VERSION,keys(cache.tables))
    @test F.DEALER_CONTINUATION_VERSION>2
end
