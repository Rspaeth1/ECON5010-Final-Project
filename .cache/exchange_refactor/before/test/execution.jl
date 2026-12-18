using Test
using .FinalProject: Account, DealerSpec, Market, SpecialistObservation, quote_asset,
    OrderBook, market_account, best_bid_ask, submit_order!,
    check_taker_order_admission, MarketOrder, LimitOrder

# Build a two-asset market with known quote parameters and the venue's common fee schedule.
function execution_fixture(; dealer_limits = (8, 8), arb_limit = 10,
                           dealer_cash = (0.0, 0.0), arb_cash = 0.0, unlimited_margin = true)
    dealers = [Account(Symbol("dealer_", i), 2, dealer_limits[i]; starting_cash = dealer_cash[i])
               for i in 1:2]
    liquidity = [Account(Symbol("liquidity_", i), 2, 10) for i in 1:2]
    informed = Account(:informed, 2, 10)
    arbitrageur = Account(:arbitrageur, 2, arb_limit; starting_cash = arb_cash)
    market = Market(vcat(dealers, liquidity, [informed, arbitrageur]); unlimited_margin)
    specs = [DealerSpec(0.2, 0.5, 2.0, dealer_limits[i]) for i in 1:2]
    return market, specs
end

@testset "Cash funding and short collateral" begin
    ask = 100.0
    market, _ = execution_fixture(; dealer_cash = (500.0, 500.0), unlimited_margin = false)
    customer = market_account(market, :arbitrageur)
    dealer = market_account(market, :dealer_1)
    book = OrderBook(1)
    @test post_limit_order!(book, market, dealer, -2, ask, 0) == -2

    # The buyer must have enough cash to cover the posted price and its fee.
    customer.cash = ask + expected_fee(market.fees.taker_rate, ask) - 0.01
    @test submit_order!(market, customer, 1, MarketOrder(1), book) == 0
    customer.cash = ask + expected_fee(market.fees.taker_rate, ask)
    order = MarketOrder(2)
    admission = check_taker_order_admission(market, customer, order, book)
    @test admission.ticks == 1
    @test admission.requested == 2
    @test_throws MethodError check_taker_order_admission(market, customer, order, book,
        FinalProject.order_balance(customer, 1))
    @test customer.inventory == [0, 0] && isempty(market.fills)
    @test submit_order!(market, customer, 1, order, book) == 1
    @test customer.cash ≈ 0.0 atol = 1e-12
    @test dealer.short_collateral[1] ≈ 2 * ask
    @test dealer.open_asks[1] == only(book.asks).quantity == 1

    # The dealer needs enough cash to post a short ask before anyone can take it.
    market, _ = execution_fixture(; dealer_cash = (ask, 500.0), arb_cash = 500.0,
        unlimited_margin = false)
    dealer = market_account(market, :dealer_1)
    customer = market_account(market, :arbitrageur)
    book = OrderBook(1)
    @test post_limit_order!(book, market, dealer, -1, ask, 0) == 0
    @test submit_order!(market, customer, 1, MarketOrder(1), book) == 0
    @test isempty(market.fills) && dealer.short_collateral == [0.0, 0.0]

    # Short proceeds are part of total cash, but unavailable to take another asset.
    market, _ = execution_fixture(; dealer_cash = (500.0, 500.0), arb_cash = 250.0,
        unlimited_margin = false)
    customer = market_account(market, :arbitrageur)
    first_dealer = market_account(market, :dealer_1)
    second_dealer = market_account(market, :dealer_2)
    first_book, second_book = OrderBook(1), OrderBook(2)
    @test post_limit_order!(first_book, market, first_dealer, 2, 100.0, 0) == 2
    @test post_limit_order!(second_book, market, second_dealer, -1, 100.0, 0) == -1
    @test submit_order!(market, customer, 1, MarketOrder(-2), first_book) == -2
    proceeds = sum(fill.price * fill.quantity for fill in market.fills)
    @test customer.cash ≈ 250.0 + proceeds - expected_fee(market.fees.taker_rate, 100.0, 2.0)
    @test customer.short_collateral[1] ≈ 2 * proceeds
    @test submit_order!(market, customer, 1, MarketOrder(1), second_book) == 0

    # Cover one unit at a time, releasing its share of the collateral.
    @test post_limit_order!(first_book, market, first_dealer, -2, 95.0, 2) == -2
    @test submit_order!(market, customer, 2, MarketOrder(1), first_book) == 1
    @test customer.short_collateral[1] ≈ proceeds
    @test submit_order!(market, customer, 2, MarketOrder(1), first_book) == 1
    @test customer.inventory == [0, 0] && customer.short_collateral == [0.0, 0.0]
    @test customer.cash > 250.0
    @test sum(account.cash for account in (customer, first_dealer, second_dealer)) + market.venue_cash ≈ 1250.0
