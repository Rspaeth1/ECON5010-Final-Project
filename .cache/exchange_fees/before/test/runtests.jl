using FinalProject
using Random
using Test

# Submit a fixture limit and report how much quantity it added to the resting book.
function post_limit_order!(book, market, maker, quantity, price, time)
    side = quantity < 0 ? -1 : 1
    reserved = side > 0 ? maker.open_bids : maker.open_asks
    before = reserved[book.asset]
    FinalProject.submit_order!(market, maker, time, FinalProject.LimitOrder(quantity, price), book)
    return FinalProject.quantity_units(maker, side * (reserved[book.asset] - before))
end

# Give the fixtures a dealer ladder by routing the strategy's instructions through the executor.
function refresh_fixture_book!(book, market, asset, reference_price, spec, horizon, time; depth = 1)
    account = FinalProject.market_account(market, Symbol("dealer_$asset"))
    ladder = FinalProject.dealer_ladder(account, book, reference_price, spec, horizon, depth)
    FinalProject.submit_order!(market, account, time, FinalProject.ReplaceOrders(ladder), book)
    return book
end

function fixture_order_book(market, asset, reference_price, spec, horizon, time = 0;
                            depth = 1, price_tick = 0.01)
    account = FinalProject.market_account(market, Symbol("dealer_$asset"))
    book = FinalProject.OrderBook(asset; price_tick, quantity_tick = account.quantity_tick)
    return refresh_fixture_book!(book, market, asset, reference_price, spec, horizon, time; depth)
end

# Check the book and its fills before running the simulation tests.
include("execution.jl")
include("order_book.jl")
include("book_views.jl")
include("simulation.jl")
include("reference_prices.jl")
include("reporting.jl")
include("exchange_invariants.jl")
