# Exercise the venue through submitted orders with several owners and several books.
using .FinalProject: order_queue

@testset "Exchange invariants under mixed order flow" begin
    for unlimited in (true, false)
        rng = Xoshiro(5010)
        accounts = [Account(Symbol("account_$index"), 3, 10;
            starting_cash = 200.0, quantity_tick = 0.25) for index in 1:6]
        market = Market(accounts; unlimited_margin = unlimited)
        books = [OrderBook(asset; price_tick = 0.05, quantity_tick = 0.25) for asset in 1:3]
        @testset "unlimited margin $unlimited" begin
            for time in 1:400
                customer = rand(rng, accounts)
                book = rand(rng, books)
                action = rand(rng)
                if action < 0.2
                    cancel_limit_orders!(book, market, customer)
                else
                    side = rand(rng, (-1, 1))
                    quantity = side * rand(rng, 1:12) * book.quantity_tick
                    if action < 0.65
                        order = LimitOrder(quantity, rand(rng, -100:100) * book.price_tick)
                        candidates = filter(order_queue(book, -side)) do resting
                            resting.owner != customer.id &&
                                (side > 0 ? resting.price <= order.price : resting.price >= order.price)
                        end
                    else
                        queue = order_queue(book, -side)
                        level = isempty(queue) ? nothing : rand(rng, queue).price
                        order = MarketOrder(quantity, level)
                        candidates = filter(queue) do resting
                            resting.owner != customer.id && resting.price == level
                        end
                    end

                    pending = side > 0 ? customer.open_bids[book.asset] : customer.open_asks[book.asset]
                    room = customer.limit - side * customer.inventory[book.asset] - pending
                    expected_ticks = min(round(Int, abs(quantity) / book.quantity_tick), room,
                        sum(resting.quantity for resting in candidates; init = 0))
                    own_orders = filter(resting -> resting.owner == customer.id, order_queue(book, -side))
                    before = length(market.fills)
                    filled = submit_order!(market, customer, time, order, book)
                    new_fills = market.fills[before + 1:end]
                    @test sum(fill.quantity for fill in new_fills; init = 0.0) == abs(filled)

                    # Independently consume the executed size from eligible resting orders in arrival order.
                    remaining = round(Int, abs(filled) / book.quantity_tick)
                    expected = Tuple{Symbol,Float64,Float64}[]
                    for resting in candidates
                        iszero(remaining) && break
                        ticks = min(remaining, resting.quantity)
                        push!(expected, (resting.owner, resting.price, ticks * book.quantity_tick))
                        remaining -= ticks
                    end
                    actual = [(side > 0 ? fill.seller : fill.buyer, fill.price, fill.quantity) for fill in new_fills]
                    @test actual == expected && iszero(remaining)
                    @test abs(filled) <= abs(quantity)
                    @test filter(resting -> resting.owner == customer.id, order_queue(book, -side)) == own_orders
                    if unlimited
                        @test abs(filled) == expected_ticks * book.quantity_tick
                    end
                end

                # Each resting quantity and its cash reservation must be represented exactly once.
                for account in accounts
                    reserved_cash = 0.0
                    for current in books
                        bids = filter(resting -> resting.owner == account.id, current.bids)
                        asks = filter(resting -> resting.owner == account.id, current.asks)
                        @test account.open_bids[current.asset] == sum(resting.quantity for resting in bids; init = 0)
                        @test account.open_asks[current.asset] == sum(resting.quantity for resting in asks; init = 0)
                        reserved_cash += sum(resting.reserved_cash for resting in bids; init = 0.0)
                        reserved_cash += sum(resting.reserved_cash for resting in asks; init = 0.0)
                    end
                    @test account.resting_cash ≈ reserved_cash atol = 1e-9
                    @test all(abs.(account.inventory) .<= account.limit)
                    @test all(account.inventory .+ account.open_bids .<= account.limit)
                    @test all(account.inventory .- account.open_asks .>= -account.limit)
                    if !unlimited
                        @test account.cash + 1e-9 >= sum(account.short_collateral) + account.resting_cash
                    end
                end
                for current in books
                    @test issorted([(-resting.price, resting.time) for resting in current.bids])
                    @test issorted([(resting.price, resting.time) for resting in current.asks])
                    @test all(resting.quantity > 0 for resting in current.bids)
                    @test all(resting.quantity > 0 for resting in current.asks)
                end
                @test all(iszero, sum(account.inventory for account in accounts))
                @test sum(account.cash for account in accounts) + market.venue_cash ≈ 1_200.0 atol = 1e-8
                @test all(fill.buyer != fill.seller for fill in market.fills)
            end
        end
    end
end
