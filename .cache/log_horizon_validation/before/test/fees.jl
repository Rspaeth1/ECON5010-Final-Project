using .FinalProject: FeeSchedule, execution_fee, forecast_immediate_fills, forecast_resting_owner_balance,
    project_book_after_cancel_replace, forecast_resting_fill_balance, FilledOrderRange, order_balance,
    fee_adjusted_execution_price, fee_adjusted_limit_price, constrain_agent_order, quantity_units

@testset "Exchange fee configuration" begin
    @test FeeSchedule().maker_rate == 0.0005
    @test FeeSchedule().taker_rate == 0.001
    @test !(:fee in fieldnames(Account))
    config = dgp_fixture(mutate = settings -> delete!(settings, "exchange"))
    @test initialize_market(config).fees.maker_rate == 0.0005
    for value in (-0.1, Inf, NaN, true, "0.001")
        @test_throws ArgumentError dgp_fixture(mutate = settings ->
            (settings["exchange"]["taker_fee_rate"] = value))
    end
    @test_throws ArgumentError dgp_fixture(mutate = settings -> (settings["dealer"]["fee"] = 0.01))
    for key in ("liquidity_fee", "informed_fee", "arbitrageur_fee")
        @test_throws ArgumentError dgp_fixture(mutate = settings -> (settings["flow"][key] = 0.01))
    end
end

@testset "Liquidity role determines each execution fee" begin
    # Names do not determine liquidity roles: a limit can take now and make on its remainder later.
    resting = Account(:informed_named_maker, 1, 10)
    arriving = Account(:dealer_named_taker, 1, 10)
    later = Account(:later, 1, 10)
    market = Market([resting, arriving, later])
    book = OrderBook(1)
    @test post_limit_order!(book, market, resting, -3, 123.45, 0) == -3
    @test market.venue_cash == 0.0 && resting.cash == 0.0
    @test submit_order!(market, arriving, 1, LimitOrder(5, 124.0), book) == 3
    first_fill = only(market.fills)
    @test (first_fill.price, first_fill.buyer_fee, first_fill.seller_fee) == (123.45, 0.37, 0.18)
    @test only(book.bids).quantity == 2 && only(book.bids).owner == arriving.id
    @test submit_order!(market, later, 2, MarketOrder(-2), book) == -2
    @test (last(market.fills).buyer_fee, last(market.fills).seller_fee) == (0.12, 0.24)
    @test market.venue_cash ≈ 0.91
    @test arriving.cash ≈ -123.45 * 3 - 0.37 - 124.0 * 2 - 0.12
    @test sum(account.cash for account in market.accounts) + market.venue_cash ≈ 0 atol = 1e-10
    @test all(iszero, sum(account.inventory for account in market.accounts))
    @test isempty(book.bids) && isempty(book.asks)
end

@testset "Custom rates and negative prices keep fees independent of cash direction" begin
    for price in (100.0, -100.0)
        maker, taker = Account(:maker, 1, 10), Account(:taker, 1, 10)
        market = Market([maker, taker]; fees = FeeSchedule(0.02, 0.01))
        book = OrderBook(1)
        @test post_limit_order!(book, market, maker, -1, price, 0) == -1
        @test submit_order!(market, taker, 1, MarketOrder(1), book) == 1
        @test only(market.fills).buyer_fee == 1.0
        @test only(market.fills).seller_fee == 2.0
        @test taker.cash == -price - 1.0
        @test maker.cash == price - 2.0
        @test market.venue_cash == 3.0
    end
    maker = Account(:maker, 1, 10; starting_cash = 100.05)
    market, book = Market([maker]; unlimited_margin = false), OrderBook(1)
    @test post_limit_order!(book, market, maker, 1, 100.0, 0) == 1
    @test maker.cash == 100.05 && maker.resting_cash == 100.05
    @test cancel_limit_orders!(book, market, maker) == 1
    @test maker.cash == 100.05 && iszero(maker.resting_cash) && iszero(market.venue_cash)
end

