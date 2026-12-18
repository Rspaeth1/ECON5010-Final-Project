@testset "Randomized persistent exchange invariants" begin
    for seed in 1:4
        rng = Xoshiro(seed)
        market, books = exchange_fixture(; h=0.5, limits=(20.0,nothing,30.0))
        for time in 0:24, rank in 1:4, asset in 1:2
            book = books[asset]
            owner = rand(rng,(:a,:b,:c))
            own = [order for order in values(book.active) if order.owner === owner]
            action = rand(rng)
            if action < 0.2 && !isempty(own)
                order = rand(rng,own)
                message = rand(rng,Bool) ? F.CancelOrder(asset,order.id) : F.ReduceOrder(asset,order.id,rand(rng,1:5))
                F.execute_message!(market,book,owner,time,rank,4,message)
            else
                size = rand(rng,(-1,1)) * rand(rng,1:8) * 0.5
                lifetime = rand(rng,(F.GTC(),F.TICK(),F.IOC(),F.DATE(time+rand(rng,0:3))))
                order = action < 0.5 ? F.MarketOrder(size;tif=lifetime) : F.LimitOrder(size,(10000+rand(rng,-8:8))*0.01;tif=lifetime,marketable=rand(rng,Bool))
                send!(market,books,owner,order;asset,time,rank)
            end
            F.end_latency_step!(market,book,time,rank,4)
            check_exchange(market,books)
        end
        for fill in market.fills
            @test fill.buyer_fee == (fill.side>0 ? market.fees.taker_rate : market.fees.maker_rate) * abs(fill.price) * fill.quantity
            @test fill.seller_fee == (fill.side>0 ? market.fees.maker_rate : market.fees.taker_rate) * abs(fill.price) * fill.quantity
        end
    end
end
