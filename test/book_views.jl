# Traverse the actual observation graph, including backing fields, rather than banning helper names.
function check_private_boundary(value)
    forbidden = value isa Union{F.Market,F.Account,F.OrderBook,F.PrimitivePaths,F.ReferencePath,F.PreparedRun,F.TradingAgent,F.DealerObservationState,F.TradingInputs,F.ResearchDiagnostics}
    @test !forbidden
    forbidden && return
    value isa Union{Number,Symbol,AbstractString,Nothing} && return
    if value isa Tuple
        foreach(check_private_boundary, value)
    else
        @test !ismutabletype(typeof(value))
        for name in fieldnames(typeof(value))
            check_private_boundary(getfield(value, name))
        end
    end
end

@testset "Frozen owner-filtered public and own observations" begin
    market, books = exchange_fixture()
    send!(market, books, :a, F.LimitOrder(2, 100))
    send!(market, books, :b, F.LimitOrder(2, 99))
    send!(market, books, :a, F.MarketOrder(3); asset = 2)
    context = test_context(market, books, :a)
    check_private_boundary(context)
    @test F.best_bid_ask(F.observed_book(context, 1)).bid == 99
    @test F.best_bid_ask(context.books[1]).bid == 99
    @test F.best_bid_ask(F.observed_book(context, 1; include_own = true)).bid == 100
    @test context.own.buys == (2, 3)
    frozen = unit_snapshot(context)
    send!(market, books, :c, F.MarketOrder(-2))
    @test F.market_account(market, :a).inventory[1] == 2
    @test isequal(unit_snapshot(context), frozen)
    @test !hasproperty(context, :market) && !hasproperty(context, :config) && !hasproperty(context, :path)
    @test_throws MethodError setindex!(context.own.inventory, 200, 1)
    check_exchange(market, books)
end

@testset "Shared reconciliation preserves desired totals and oldest priority" begin
    draws = Ref(0)
    lazy = (begin draws[] += 1; F.NewOrder(1,F.MarketOrder(1)) end for _ in 1:2)
    fixed = F.materialize_plan(:a,lazy)
    @test draws[] == 2 && length(fixed.messages) == 2
    market, books = exchange_fixture()
    old = send!(market, books, :a, F.LimitOrder(2, 100); time = 0)
    newer = send!(market, books, :a, F.LimitOrder(3, 100); time = 1)
    context = test_context(market, books, :a; time = 2)
    messages = F.reconcile_sides(context, 1, 4, 0, 101.0, nothing, F.GTC())
    @test length(messages) == 1
    @test only(messages) == F.ReduceOrder(1, newer, 1)
    F.execute_message!(market, books[1], :a, 2, 1, 4, only(messages))
    @test books[1].active[old].quantity == 2 && books[1].active[newer].quantity == 2
    context = test_context(market, books, :a; time = 3)
    messages = F.reconcile_sides(context, 1, 6, 0, 101.0, nothing, F.GTC())
    @test length(messages) == 1 && only(messages) isa F.NewOrder
    @test only(messages).order.signed_quantity == 2
    new_id = F.execute_message!(market, books[1], :a, 3, 1, 4, only(messages))
    @test length(F.price_levels(books[1], 1)) == 2
    @test new_id != old && new_id != newer
    # Zero free capacity still permits cancel/reprice, because planned removals release commitments.
    limited, limited_books = exchange_fixture(; limits = (2.0, 200.0, 200.0))
    send!(limited, limited_books, :a, F.LimitOrder(2, 101))
    messages = F.reconcile_sides(test_context(limited, limited_books, :a), 1, 2, 0, 100.0, nothing, F.GTC())
    @test first(messages) isa F.CancelOrder && last(messages) isa F.NewOrder
    @test last(messages).order.signed_quantity == 2
    check_exchange(market, books)
end