end

@testset "Each order uses cash available at submission" begin
    market, _ = execution_fixture(; dealer_cash = (500.0, 500.0), arb_cash = 110.0,
        unlimited_margin = false)
    customer = market_account(market, :arbitrageur)
    first_dealer = market_account(market, :dealer_1)
    second_dealer = market_account(market, :dealer_2)
    first_book, second_book = OrderBook(1), OrderBook(2)
    @test post_limit_order!(first_book, market, first_dealer, -1, 100.0, 0) == -1
    @test post_limit_order!(second_book, market, second_dealer, 1, 100.0, 0) == 1

    # Both orders are affordable at the start. The buy leaves too little cash to collateralize the short.
    @test check_taker_order_admission(market, customer, MarketOrder(1), first_book).ticks == 1
    @test check_taker_order_admission(market, customer, MarketOrder(-1), second_book).ticks == -1
    @test submit_order!(market, customer, 1, MarketOrder(1), first_book) == 1
    @test submit_order!(market, customer, 1, MarketOrder(-1), second_book) == 0
    @test only(market.fills).asset == 1
    @test market.venue_cash ≈ 0.15
    @test customer.cash ≈ 9.90
    @test customer.inventory == [1, 0] && customer.short_collateral == [0.0, 0.0]
    @test first_dealer.inventory == [-1, 0]
    @test second_dealer.inventory == [0, 0] && second_dealer.cash == 500.0
    @test isempty(first_book.asks) && only(second_book.bids).quantity == 1
    @test customer.cash + first_dealer.cash + second_dealer.cash + market.venue_cash ≈ 1110.0
end

@testset "Specialist quoting and fill settlement" begin
    market, specs = execution_fixture()
    customer = market_account(market, :liquidity_1)
    dealer = market_account(market, :dealer_1)
    spec = specs[1]
    reference = 100.0
    horizon = 2.0
    kappa = spec.gamma * spec.sigma^2 * horizon
    book = fixture_order_book(market, 1, reference, spec, horizon; depth = 3)
    initial_quote = quote_asset(spec, SpecialistObservation(reference, 0), horizon)
    ask_prices = [order.price for order in book.asks]
    initial_bid = best_bid_ask(book).bid

    # A single incoming limit can take two already posted levels at their respective prices.
    @test submit_order!(market, customer, 1, LimitOrder(2, ask_prices[2]), book; ioc = true) == 2
    @test [fill.price for fill in market.fills] == ask_prices[1:2]
    @test best_bid_ask(book).bid == initial_bid
    @test only(book.asks).price == ask_prices[3]
    after_buys = quote_asset(spec, SpecialistObservation(reference, dealer.inventory[1]), horizon)
    @test after_buys.bid ≈ initial_quote.bid + 2 * kappa
    @test after_buys.ask ≈ initial_quote.ask + 2 * kappa

    # The next dealer turn posts those updated quotes, then the customer can hit the new bid.
    refresh_fixture_book!(book, market, 1, reference, spec, horizon, 2; depth = 3)
    new_bid = best_bid_ask(book).bid
    @test new_bid ≈ floor(after_buys.bid / 0.01) * 0.01 - expected_fee(market.fees.maker_rate, after_buys.bid)
    @test submit_order!(market, customer, 2, MarketOrder(-1), book) == -1
    @test market.fills[end].price == new_bid
    after_sale = quote_asset(spec, SpecialistObservation(reference, dealer.inventory[1]), horizon)
    @test after_sale.bid ≈ after_buys.bid - kappa
    @test after_sale.ask ≈ after_buys.ask - kappa
    @test customer.inventory == [1, 0]
    @test dealer.inventory == [-1, 0]

    for fill in market.fills
        @test fill.buyer_after - fill.buyer_before == fill.quantity
        @test fill.seller_after - fill.seller_before == -fill.quantity
        @test fill.asset == 1
    end
    @test [fill.time for fill in market.fills] == [1, 1, 2]
    @test market.fills[1].buyer === customer.id
    @test market.fills[1].seller === dealer.id
    @test market.fills[end].buyer === dealer.id
    @test market.fills[end].seller === customer.id
    @test [fill.side for fill in market.fills] == [1, 1, -1]
    @test market.fills[1].buyer_fee == expected_fee(market.fees.taker_rate, ask_prices[1])
    @test market.fills[1].seller_fee == expected_fee(market.fees.maker_rate, ask_prices[1])
    @test market.fills[end].buyer_fee == expected_fee(market.fees.maker_rate, new_bid)
    @test market.fills[end].seller_fee == expected_fee(market.fees.taker_rate, new_bid)
    @test market.venue_cash ≈ sum(expected_fee(market.fees.maker_rate, fill.price, fill.quantity) +
        expected_fee(market.fees.taker_rate, fill.price, fill.quantity) for fill in market.fills)
    @test isapprox(dealer.cash + customer.cash + market.venue_cash, 0.0; atol = 1e-12)
