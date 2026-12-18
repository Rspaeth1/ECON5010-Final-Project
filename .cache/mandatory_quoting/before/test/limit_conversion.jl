@testset "Taking limits remain bounded pending instructions until tick-end conversion" begin
    for explicit in (false,true)
        market,books=exchange_fixture()
        send!(market,books,:b,F.LimitOrder(-1,100))
        id=send!(market,books,:a,F.LimitOrder(4,101;marketable=explicit);rank=2)
        original=(books[1].active[id].time,books[1].active[id].rank,books[1].active[id].sequence)
        @test isempty(books[1].bids) && books[1].active[id].kind===:marketable_limit
        @test F.market_account(market,:a).open_bids[1]==3
        too_high=send!(market,books,:c,F.LimitOrder(-1,102);rank=3)
        @test haskey(books[1].active,too_high)
        send!(market,books,:b,F.LimitOrder(-1,100.5);rank=3)
        @test last(market.fills).taker_order_id==id
        @test last(market.fills).buyer_fee==0.001*100.5
        old=send!(market,books,:b,F.LimitOrder(1,101);rank=4)
        F.end_latency_step!(market,books[1],0,4,4)
        order=books[1].active[id]
        @test order.kind===:limit && order.id==id && order.quantity==2
        @test (order.time,order.rank,order.sequence)==original
        @test F.resting_order_priority(order)>F.resting_order_priority(books[1].active[old])
        @test F.market_account(market,:a).open_bids[1]==2
        send!(market,books,:c,F.MarketOrder(-2);time=1)
        @test getfield.(market.fills[end-1:end],:maker_order_id)==[old,id]
        @test last(market.fills).buyer_fee==0.0005*101
        check_exchange(market,books)
    end
    # Explicit taking status is retained even when no opposite order existed at admission.
    for tif in (F.GTC(),F.DATE(2),F.TICK(),F.DATE(0),F.IOC())
        market,books=exchange_fixture()
        id=send!(market,books,:a,F.LimitOrder(3,100;tif,marketable=true);rank=4)
        @test books[1].pending_count==1 && isempty(books[1].bids)
        F.end_latency_step!(market,books[1],0,4,4)
        if tif isa Union{F.GTC,F.DATE} && !(tif isa F.DATE && tif.tick==0)
            @test books[1].active[id].kind===:limit
        elseif tif isa F.IOC
            @test books[1].active[id].kind===:marketable_limit
            send!(market,books,:b,F.LimitOrder(-1,99);time=1,rank=1)
            F.end_latency_step!(market,books[1],1,1,4)
            @test !haskey(books[1].active,id) && F.market_account(market,:a).inventory[1]==1
        else
            @test !haskey(books[1].active,id) && F.market_account(market,:a).open_bids[1]==0
            @test !any(o->o.order_id==id && o.status===:converted,market.outcomes)
        end
        check_exchange(market,books)
    end
end

@testset "Conversion activates pending requests in original order and prevents crossed books" begin
    market,books=exchange_fixture()
    first=send!(market,books,:a,F.LimitOrder(2,101;marketable=true);rank=1)
    second=send!(market,books,:b,F.LimitOrder(-1,100;marketable=true);rank=2)
    third=send!(market,books,:c,F.LimitOrder(-1,100;marketable=true);rank=3)
    @test isempty(market.fills)
    F.end_latency_step!(market,books[1],0,4,4)
    @test getfield.(market.fills,:maker_order_id)==[first,first]
    @test getfield.(market.fills,:taker_order_id)==[second,third]
    @test isempty(books[1].active)
    @test all(fill->fill.price==101,market.fills)
    check_exchange(market,books)
    # TICK and DATE(today) cannot be rescued by becoming passive at the deadline.
    market,books=exchange_fixture()
    buyer=send!(market,books,:a,F.LimitOrder(1,100;marketable=true,tif=F.TICK());rank=1)
    seller=send!(market,books,:b,F.LimitOrder(-1,99;marketable=true);rank=2)
    F.end_latency_step!(market,books[1],0,4,4)
    @test isempty(market.fills) && !haskey(books[1].active,buyer)
    @test books[1].active[seller].kind===:limit
    check_exchange(market,books)
end