@testset "Rounded fees preserve fill boundaries and firm reservations" begin
    fees = Float64[]
    for split in (false, true)
        maker, taker = Account(:maker, 1, 20), Account(:taker, 1, 20)
        market, book = Market([maker, taker]), OrderBook(1)
        for quantity in (split ? (1, 1, 1) : (3,))
            @test post_limit_order!(book, market, maker, -quantity, 13.37, 0) == -quantity
        end
        @test submit_order!(market, taker, 1, MarketOrder(3), book) == 3
        push!(fees, market.venue_cash)
        @test all(fill.buyer_fee == expected_fee(0.001, fill.price, fill.quantity) for fill in market.fills)
        @test all(fill.seller_fee == expected_fee(0.0005, fill.price, fill.quantity) for fill in market.fills)
    end
    @test fees ≈ [0.06, 0.03]

    maker = Account(:maker, 1, 10; starting_cash = 53.50)
    taker = Account(:taker, 1, 10; starting_cash = 100.0)
    market, book = Market([maker, taker]; unlimited_margin = false), OrderBook(1)
    @test post_limit_order!(book, market, maker, -4, 13.37, 0) == -4
    @test maker.resting_cash ≈ 53.50
    @test submit_order!(market, taker, 1, MarketOrder(3), book) == 3
    @test maker.resting_cash ≈ 13.37
    @test only(book.asks).reserved_cash ≈ 13.37
    @test maker.cash ≈ sum(maker.short_collateral) + maker.resting_cash
    maker.limit = 0  # A later limit change cannot retract an already accepted firm passive.
    @test submit_order!(market, taker, 2, MarketOrder(1), book) == 1
    @test maker.inventory == [-4] && maker.resting_cash == 0
    @test [fill.seller_fee for fill in market.fills] ≈ [0.02, 0.0]
    @test maker.cash ≈ sum(maker.short_collateral)
end

@testset "Fee-aware funding and alternative ticks" begin
    maker, taker = Account(:maker, 1, 10; starting_cash = 500.0), Account(:taker, 1, 10; starting_cash = 100.09)
    market, book = Market([maker, taker]; unlimited_margin = false), OrderBook(1)
    @test post_limit_order!(book, market, maker, -2, 100.0, 0) == -2
    @test submit_order!(market, taker, 1, MarketOrder(1), book) == 0
    # A cheaper maker fee cannot let an unfunded aggressive limit become a crossed resting bid.
    @test submit_order!(market, taker, 1, LimitOrder(1, 100.0), book) == 0
    @test isempty(book.bids) && only(book.asks).quantity == 2
    taker.cash = 100.10
    order = constrain_agent_order(market, taker, MarketOrder(2), book)
    @test order.signed_quantity == 1
    @test submit_order!(market, taker, 1, order, book) == 1
    @test abs(taker.cash) < 1e-10
    @test fee_adjusted_execution_price(market, book, 1, 100.0, 1.0) == 100.10
    @test fee_adjusted_execution_price(market, book, -1, 100.0, 1.0; maker = true) == 99.95
    @test execution_fee(0.0005, 100.0, 0.5, 0.05) == 0.0
    @test execution_fee(0.001, 100.0, 0.5, 0.05) == 0.05
    @test execution_fee(0.001, -100.0, 0.5, 0.05) == 0.05
end

@testset "Generic forecasts agree with actual fees and balances" begin
    for unlimited in (false, true), instruction in (:market, :limit)
        maker = Account(:maker, 1, 20; starting_cash = 500.0)
        other = Account(:other, 1, 20; starting_cash = 500.0)
        taker = Account(:taker, 1, 20; starting_cash = 500.0)
        market, book = Market([maker, other, taker]; unlimited_margin = unlimited), OrderBook(1)
        @test post_limit_order!(book, market, maker, -2, 13.37, 0) == -2
        @test post_limit_order!(book, market, other, -1, 13.37, 0) == -1
        @test post_limit_order!(book, market, maker, -3, 14.05, 0) == -3
        order = instruction === :market ? MarketOrder(5) : LimitOrder(5, 15.0)
        forecast = forecast_immediate_fills(market, taker, order, book, order_balance(taker, 1))
        maker_after, _ = forecast_resting_owner_balance(market, book, maker, taker.id, forecast)
        other_after, _ = forecast_resting_owner_balance(market, book, other, taker.id, forecast)
        @test isempty(market.fills) && taker.cash == 500.0
        @test submit_order!(market, taker, 1, order, book) == quantity_units(taker, forecast.ticks)
        @test order_balance(taker, 1) == forecast.balance
        @test order_balance(maker, 1) == maker_after
        @test order_balance(other, 1) == other_after
    end
