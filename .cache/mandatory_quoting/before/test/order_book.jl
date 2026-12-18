@testset "Canonical grids, defaults and economic limits" begin
    for (h, wanted) in ((1.0, (1.0, 1.0, -2.0)), (0.5, (1.5, 1.0, -2.0)))
        @test F.truncate_quantity.((1.5, 1.05, -2.4), h) == wanted
        market, books = exchange_fixture(; h, limits = (2.4, nothing, 200.0))
        @test F.market_account(market, :a).limit == floor(Int, 2.4 / h)
        @test F.market_account(market, :b).limit === nothing
        @test_throws ArgumentError send!(market, books, :a, F.MarketOrder(1.05))
        @test_throws ArgumentError send!(market, books, :a, F.LimitOrder(h, 0.0))
        @test_throws ArgumentError send!(market, books, :a, F.LimitOrder(h, -1.0))
        @test_throws ArgumentError send!(market, books, :a, F.LimitOrder(h, 100.005))
        @test_throws ArgumentError send!(market, books, :a, F.MarketOrder(Inf))
        @test_throws ArgumentError send!(market, books, :a, F.MarketOrder(0.0))
    end
    @test F.bounded_limit_price(0.009, 1, 0.01) === nothing
    @test F.bounded_limit_price(-5.0, -1, 0.01) == 0.01
    @test F.bounded_limit_price(prevfloat(100.0), 1, 0.01) <= prevfloat(100.0)
    @test F.bounded_limit_price(nextfloat(100.0), -1, 0.01) >= nextfloat(100.0)
    source = unit_fixture_settings()
    config = load_config(source)
    @test all(spec -> spec.limit == 200 && spec.quote_quantity == 10, config.dealers)
    @test config.flow.liquidity_limit === nothing
    @test config.flow.informed_limit == config.flow.arbitrageur_limit == 200
    for key in ("depth",)
        changed = deepcopy(source); changed["book"][key] = 1
        @test_throws ArgumentError load_config(changed)
    end
    for key in ("liquidity_price_distribution", "liquidity_price_weights", "informed_size")
        changed = deepcopy(source); changed["flow"][key] = 0
        @test_throws ArgumentError load_config(changed)
    end
    changed = deepcopy(source); changed["margin"]["unlimited"] = false
    @test_throws ArgumentError load_config(changed)
end

@testset "Best price, stable identity and price-time priority" begin
    market, books = exchange_fixture()
    book = books[1]
    first_id = send!(market, books, :b, F.LimitOrder(-2, 100); time = 0, rank = 2)
    second_id = send!(market, books, :c, F.LimitOrder(-3, 100); time = 0, rank = 3)
    send!(market, books, :c, F.LimitOrder(-4, 101); time = 1, rank = 1)
    send!(market, books, :a, F.LimitOrder(3, 105; marketable = false); time = 1, rank = 2)
    @test getfield.(market.fills, :price) == [100.0, 100.0]
    @test getfield.(market.fills, :maker_order_id) == [first_id, second_id]
    @test book.active[second_id].quantity == 2
    original = (book.active[second_id].id, book.active[second_id].time, book.active[second_id].rank, book.active[second_id].sequence)
    F.execute_message!(market, book, :c, 1, 3, 4, F.ReduceOrder(1, second_id, 1))
    @test (book.active[second_id].id, book.active[second_id].time, book.active[second_id].rank, book.active[second_id].sequence) == original
    new_id = send!(market, books, :b, F.LimitOrder(-1, 100); time = 1, rank = 4)
    send!(market, books, :a, F.MarketOrder(2); time = 2, rank = 1)
    @test getfield.(market.fills[end-1:end], :maker_order_id) == [second_id, new_id]
    @test send!(market, books, :a, F.LimitOrder(1, 99; marketable = true); time = 2, rank = 2) in keys(book.active)
    @test last(market.fills).price == 100.0
    check_exchange(market, books)
end

@testset "Self-skip and prohibited own-crossed remainders" begin
    market, books = exchange_fixture()
    own = send!(market, books, :a, F.LimitOrder(-2, 100))
    send!(market, books, :b, F.LimitOrder(-1, 101))
    send!(market, books, :a, F.MarketOrder(1))
    @test last(market.fills).seller === :b
    @test books[1].active[own].quantity == 2
    send!(market, books, :c, F.LimitOrder(-1, 102))
    id = send!(market, books, :a, F.LimitOrder(3, 105))
    @test last(market.fills).seller === :c && last(market.fills).quantity == 1
    @test books[1].active[id].kind === :marketable_limit
    F.end_latency_step!(market,books[1],0,4,4)
    @test !haskey(books[1].active, id)
    @test any(outcome -> outcome.order_id == id && outcome.status === :self_cross_remainder, market.outcomes)
    @test books[1].active[own].quantity == 2
    check_exchange(market, books)
end
