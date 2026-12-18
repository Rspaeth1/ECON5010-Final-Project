using .FinalProject: OrderBook, best_resting_order,
    check_taker_order_admission, submit_order!, MarketOrder, LimitOrder,
    cancel_limit_orders!, best_bid_ask, price_levels, price_level, price_level_count,
    FlowSpec, sample_liquidity_price_level, ReplaceOrders

@testset "Displayed price levels and liquidity sampling" begin
    first_maker = Account(:first, 1, 10)
    second_maker = Account(:second, 1, 10)
    market = Market([first_maker, second_maker])
    book = OrderBook(1)
    asks, bids = price_levels(book, -1), price_levels(book, 1)
    uniform = FlowSpec(1.0, 3.0, 10, 0, 0, 0)
    weighted = FlowSpec(1.0, 1.0, 3.0, :weighted, [0.0, 1.0], :uniform, Float64[],
        10, 0, 0, 0)

    @test price_level_count(asks) == price_level_count(bids) == 0
    @test isnothing(price_level(asks, 1)) && isnothing(sample_liquidity_price_level(uniform, book, 0.0))
    @test post_limit_order!(book, market, first_maker, -1, 101.0, 1) == -1
    @test post_limit_order!(book, market, second_maker, -2, 101.0, 1) == -2
    @test sample_liquidity_price_level(uniform, book, 0.75) == (side = 1, price = 101.0, ticks = 3, rank = 1)
    @test isnothing(sample_liquidity_price_level(uniform, book, 0.0; incoming_side = -1))
    @test isnothing(sample_liquidity_price_level(weighted, book, 0.0))  # Its only occupied rank has zero weight.

    @test post_limit_order!(book, market, first_maker, -2, 104.0, 2) == -2
    @test post_limit_order!(book, market, second_maker, -3, 104.0, 2) == -3
    @test post_limit_order!(book, market, second_maker, 1, 99.0, 2) == 1
    @test post_limit_order!(book, market, first_maker, 2, 97.0, 2) == 2
    @test [(level.price, level.ticks) for level in asks] == [(101.0, 3), (104.0, 5)]
    @test [(level.price, level.ticks) for level in bids] == [(99.0, 1), (97.0, 2)]
    @test price_level_count(asks) == price_level_count(bids) == 2
    @test price_level(asks, 2).ticks == 5 && isnothing(price_level(asks, 3))
    @test sample_liquidity_price_level(weighted, book, 0.0) == (side = 1, price = 104.0, ticks = 5, rank = 2)
    @test sample_liquidity_price_level(weighted, book, 0.5) == (side = -1, price = 97.0, ticks = 2, rank = 2)
end

@testset "Only submitted orders provide liquidity" begin
    # The venue can trade with any registered accounts. This market has no specialist.
    tick = 0.5
    first_maker = Account(:first, 1, 10; starting_cash = 1_000.0, quantity_tick = tick)
    second_maker = Account(:second, 1, 10; starting_cash = 1_000.0, quantity_tick = tick)
    taker = Account(:taker, 1, 10; starting_cash = 1_000.0, quantity_tick = tick)
    market = Market([first_maker, second_maker, taker]; unlimited_margin = false)
    book = OrderBook(1; quantity_tick = tick)
    @test isnan(best_bid_ask(book).bid) && isnan(best_bid_ask(book).ask)
    @test check_taker_order_admission(market, taker, MarketOrder(1), book).ticks == 0
    @test submit_order!(market, taker, 1, MarketOrder(1), book) == 0
    @test isempty(market.fills)
    unregistered = Account(:stranger, 1, 10; quantity_tick = tick)
    @test_throws ArgumentError post_limit_order!(book, market, unregistered, -1, 101.0, 1)

    @test post_limit_order!(book, market, first_maker, -2, 102.0, 2) == -2
    @test post_limit_order!(book, market, second_maker, -2, 101.0, 3) == -2
    @test post_limit_order!(book, market, first_maker, -1, 101.0, 3) == -1
    @test cancel_limit_orders!(book, market, taker) == 0

    # A better price beats an older price. At the same price, the earlier order fills first.
    order = LimitOrder(2.5, 104.0)
    @test check_taker_order_admission(market, taker, order, book).ticks == 5  # 2.5 units at half-unit ticks
    @test isempty(market.fills) && sum(order.quantity for order in book.asks) == 10
    @test submit_order!(market, taker, 4, order, book) == 2.5
    @test [fill.seller for fill in market.fills] == [:second, :first]
    @test [fill.quantity for fill in market.fills] == [2.0, 0.5]
    @test all(fill -> fill.price == 101.0 && fill.buyer == :taker, market.fills)
    @test first(book.asks).owner == :first && first(book.asks).quantity == 1

    # Taking one level leaves the worse quote available until its owner cancels it.
    @test submit_order!(market, taker, 5, MarketOrder(3), book) == 0.5
    @test only(book.asks).price == 102.0 && only(book.asks).quantity == 4
    @test cancel_limit_orders!(book, market, first_maker) == 1
    @test isempty(book.asks) && iszero(first_maker.resting_cash)
    @test submit_order!(market, taker, 6, MarketOrder(1), book) == 0
    @test length(market.fills) == 3 && isnan(best_bid_ask(book).ask)
    @test sum(account.inventory[1] for account in (first_maker, second_maker, taker)) == 0
    @test first_maker.cash + second_maker.cash + taker.cash + market.venue_cash ≈ 3_000.0
    @test market.venue_cash ≈ 0.44