end

@testset "Shared replacement forecasts preserve caller order and partial-fill fees" begin
    for reverse in (false, true)
        owner, passive = Account(:owner, 1, 20; starting_cash = 500.0), Account(:passive, 1, 20; starting_cash = 500.0)
        market, book = Market([owner, passive]; unlimited_margin = false), OrderBook(1)
        @test post_limit_order!(book, market, passive, 2, 10.0, 0) == 2
        @test post_limit_order!(book, market, passive, -2, 11.0, 0) == -2
        orders = reverse ? (LimitOrder(2, 11.0), LimitOrder(-2, 10.0)) :
            (LimitOrder(-2, 10.0), LimitOrder(2, 11.0))
        future = project_book_after_cancel_replace(market, owner, 1, book, 0, FilledOrderRange(), order_balance(owner, 1), orders)
        predicted = forecast_resting_fill_balance(market, passive, order_balance(passive, 1), future)
        @test [fill.side for fill in future.bids.passive_fills] == (reverse ? [-1, 1] : [1, -1])
        @test isempty(market.fills) && passive.cash == 500.0
        submit_order!(market, owner, 1, ReplaceOrders(orders), book)
        @test order_balance(passive, 1) == predicted
    end
    owner, passive = Account(:owner, 1, 20), Account(:passive, 1, 20)
    market, book = Market([owner, passive]), OrderBook(1)
    @test post_limit_order!(book, market, passive, -3, 13.37, 0) == -3
    orders = (LimitOrder(1, 13.37), LimitOrder(1, 13.37))
    future = project_book_after_cancel_replace(market, owner, 1, book, 0, FilledOrderRange(), order_balance(owner, 1), orders)
    predicted = forecast_resting_fill_balance(market, passive, order_balance(passive, 1), future)
    submit_order!(market, owner, 1, ReplaceOrders(orders), book)
    @test order_balance(passive, 1) == predicted
    @test [fill.seller_fee for fill in market.fills] == [0.0, 0.0]
end

@testset "Informed profitability includes both execution fees" begin
    quantities = Float64[]
    for fees in (FeeSchedule(0, 0), FeeSchedule())
        maker, trader = Account(:maker, 1, 10), Account(:trader, 1, 10)
        market, book = Market([maker, trader]; fees), OrderBook(1)
        spec = DealerSpec(0.1, 0.0, 1e20, 10)
        dealer = Dealer(maker, 1, spec, 1.0, 1, 100.0, FinalProject.Quote(NaN, NaN))
        orders = FinalProject.dealer_order(dealer, book, 100.0, market, 0)
        submit_order!(market, maker, 0, orders, book)
        signal = ShockSignal(0, 1, 0.002)
        quantity = FinalProject.profitable_entry_quantity(market, trader, 1.0, book, signal,
            100.0 * expm1(signal.next_jump), dealer, FinalProject.market_order_at_best_price, FinalProject.market_order_at_best_price)
        push!(quantities, quantity)
        @test isempty(market.fills) && iszero(trader.inventory[1])
        target = quote_asset(spec, SpecialistObservation(100.0, 0.0), 1.0)
        @test fee_adjusted_execution_price(market, book, 1, first(book.bids).price, 1.0; maker = true) <= target.bid
        @test fee_adjusted_execution_price(market, book, -1, first(book.asks).price, 1.0; maker = true) >= target.ask
    end
    @test quantities == [1.0, 0.0]
end
