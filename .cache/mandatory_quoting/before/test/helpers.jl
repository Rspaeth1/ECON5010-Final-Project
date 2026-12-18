# Small deterministic fixtures exercise venue mechanics independently of any policy.
function exchange_fixture(; n = 2, h = 1.0, price_tick = 0.01, limits = (200.0, 200.0, 200.0), fees = F.FeeSchedule())
    accounts = [F.Account(id, n, limit; quantity_tick = h) for (id, limit) in zip((:a, :b, :c), limits)]
    return F.Market(accounts; fees), [F.OrderBook(asset; quantity_tick = h, price_tick) for asset in 1:n]
end
send!(market, books, owner, order; asset = 1, time = 0, rank = 1, final = 4) =
    F.submit_order!(market, owner, time, rank, final, order, books[asset])
function test_context(market, books, owner; time = 0, information = nothing, published = fill(NaN, length(books)))
    return F.AgentContext(time, Tuple(F.public_snapshot(book) for book in books), F.own_snapshot(F.market_account(market, owner), books),
        market.fees, information, Tuple(published))
end
function check_exchange(market, books; cash = 0.0)
    @test sum(a.cash for a in market.accounts) + market.venue_cash ≈ cash atol = 1e-8
    for book in books
        @test book.pending_count == count(order -> order.quantity > 0, book.pending)
        @test issorted([(o.time, o.rank, o.sequence) for o in book.pending])
        @test issorted([(-o.price, F.resting_order_priority(o)...) for o in book.bids])
        @test issorted([(o.price, F.resting_order_priority(o)...) for o in book.asks])
        @test Set(keys(book.active)) == Set(o.id for o in [book.bids; book.asks; book.pending])
        @test Set(keys(book.active)) == Set(id for ids in values(book.by_owner) for id in ids)
        @test all(book.active[id].owner === owner for (owner,ids) in book.by_owner for id in ids)
        @test all(o -> o.quantity > 0 && o.asset == book.asset, values(book.active))
        @test sum(a.inventory[book.asset] for a in market.accounts) == 0
        for account in market.accounts
            bids = sum(o.quantity for o in values(book.active) if o.owner == account.id && o.side > 0; init = 0)
            asks = sum(o.quantity for o in values(book.active) if o.owner == account.id && o.side < 0; init = 0)
            @test account.open_bids[book.asset] == bids
            @test account.open_asks[book.asset] == asks
            if !isnothing(account.limit)
                @test account.inventory[book.asset] + bids <= account.limit
                @test account.inventory[book.asset] - asks >= -account.limit
            end
            own_bids = [o.price for o in book.bids if o.owner == account.id]
            own_asks = [o.price for o in book.asks if o.owner == account.id]
            @test isempty(own_bids) || isempty(own_asks) || maximum(own_bids) < minimum(own_asks)
        end
    end
    @test all(fill -> fill.buyer != fill.seller && fill.quantity > 0 && fill.price > 0, market.fills)
end