end

@testset "Best resting price across the ladder" begin
    # Leave the specialist's side empty so we can set each level of the ladder explicitly.
    market, _ = execution_fixture(; dealer_limits = (0, 8))
    book = OrderBook(1)
    first_maker = market_account(market, :liquidity_1)
    second_maker = market_account(market, :informed)
    taker = market_account(market, :arbitrageur)

    # The most expensive ask arrives first, and the best price still fills first.
    @test post_limit_order!(book, market, first_maker, -2, 104.0, 1) == -2
    @test post_limit_order!(book, market, second_maker, -2, 101.0, 2) == -2
    @test post_limit_order!(book, market, first_maker, -1, 103.0, 3) == -1
    @test best_bid_ask(book).ask == 101.0
    @test submit_order!(market, taker, 4, LimitOrder(4, 110.0), book; ioc = true) == 4
    @test [fill.price for fill in market.fills] == [101.0, 103.0, 104.0]
    @test [fill.seller for fill in market.fills] ==
        [second_maker.id, first_maker.id, first_maker.id]
    @test all(fill -> fill.buyer == taker.id, market.fills)
    @test [fill.quantity for fill in market.fills] == [2, 1, 1]
    @test best_resting_order(book, -1).price == 104.0 && best_resting_order(book, -1).quantity == 1
    @test taker.inventory[1] == 4

    # A low sell limit can reach the whole bid ladder and still receives the highest bid first.
    market, _ = execution_fixture(; dealer_limits = (0, 8))
    book = OrderBook(1)
    first_maker = market_account(market, :liquidity_1)
    second_maker = market_account(market, :informed)
    taker = market_account(market, :arbitrageur)
    @test post_limit_order!(book, market, first_maker, 2, 88.0, 1) == 2
    @test post_limit_order!(book, market, second_maker, 2, 94.0, 2) == 2
    @test post_limit_order!(book, market, first_maker, 1, 92.0, 3) == 1
    @test best_bid_ask(book).bid == 94.0
    @test submit_order!(market, taker, 4, LimitOrder(-4, 80.0), book; ioc = true) == -4
    @test [fill.price for fill in market.fills] == [94.0, 92.0, 88.0]
    @test [fill.buyer for fill in market.fills] ==
        [second_maker.id, first_maker.id, first_maker.id]
    @test all(fill -> fill.seller == taker.id, market.fills)
    @test [fill.quantity for fill in market.fills] == [2, 1, 1]
    @test best_resting_order(book, 1).price == 88.0 && best_resting_order(book, 1).quantity == 1
    @test taker.inventory[1] == -4
end

