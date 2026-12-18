@testset "Persistent market requests use later liquidity and one reservation" begin
    market, books = exchange_fixture(; limits = (3.0, 200.0, 200.0))
    pending = send!(market, books, :a, F.MarketOrder(3))
    @test books[1].pending_count == 1
    @test F.market_account(market, :a).open_bids[1] == 3
    @test isempty(books[1].bids) && isempty(books[1].asks)
    send!(market, books, :b, F.MarketOrder(-2))
    @test isempty(market.fills)  # Two unpriced orders cannot invent an execution price.
    send!(market, books, :c, F.LimitOrder(-1, 100))
    @test books[1].active[pending].quantity == 2
    @test F.market_account(market, :a).open_bids[1] == 2
    send!(market, books, :c, F.LimitOrder(-2, 110))
    @test getfield.(market.fills, :price) == [100.0, 110.0]
    @test all(fill -> fill.taker_order_id == pending && fill.buyer === :a, market.fills)
    @test F.market_account(market, :a).inventory[1] == 3
    @test F.market_account(market, :a).open_bids[1] == 0
    @test books[1].pending_count == 1  # The unrelated sale remains pending.
    F.end_latency_step!(market, books[1], 0, 4, 4)
    @test books[1].pending_count == 0
    @test F.market_account(market, :a).inventory[1] == 3
    check_exchange(market, books)
end

@testset "Older pending self-blockage permits a later eligible request" begin
    market, books = exchange_fixture()
    send!(market, books, :a, F.LimitOrder(-1, 100))
    older = send!(market, books, :a, F.MarketOrder(2))
    newer = send!(market, books, :b, F.MarketOrder(1))
    @test last(market.fills).taker_order_id == newer
    @test last(market.fills).seller === :a
    @test books[1].active[older].quantity == 2
    send!(market, books, :c, F.LimitOrder(-2, 101))
    @test last(market.fills).taker_order_id == older
    check_exchange(market, books)
end

@testset "Asset-local lifetimes include the entire final step" begin
    @test F.expiration_coordinate(F.IOC(), 3, 2, 4) == (3, 3)
    @test F.expiration_coordinate(F.IOC(), 3, 4, 4) == (4, 1)
    @test F.expiration_coordinate(F.TICK(), 3, 1, 2) == (3, 2)
    @test F.expiration_coordinate(F.DATE(3), 3, 2, 2) == (3, 2)
    @test F.expiration_coordinate(F.GTC(), 3, 2, 2) === nothing
    @test_throws ArgumentError F.expiration_coordinate(F.DATE(2), 3, 1, 2)
    market, books = exchange_fixture()
    id = send!(market, books, :a, F.MarketOrder(3; tif = F.IOC()); rank = 1, final = 3)
    F.end_latency_step!(market, books[1], 0, 1, 3)
    @test haskey(books[1].active, id)
    send!(market, books, :b, F.LimitOrder(-1, 100); rank = 2, final = 3)
    F.end_latency_step!(market, books[1], 0, 2, 3)
    @test F.market_account(market, :a).inventory[1] == 1
    @test !haskey(books[1].active, id)
    rollover = send!(market, books, :a, F.MarketOrder(2; tif = F.IOC()); rank = 3, final = 3)
    F.end_latency_step!(market, books[1], 0, 3, 3)
    @test haskey(books[1].active, rollover)
    send!(market, books, :b, F.LimitOrder(-1, 110); time = 1, rank = 1, final = 3)
    F.end_latency_step!(market, books[1], 1, 1, 3)
    @test !haskey(books[1].active, rollover)
    @test F.market_account(market, :a).inventory[1] == 2
    short = send!(market, books, :a, F.MarketOrder(1; tif = F.TICK()); asset = 1, time = 2, rank = 1, final = 2)
    long = send!(market, books, :a, F.MarketOrder(1; tif = F.DATE(3)); asset = 2, time = 2, rank = 1, final = 4)
    F.end_latency_step!(market, books[1], 2, 2, 2)
    @test !haskey(books[1].active, short)
    @test haskey(books[2].active, long)
    F.end_latency_step!(market, books[2], 2, 4, 4)
    @test haskey(books[2].active, long)
    F.end_latency_step!(market, books[2], 3, 4, 4)
    @test !haskey(books[2].active, long)
    check_exchange(market, books)
end

@testset "Frozen replacements, stale outcomes and fixed reductions" begin
    market, books = exchange_fixture(; limits = (2.0, 200.0, 200.0))
    old = send!(market, books, :a, F.LimitOrder(2, 101))
    context = test_context(market, books, :a)
    plan = F.materialize_plan(:a, F.reconcile_sides(context, 1, 2, 0, 100.0, nothing, F.GTC()))
    @test first(plan.messages) isa F.CancelOrder
    @test last(plan.messages) isa F.NewOrder
    send!(market, books, :b, F.MarketOrder(-2))
    for message in plan.messages
        F.execute_message!(market, books[1], :a, 0, 3, 4, message)
    end
    @test F.market_account(market, :a).inventory[1] == 2
    @test any(outcome -> outcome.order_id == old && outcome.status === :inactive, market.outcomes)
    @test last(market.outcomes).status === :capacity_rejected
    @test F.market_account(market, :a).open_bids[1] == 0
    id = send!(market, books, :c, F.LimitOrder(-3, 102))
    send!(market, books, :b, F.MarketOrder(2))
    @test books[1].active[id].quantity == 1
    F.execute_message!(market, books[1], :c, 0, 4, 4, F.ReduceOrder(1, id, 2))
    @test !haskey(books[1].active, id)
    check_exchange(market, books)
end

@testset "Unpriced volume sweeps all levels and unlimited inventory is explicit" begin
    market, books = exchange_fixture()
    send!(market,books,:b,F.LimitOrder(-1,100))
    send!(market,books,:c,F.LimitOrder(-2,101))
    last_level=send!(market,books,:b,F.LimitOrder(-3,102))
    send!(market,books,:a,F.MarketOrder(5))
    @test getfield.(market.fills,:quantity)==[1.0,2.0,2.0]
    @test getfield.(market.fills,:price)==[100.0,101.0,102.0]
    @test books[1].active[last_level].quantity==1
    send!(market,books,:b,F.LimitOrder(3,99))
    send!(market,books,:c,F.LimitOrder(3,98))
    send!(market,books,:a,F.LimitOrder(-5,98))
    @test getfield.(market.fills[end-1:end],:price)==[99.0,98.0]
    @test F.market_account(market,:a).inventory[1]==0
    check_exchange(market,books)
    unlimited, unlimited_books=exchange_fixture(;limits=(nothing,nothing,nothing))
    send!(unlimited,unlimited_books,:b,F.LimitOrder(-1000,100))
    send!(unlimited,unlimited_books,:a,F.MarketOrder(1000))
    @test F.market_account(unlimited,:a).limit===nothing
    @test F.market_account(unlimited,:a).inventory[1]==1000
    check_exchange(unlimited,unlimited_books)
end
