using .FinalProject: book_view, order_queue, dealer_ladder, DealerSpec, build_agent_order

@testset "Agent book views exclude their own orders" begin
    viewer = Account(:viewer, 1, 20)
    other = Account(:other, 1, 20)
    market = Market([viewer, other])
    book = OrderBook(1)
    @test post_limit_order!(book, market, viewer, -1, 99.0, 1) == -1
    @test post_limit_order!(book, market, viewer, -3, 100.0, 2) == -3
    @test post_limit_order!(book, market, other, -2, 100.0, 3) == -2
    @test post_limit_order!(book, market, other, -1, 101.0, 4) == -1
    @test post_limit_order!(book, market, viewer, 2, 98.0, 5) == 2
    @test post_limit_order!(book, market, other, 1, 97.0, 6) == 1
    visible = book_view(book, viewer.id)

    @test best_bid_ask(visible) == FinalProject.Quote(97.0, 100.0)
    @test all(order.owner == other.id for order in visible.asks)
    @test [(level.price, level.ticks) for level in price_levels(visible, -1)] == [(100.0, 2), (101.0, 1)]
    @test price_level_count(price_levels(visible, -1)) == 2
    @test price_level(price_levels(visible, -1), 2).price == 101.0
    @test best_resting_order(visible, 1).owner == other.id

    # Explicit inspection restores the full book, including the owner's better prices and quantities.
    full = book_view(visible, viewer.id; include_own = true)
    @test full.bids === book.bids && full.asks === book.asks
    @test best_bid_ask(full) == FinalProject.Quote(98.0, 99.0)
    @test [(level.price, level.ticks) for level in price_levels(full, -1)] ==
        [(99.0, 1), (100.0, 5), (101.0, 1)]

    # An existing view reads later changes, and an own-only side appears empty.
    cancel_limit_orders!(book, market, other)
    @test isnan(best_bid_ask(visible).bid) && isnan(best_bid_ask(visible).ask)
    @test isempty(visible.bids) && isempty(visible.asks)
    @test price_level_count(price_levels(visible, -1)) == 0
    @test isnothing(price_level(price_levels(visible, -1), 1))
    @test post_limit_order!(book, market, other, -2, 102.0, 7) == -2
    @test best_bid_ask(visible).ask == 102.0 && only(visible.asks).quantity == 2
end

@testset "Strategies avoid overlapping own quotes" begin
    viewer = Account(:viewer, 1, 20)
    other = Account(:other, 1, 20)
    market = Market([viewer, other])
    book = OrderBook(1)
    @test post_limit_order!(book, market, viewer, -1, 100.0, 1) == -1
    @test post_limit_order!(book, market, other, -1, 101.0, 2) == -1
    @test post_limit_order!(book, market, viewer, 1, 98.0, 3) == 1
    buy_cross = (quantity, visible) -> LimitOrder(quantity, 100.0)
    sell_cross = (quantity, visible) -> LimitOrder(quantity, 98.0)
    buy_safe = (quantity, visible) -> LimitOrder(quantity, 99.99)
    sell_safe = (quantity, visible) -> LimitOrder(quantity, 98.01)
    @test isnothing(build_agent_order(buy_cross, 1, book, viewer))
    @test isnothing(build_agent_order(sell_cross, -1, book, viewer))
    @test build_agent_order(buy_safe, 1, book, viewer).price == 99.99
    @test build_agent_order(sell_safe, -1, book, viewer).price == 98.01
    @test build_agent_order((quantity, visible) -> MarketOrder(quantity, best_bid_ask(visible).ask),
        1, book, viewer).level == 101.0
    @test isempty(market.fills) && viewer.open_bids[1] == viewer.open_asks[1] == 1

    # A numerically tiny model spread must still produce distinct prices on the tick grid.
    spec = DealerSpec(0.1, 0.0, 1e20, 20)
    ladder = dealer_ladder(viewer, book, 100.0, spec, 1.0, 3; fees = market.fees)
    orders = LimitOrder[]
    for order in ladder
        push!(orders, order)
    end
    @test maximum(order.price for order in orders if order.signed_quantity > 0) <
        minimum(order.price for order in orders if order.signed_quantity < 0)
end