@testset "Partial market fills on different books" begin
    market, _ = execution_fixture(; dealer_limits = (0, 0))
    first_book, second_book = OrderBook(1), OrderBook(2)
    first_maker = market_account(market, :liquidity_1)
    second_maker = market_account(market, :liquidity_2)
    customer = market_account(market, :arbitrageur)
    @test post_limit_order!(first_book, market, first_maker, -2, 101.0, 1) == -2
    @test post_limit_order!(second_book, market, second_maker, 2, 99.0, 1) == 2
    @test post_limit_order!(second_book, market, second_maker, 1, 98.0, 1) == 1

    # Each market order settles at its own best price. The sell fills only two of the three requested units.
    @test submit_order!(market, customer, 2, MarketOrder(2), first_book) == 2
    @test submit_order!(market, customer, 2, MarketOrder(-3), second_book) == -2
    @test customer.inventory == [2, -2]
    @test first_maker.inventory == [-2, 0] && second_maker.inventory == [0, 2]
    @test [fill.asset for fill in market.fills] == [1, 2]
    @test [fill.price for fill in market.fills] == [101.0, 99.0]
    @test [fill.quantity for fill in market.fills] == [2, 2]
    @test isempty(first_book.asks) && only(second_book.bids).price == 98.0
    @test isempty(second_book.asks)
end

@testset "Market and limit orders trade independently" begin
    market, _ = execution_fixture(; dealer_limits = (0, 0))
    first_book, second_book = OrderBook(1), OrderBook(2)
    first_maker = market_account(market, :liquidity_1)
    second_maker = market_account(market, :liquidity_2)
    customer = market_account(market, :arbitrageur)
    @test post_limit_order!(first_book, market, first_maker, -1, 100.0, 1) == -1
    @test post_limit_order!(first_book, market, first_maker, -1, 101.0, 1) == -1

    # The buy keeps its fill after the sell reaches an empty book.
    @test submit_order!(market, customer, 2, LimitOrder(2, 100.0), first_book; ioc = true) == 1
    @test submit_order!(market, customer, 2, MarketOrder(-3), second_book) == 0
    @test customer.inventory == [1, 0] && only(market.fills).asset == 1
    @test isempty(first_book.bids) && isempty(second_book.asks)

    # At the next timestamp the buy receives no fill and the sell trades at its selected level.
    @test post_limit_order!(second_book, market, second_maker, 1, 99.0, 3) == 1
    @test post_limit_order!(second_book, market, second_maker, 3, 98.0, 3) == 3
    @test submit_order!(market, customer, 3, LimitOrder(2, 100.0), first_book; ioc = true) == 0
    @test submit_order!(market, customer, 3, MarketOrder(-3, 98.0), second_book) == -3
    @test customer.inventory == [1, -3]
    @test [fill.asset for fill in market.fills] == [1, 2]
    @test [fill.price for fill in market.fills] == [100.0, 98.0]
    @test only(first_book.asks).price == 101.0 && only(second_book.bids).price == 99.0
end

@testset "Market orders take one resting price" begin
    market, _ = execution_fixture(; dealer_limits = (0, 8))
    book = OrderBook(1)
    best_maker = market_account(market, :liquidity_1)
    first_maker = market_account(market, :informed)
    second_maker = market_account(market, :liquidity_2)
    taker = market_account(market, :arbitrageur)

    @test post_limit_order!(book, market, best_maker, -2, 101.0, 1) == -2
    @test post_limit_order!(book, market, first_maker, -2, 102.0, 1) == -2
    @test post_limit_order!(book, market, second_maker, -1, 102.0, 1) == -1
    @test post_limit_order!(book, market, best_maker, -1, 103.0, 2) == -1

    # The market order reaches only the selected level, including all makers there in posting order.
    target = MarketOrder(5, 102.0)
    @test check_taker_order_admission(market, taker, target, book).ticks == 3
    @test isempty(market.fills)
    @test submit_order!(market, taker, 3, target, book) == 3
    @test [fill.price for fill in market.fills] == [102.0, 102.0]
    @test [fill.quantity for fill in market.fills] == [2, 1]
    @test [fill.seller for fill in market.fills] == [first_maker.id, second_maker.id]
    @test [order.price for order in book.asks] == [101.0, 103.0]
    @test submit_order!(market, taker, 4, MarketOrder(3, 102.0), book) == 0

    # With no price specified, the best level is the only level the market order can take.
    @test submit_order!(market, taker, 4, MarketOrder(5), book) == 2
    @test last(market.fills).price == 101.0
    @test only(book.asks).price == 103.0 && only(book.asks).quantity == 1

    @test post_limit_order!(book, market, first_maker, 1, 99.0, 5) == 1
    @test post_limit_order!(book, market, second_maker, 2, 98.0, 5) == 2
    @test submit_order!(market, taker, 6, MarketOrder(-3, 98.0), book) == -2
    @test last(market.fills).price == 98.0 && last(market.fills).quantity == 2
    @test only(book.bids).price == 99.0 && only(book.bids).quantity == 1