end

@testset "Invalid orders preserve previous fills" begin
    market, _ = execution_fixture()
    customer = market_account(market, :arbitrageur)
    first_dealer = market_account(market, :dealer_1)
    second_dealer = market_account(market, :dealer_2)
    first_book, second_book = OrderBook(1), OrderBook(2)
    for price in (100.0, 101.0, 102.0)
        @test post_limit_order!(first_book, market, first_dealer, -1, price, 0) == -1
    end
    for price in (75.0, 74.0)
        @test post_limit_order!(second_book, market, second_dealer, 1, price, 0) == 1
    end
    @test submit_order!(market, customer, 1, LimitOrder(3, 102.0), first_book) == 3

    # The first order settles even when the next order is rejected for an invalid price.
    original_fills = copy(market.fills)
    original_venue_cash = market.venue_cash
    original_cash = customer.cash
    @test_throws ArgumentError submit_order!(market, customer, 1, LimitOrder(-2, NaN), second_book)
    @test market.fills == original_fills && market.venue_cash == original_venue_cash
    @test customer.cash == original_cash && customer.inventory == [3, 0]
    @test first_dealer.inventory == [-3, 0] && second_dealer.inventory == [0, 0]
    @test isempty(first_book.asks) && [order.price for order in second_book.bids] == [75.0, 74.0]

    @test submit_order!(market, customer, 1, LimitOrder(-2, 74.0), second_book) == -2
    @test customer.inventory == [3, -2]
    @test first_dealer.inventory == [-3, 0]
    @test second_dealer.inventory == [0, 2]
    @test [fill.asset for fill in market.fills] == [1, 1, 1, 2, 2]
    @test [fill.side for fill in market.fills] == [1, 1, 1, -1, -1]
    @test [fill.price for fill in market.fills] == [100.0, 101.0, 102.0, 75.0, 74.0]

    # Each order closes the position for its asset at the displayed price.
    @test post_limit_order!(first_book, market, first_dealer, 3, 99.0, 2) == 3
    @test post_limit_order!(second_book, market, second_dealer, -2, 76.0, 2) == -2
    @test submit_order!(market, customer, 2, MarketOrder(-3), first_book) == -3
    @test submit_order!(market, customer, 2, MarketOrder(2), second_book) == 2
    @test customer.inventory == first_dealer.inventory == second_dealer.inventory == [0, 0]
    @test customer.cash ≈ -9.0 - sum(expected_fee(market.fees.taker_rate, fill.price, fill.quantity) for fill in market.fills)
    @test isapprox(customer.cash + first_dealer.cash + second_dealer.cash + market.venue_cash, 0.0; atol = 1e-12)
end

@testset "Round-trip prices" begin
    market, _ = execution_fixture()
    customer = market_account(market, :arbitrageur)
    dealer = market_account(market, :dealer_1)
    book = OrderBook(1)
    @test post_limit_order!(book, market, dealer, -1, 100.0, 0) == -1
    @test post_limit_order!(book, market, dealer, 1, 99.0, 0) == 1
    @test submit_order!(market, customer, 1, MarketOrder(1), book) == 1
    @test submit_order!(market, customer, 1, MarketOrder(-1), book) == -1
    @test customer.inventory == [0, 0]
    @test customer.cash ≈ -1.19

    # A later posted bid makes the second round trip profitable despite the fees.
    market, _ = execution_fixture()
    customer = market_account(market, :arbitrageur)
    dealer = market_account(market, :dealer_1)
    book = OrderBook(1)
    @test post_limit_order!(book, market, dealer, -1, 100.0, 0) == -1
    @test submit_order!(market, customer, 1, MarketOrder(1), book) == 1
    @test post_limit_order!(book, market, dealer, 1, 102.0, 2) == 1
    @test submit_order!(market, customer, 2, MarketOrder(-1), book) == -1
    @test customer.inventory == [0, 0]
    @test customer.cash ≈ 1.80
end
