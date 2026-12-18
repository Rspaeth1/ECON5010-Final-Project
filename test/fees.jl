@testset "Unrounded fees follow realized liquidity role" begin
    market, books = exchange_fixture(; h = 0.5)
    maker = send!(market, books, :b, F.LimitOrder(-0.5, 100.01))
    mixed = send!(market, books, :a, F.LimitOrder(1.5, 100.02))
    @test last(market.fills).buyer_fee == 0.001 * 100.01 * 0.5
    @test last(market.fills).seller_fee == 0.0005 * 100.01 * 0.5
    @test last(market.fills).taker_order_id == mixed && last(market.fills).maker_order_id == maker
    @test books[1].active[mixed].kind === :marketable_limit
    F.end_latency_step!(market,books[1],0,4,4)
    send!(market, books, :c, F.MarketOrder(-1.0);time=1)
    @test last(market.fills).maker_order_id == mixed
    @test last(market.fills).buyer_fee == 0.0005 * 100.02 * 1.0
    @test last(market.fills).seller_fee == 0.001 * 100.02 * 1.0
    @test market.venue_cash == sum(fill.buyer_fee + fill.seller_fee for fill in market.fills)
    @test F.execution_fee(0.001, 1.01, 0.5) == 0.000505
    check_exchange(market, books)
end

@testset "Numerically invalid fills leave both sides unsettled" begin
    market, books = exchange_fixture(; fees = F.FeeSchedule(1e308, 1e308))
    maker = send!(market, books, :b, F.LimitOrder(-1, 100))
    before = [(a.cash, copy(a.inventory), copy(a.open_bids), copy(a.open_asks)) for a in market.accounts]
    @test_throws ArgumentError send!(market, books, :a, F.MarketOrder(1))
    after = [(a.cash, copy(a.inventory), copy(a.open_bids), copy(a.open_asks)) for a in market.accounts]
    @test before == after
    @test isempty(market.fills) && market.venue_cash == 0.0
    @test books[1].active[maker].quantity == 1
    @test books[1].pending_count == 0
    check_exchange(market, books)
end