end

@testset "Limit orders trade and then rest their remainder" begin
    market, _ = execution_fixture(; dealer_limits = (0, 8))
    book = OrderBook(1)
    maker = market_account(market, :liquidity_1)
    taker = market_account(market, :arbitrageur)

    @test post_limit_order!(book, market, maker, -1, 101.0, 1) == -1
    @test post_limit_order!(book, market, maker, -2, 104.0, 1) == -2
    @test submit_order!(market, taker, 2, LimitOrder(3, 102.0), book) == 1
    @test only(market.fills).price == 101.0
    @test only(book.bids).owner == taker.id
    @test only(book.bids).price == 102.0 && only(book.bids).quantity == 2
    @test only(book.asks).price == 104.0 && only(book.asks).quantity == 2
    @test taker.open_bids[1] == 2
    @test submit_order!(market, market_account(market, :informed), 3, LimitOrder(-1, 101.0), book) == -1
    @test last(market.fills).price == 102.0
    @test taker.open_bids[1] == 1
    @test cancel_limit_orders!(book, market, taker) == 1
    @test isempty(book.bids) && iszero(taker.open_bids[1])
end

@testset "Limit prices and partial IOC fills" begin
    market, _ = execution_fixture(; dealer_limits = (0, 8))
    book = OrderBook(1)
    maker = market_account(market, :liquidity_1)
    taker = market_account(market, :arbitrageur)

    @test post_limit_order!(book, market, maker, -1, 101.0, 1) == -1
    @test post_limit_order!(book, market, maker, -2, 102.0, 1) == -2
    @test post_limit_order!(book, market, maker, 1, 99.0, 1) == 1
    @test post_limit_order!(book, market, maker, 2, 98.0, 1) == 2
    # Prices equal to the limit can fill. The next level is outside the limit on either side.
    @test submit_order!(market, taker, 2, LimitOrder(3, 100.0), book; ioc = true) == 0
    @test submit_order!(market, taker, 2, LimitOrder(3, 101.0), book; ioc = true) == 1
    @test submit_order!(market, taker, 2, LimitOrder(-3, 100.0), book; ioc = true) == 0
    @test submit_order!(market, taker, 2, LimitOrder(-3, 99.0), book; ioc = true) == -1
    @test [fill.price for fill in market.fills] == [101.0, 99.0]
    @test best_resting_order(book, -1).price == 102.0 && best_resting_order(book, -1).quantity == 2
    @test best_resting_order(book, 1).price == 98.0 && best_resting_order(book, 1).quantity == 2
    @test length(book.asks) == length(book.bids) == 1
end

@testset "FIFO at the same price" begin
    market, _ = execution_fixture(; dealer_limits = (0, 8))
    book = OrderBook(1)
    first_maker = market_account(market, :liquidity_1)
    second_maker = market_account(market, :informed)
    taker = market_account(market, :arbitrageur)

    # The posting sequence breaks ties within the same timestamp.
    @test post_limit_order!(book, market, first_maker, -2, 101.0, 1) == -2
    @test post_limit_order!(book, market, second_maker, -1, 101.0, 1) == -1
    @test submit_order!(market, taker, 2, LimitOrder(1, 101.0), book; ioc = true) == 1
    @test best_resting_order(book, -1).owner == first_maker.id
    @test best_resting_order(book, -1).quantity == 1
    @test submit_order!(market, taker, 3, LimitOrder(2, 101.0), book; ioc = true) == 2
    @test [fill.seller for fill in market.fills] == [first_maker.id, first_maker.id, second_maker.id]
    @test isnothing(best_resting_order(book, -1))
end

@testset "Crossing replacement limits" begin
    maker = Account(:maker, 1, 10)
    customer = Account(:customer, 1, 10)
    market = Market([maker, customer])
    book = OrderBook(1)

    @test post_limit_order!(book, market, maker, -1, 100.0, 1) == -1
    @test post_limit_order!(book, market, customer, 1, 95.0, 1) == 1
    replacement = (LimitOrder(2, 105.0),)

    # The replacement takes the cheaper ask and rests the unfilled unit at its limit.
    submit_order!(market, customer, 3, ReplaceOrders(replacement), book)
    fill = only(market.fills)
    @test (fill.buyer, fill.seller, fill.price, fill.quantity) == (customer.id, maker.id, 100.0, 1.0)
    @test isempty(book.asks)
    bid = only(book.bids)
    @test (bid.owner, bid.price, bid.quantity, bid.time) == (customer.id, 105.0, 1, 3)
    @test customer.inventory[1] == 1 && customer.open_bids[1] == 1
end

@testset "Dealer replacement can take resting liquidity" begin
    market, specs = execution_fixture()
    account = market_account(market, :dealer_1)
    maker = market_account(market, :liquidity_1)
    dealer = FinalProject.Dealer(account, 1, specs[1], 2.0, 2, 0.0, FinalProject.Quote(NaN, NaN))
    book = OrderBook(1)

    submit_order!(market, account, 1, FinalProject.dealer_order(dealer, book, 96.0, market, 1), book)
    @test post_limit_order!(book, market, maker, -1, 100.0, 1) == -1
    @test post_limit_order!(book, market, maker, -1, 120.0, 1) == -1

    # A higher reference makes the new best bid marketable against the other account's ask.
    submit_order!(market, account, 2, FinalProject.dealer_order(dealer, book, 110.0, market, 2), book)
    fill = only(market.fills)
    @test (fill.buyer, fill.seller, fill.price, fill.quantity) == (account.id, maker.id, 100.0, 1.0)
    @test 100.0 < only(book.bids).price < dealer.indication.bid
    @test all(order -> order.owner != account.id || order.time == 2, book.asks)
    @test only(order for order in book.asks if order.owner == maker.id).price == 120.0
end

@testset "Dealer replacement resets queue priority" begin
    market, specs = execution_fixture()
    spec = specs[1]
    horizon = 2.0
    book = fixture_order_book(market, 1, 100.0, spec, horizon)
    dealer = market_account(market, :dealer_1)
    maker = market_account(market, :liquidity_1)
    taker = market_account(market, :arbitrageur)
    price = best_bid_ask(book).ask

    @test post_limit_order!(book, market, maker, -1, price, 1) == -1
    @test best_resting_order(book, -1).owner == dealer.id
    refresh_fixture_book!(book, market, 1, 100.0, spec, horizon, 1)
    @test best_resting_order(book, -1).owner == maker.id
    @test submit_order!(market, taker, 2, LimitOrder(1, price), book; ioc = true) == 1
    @test only(market.fills).seller == maker.id
    @test best_resting_order(book, -1).owner == dealer.id
    @test best_resting_order(book, -1).price == price
end

@testset "Managed dealer depth and capacity" begin
    market, specs = execution_fixture()
    dealer = market_account(market, :dealer_1)
    spec = specs[1]
    horizon = 2.0
    reference = 63.4  # A floating-point boundary where the quote and the next price round differently.
    book = fixture_order_book(market, 1, reference, spec, horizon; depth = 3)

    # Prices are adjacent cent ticks from the side-rounded best quotes.
    desired = quote_asset(spec, SpecialistObservation(reference, 0), horizon)
    expected_asks = [(ceil(Int, desired.ask / 0.01) + level) * 0.01 +
        expected_fee(market.fees.maker_rate, desired.ask) for level in 0:2]
    expected_bids = [(floor(Int, desired.bid / 0.01) - level) * 0.01 -
        expected_fee(market.fees.maker_rate, desired.bid) for level in 0:2]
    displayed_asks = [order.price for order in book.asks]
    displayed_bids = [order.price for order in book.bids]
    @test displayed_asks ≈ expected_asks
    @test displayed_bids ≈ expected_bids
    @test all(order -> order.owner == dealer.id && order.quantity == 1, book.asks)
    @test all(order -> order.owner == dealer.id && order.quantity == 1, book.bids)
    @test dealer.open_bids[1] == dealer.open_asks[1] == 3

    # A buy limited to the second price takes the first level and then the second.
    @test submit_order!(market, market_account(market, :arbitrageur), 1, LimitOrder(3, displayed_asks[2]), book; ioc = true) == 2
    @test [fill.price for fill in market.fills] == displayed_asks[1:2]
    @test only(book.asks).price == displayed_asks[3]
    @test [order.price for order in book.bids] == displayed_bids  # No requote before the specialist's turn.
    @test dealer.open_asks[1] == 1
    refresh_fixture_book!(book, market, 1, reference, spec, horizon, 2; depth = 3)
    @test length(book.asks) == 3 && first(book.asks).time == 2

    # Risk constraints remove levels the dealer would be unable to honor.
    capped, capped_specs = execution_fixture(; dealer_limits = (2, 8))
    capped_book = fixture_order_book(capped, 1, 100.0, capped_specs[1], horizon; depth = 3)
    @test length(capped_book.asks) == length(capped_book.bids) == 2
    funded, funded_specs = execution_fixture(; dealer_cash = (405.0, 500.0), unlimited_margin = false)
    funded_book = fixture_order_book(funded, 1, 100.0, funded_specs[1], horizon; depth = 3)
    @test length(funded_book.asks) == 1 && length(funded_book.bids) == 3
    @test market_account(funded, :dealer_1).resting_cash ≈ sum(order.reserved_cash for order in
        vcat(funded_book.asks, funded_book.bids))
    @test market_account(funded, :dealer_1).resting_cash <= market_account(funded, :dealer_1).cash
end

@testset "Resting bids and asks reserve capacity separately" begin
    market, specs = execution_fixture(; dealer_limits = (20, 8), arb_limit = 40)
    dealer = market_account(market, :dealer_1)
    taker = market_account(market, :arbitrageur)
    spec = specs[1]
    horizon = 2.0
    book = fixture_order_book(market, 1, 100.0, spec, horizon; depth = 40)

    # At zero inventory each side can reserve 20 units, even when the opposite side is resting.
    @test dealer.open_bids[1] == dealer.open_asks[1] == 20
    @test sum(order.quantity for order in book.bids) == sum(order.quantity for order in book.asks) == 20
    @test post_limit_order!(book, market, dealer, 40, 90.0, 1) == 0
    @test post_limit_order!(book, market, dealer, -40, 110.0, 1) == 0

    # Buying five leaves 15 resting bids and room for 25 total resting asks.
    @test submit_order!(market, taker, 2, LimitOrder(-5, book.bids[5].price),
        book) == -5
    @test dealer.inventory[1] == 5
    @test dealer.open_bids[1] == 15 && dealer.open_asks[1] == 20
    @test post_limit_order!(book, market, dealer, 40, 90.0, 2) == 0
    @test post_limit_order!(book, market, dealer, -40, 110.0, 2) == -5
    @test dealer.open_asks[1] == 25

    # Selling twelve changes the dealer to short seven, expanding buy room on that side alone.
    @test submit_order!(market, taker, 3, LimitOrder(12, book.asks[12].price),
        book) == 12
    @test dealer.inventory[1] == -7
    @test dealer.open_bids[1] == 15 && dealer.open_asks[1] == 13
    @test post_limit_order!(book, market, dealer, -40, 110.0, 3) == 0
    @test post_limit_order!(book, market, dealer, 40, 90.0, 3) == 12
    @test dealer.open_bids[1] == 27

    # An owner cancels its entire ladder and can allocate all that room again.
    @test cancel_limit_orders!(book, market, dealer) == 25
    @test isempty(book.bids) && isempty(book.asks)
    @test dealer.open_bids[1] == dealer.open_asks[1] == 0
    @test dealer.inventory[1] == -7
    @test post_limit_order!(book, market, dealer, 40, 90.0, 4) == 27
    @test post_limit_order!(book, market, dealer, -40, 110.0, 4) == -13
end

@testset "Position limits of makers and takers" begin
    market, _ = execution_fixture(; dealer_limits = (0, 8), arb_limit = 1)
    book = OrderBook(1)
    maker = market_account(market, :liquidity_1)
    maker.inventory[1] = -9  # This account has room for only one more short unit.
    taker = market_account(market, :arbitrageur)

    @test post_limit_order!(book, market, maker, -3, 101.0, 1) == -1
    @test maker.open_asks[1] == 1
    @test post_limit_order!(book, market, maker, -1, 103.0, 1) == 0
    @test post_limit_order!(book, market, market_account(market, :informed), -2, 102.0, 1) == -2
    @test post_limit_order!(book, market, market_account(market, :liquidity_2), 2, 99.0, 1) == 2
    @test submit_order!(market, maker, 2, MarketOrder(-2), book) == 0
    @test isempty(market.fills) && maker.inventory[1] == -9

    # A change in the account's limit does not resize a limit order already admitted to the book.
    maker.limit = 9
    @test submit_order!(market, taker, 2, LimitOrder(3, 110.0), book; ioc = true) == 1
    @test taker.inventory[1] == 1 && maker.inventory[1] == -10
    @test iszero(maker.open_asks[1])
    @test best_resting_order(book, -1).price == 102.0 && best_resting_order(book, -1).quantity == 2
end

@testset "Funding preview" begin
    market, _ = execution_fixture(; dealer_limits = (0, 8), arb_cash = 205.0,
        unlimited_margin = false)
    book = OrderBook(1)
    first_maker = market_account(market, :liquidity_1)
    second_maker = market_account(market, :informed)
    taker = market_account(market, :arbitrageur)
    first_maker.cash = 150.0
    second_maker.cash = 250.0

    @test post_limit_order!(book, market, first_maker, -1, 100.0, 1) == -1
    @test post_limit_order!(book, market, second_maker, -1, 108.0, 1) == -1
    @test first_maker.resting_cash ≈ 100.05
    @test check_taker_order_admission(market, taker, LimitOrder(2, 120.0), book).ticks == 1
    @test isempty(market.fills) && iszero(market.venue_cash)
    @test taker.cash == 205.0 && all(iszero, taker.inventory)
    @test first_maker.cash == 150.0 && all(iszero, first_maker.inventory)
    @test [order.quantity for order in book.asks] == [1, 1]
    @test submit_order!(market, taker, 2, LimitOrder(2, 120.0), book; ioc = true) == 1
    @test only(market.fills).price == 100.0
    @test iszero(first_maker.resting_cash)
    @test best_resting_order(book, -1).price == 108.0
    @test taker.cash + first_maker.cash + second_maker.cash + market.venue_cash ≈ 605.0
end

@testset "Market orders skip their own orders within one price level" begin
    taker = Account(:taker, 1, 10)
    first_maker = Account(:first, 1, 10)
    second_maker = Account(:second, 1, 10)
    market = Market([taker, first_maker, second_maker])
    book = OrderBook(1)
    @test post_limit_order!(book, market, taker, -1, 101.0, 1) == -1
    @test post_limit_order!(book, market, first_maker, -1, 101.0, 2) == -1
    @test post_limit_order!(book, market, taker, -1, 101.0, 3) == -1
    @test post_limit_order!(book, market, second_maker, -2, 101.0, 4) == -2
    @test post_limit_order!(book, market, second_maker, -1, 102.0, 5) == -1
    own_asks = filter(order -> order.owner == taker.id, book.asks)

    # Skip the two own orders and take one unit from each other maker at the selected price.
    @test submit_order!(market, taker, 6, MarketOrder(2, 101.0), book) == 2
    @test [(fill.buyer, fill.seller, fill.price, fill.quantity) for fill in market.fills] ==
        [(taker.id, first_maker.id, 101.0, 1.0), (taker.id, second_maker.id, 101.0, 1.0)]
    @test book.asks[1:2] == own_asks && taker.open_asks[1] == 2
    @test book.asks[3].quantity == 1 && book.asks[3].time == 4

    # The next default order moves to the best price supplied by another account.
    @test submit_order!(market, taker, 7, MarketOrder(3), book) == 1
    @test submit_order!(market, taker, 8, MarketOrder(3), book) == 1
    @test book.asks == own_asks
    @test length(market.fills) == 4 && taker.open_asks[1] == 2
end

@testset "Limit orders skip their own orders across prices" begin
    taker = Account(:taker, 1, 10; starting_cash = 1_000.0)
    first_maker = Account(:first, 1, 10; starting_cash = 500.0)
    second_maker = Account(:second, 1, 10; starting_cash = 500.0)
    market = Market([taker, first_maker, second_maker]; unlimited_margin = false)
    book = OrderBook(1)
    @test post_limit_order!(book, market, second_maker, 1, 102.0, 1) == 1
    @test post_limit_order!(book, market, second_maker, 1, 101.0, 1) == 1
    @test post_limit_order!(book, market, taker, 2, 103.0, 2) == 2
    @test post_limit_order!(book, market, first_maker, 1, 104.0, 3) == 1
    own_bid = book.bids[2]
    reserved_cash = taker.resting_cash

    # A sell fills both eligible counterparties and stops at its price limit.
    @test submit_order!(market, taker, 4, LimitOrder(-4, 102.0), book) == -2
    @test [(fill.buyer, fill.seller, fill.price) for fill in market.fills] ==
        [(first_maker.id, taker.id, 104.0), (second_maker.id, taker.id, 102.0)]
    @test book.bids[1] == own_bid && book.bids[2].price == 101.0
    @test taker.open_bids[1] == 2
    @test only(book.asks).price == 102.0 && only(book.asks).quantity == 2
    @test taker.resting_cash > reserved_cash  # Each side keeps its separate reservation.
    @test submit_order!(market, taker, 5, MarketOrder(2, 102.0), book) == 0
    @test book.bids[1] == own_bid && only(book.asks).quantity == 2
end

@testset "Round both order sides to the configured grids" begin
    tick = 0.25
    maker = Account(:maker, 1, 10; quantity_tick = tick)
    taker = Account(:taker, 1, 10; quantity_tick = tick)
    market = Market([maker, taker])
    book = OrderBook(1; price_tick = 0.05, quantity_tick = tick)

    # A bid rounds down and an ask rounds up. Quantities truncate toward zero on both sides.
    @test post_limit_order!(book, market, maker, -1.24, 100.099, 1) == -1.0
    @test post_limit_order!(book, market, maker, 1.24, 99.099, 1) == 1.0
    @test only(book.asks).price ≈ 100.10
    @test only(book.bids).price ≈ 99.05
    @test only(book.bids).quantity == only(book.asks).quantity == 4

    # An incoming off-grid limit cannot fill at a worse price than the trader offered.
    @test submit_order!(market, taker, 2, LimitOrder(0.74, 100.099), book; ioc = true) == 0
    @test submit_order!(market, taker, 2, LimitOrder(-0.74, 99.099), book; ioc = true) == 0
    @test isempty(market.fills)

    # An exactly on-grid limit can trade at that price on either side.
    @test submit_order!(market, taker, 3, LimitOrder(0.74, 100.10), book) == 0.5
    @test submit_order!(market, taker, 4, LimitOrder(-0.74, 99.05), book) == -0.5
    @test [fill.price for fill in market.fills] ≈ [100.10, 99.05]
    @test [fill.quantity for fill in market.fills] == [0.5, 0.5]
    @test [fill.buyer_fee for fill in market.fills] ≈ [0.05, 0.0]
    @test taker.inventory[1] == 0
    @test only(book.bids).quantity == only(book.asks).quantity == 2
    @test submit_order!(market, taker, 5, MarketOrder(-0.24), book) == 0.0
    @test length(market.fills) == 2
    @test submit_order!(market, taker, 5, MarketOrder(-0.49, 99.05), book) == -0.25
    @test taker.inventory[1] == -1

    # Negative prices use the same directional bounds as positive prices.
    @test cancel_limit_orders!(book, market, maker) == 2
    @test post_limit_order!(book, market, maker, -0.5, -9.99, 6) == -0.5
    @test post_limit_order!(book, market, maker, 0.5, -10.01, 6) == 0.5
    @test only(book.asks).price ≈ -9.95
    @test only(book.bids).price ≈ -10.05
end

