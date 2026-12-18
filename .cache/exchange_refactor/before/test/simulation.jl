using TOML
using .FinalProject: PrimitivePaths, PublicObservation, ShockSignal, InformedTradingState, InformedTrader, Dealer,
    first_asset, hedge_ratio, informed_jump_signal, initialize_market, market_account,
    execute_agent_turn!, informed_turn_state, latency_schedule, quote_asset, SpecialistObservation,
    OrderBook, MarketOrder, submit_order!, sample_liquidity_price_level, liquidity_market_order,
    tick_count, Account, Market, TradingAgent, TradingContext, AgentContext, MarketEvent, time_index, LimitOrder,
    marked_wealth, realized_pnl, best_bid_ask, cancel_limit_orders!

import .FinalProject: agent_group, agent_assets, agent_order, batch_agent_turns, record_order_result!,
    opening_order, agent_turn_state

# Bound regression runs independently of the research horizon in the editable config.
function simulation_fixture_settings()
    settings = rebase_settings(TOML.parsefile(joinpath(@__DIR__, "..", "configs", "baseline.toml")), 1.0)
    settings["run"]["periods"] = 240
    return settings
end

# Keep one consistent configuration for fixtures that share paths and order draws.
const simulation_fixture_text = sprint(TOML.print, simulation_fixture_settings())
const baseline_config = mktemp() do file, io
    write(io, simulation_fixture_text)
    close(io)
    load_config(file)
end

# Post one ask ahead of the baseline dealer's resting ask on the first step.
struct TestPassiveAgent <: TradingAgent
    account::Account
end

agent_group(::TestPassiveAgent) = :test_maker
agent_assets(::TestPassiveAgent, ::Int) = 1:1

function agent_order(::TestPassiveAgent, context::AgentContext, asset::Int)
    context.time == 0 || return nothing
    book = context.books[asset]
    return LimitOrder(-1.0, first(book.asks).price - book.price_tick)
end

@testset "Ranked turns can add a passive policy" begin
    # The ranker accepts a configured group independently of the baseline agent types.
    settings = simulation_fixture_settings()
    settings["latency"]["group_order"] = ["dealer", "test_maker", "liquidity", "informed", "arbitrageur"]
    settings["margin"]["bankrolls"] = Dict("extra_maker" => 500.0)
    config = mktemp() do file, io
        TOML.print(io, settings)
        close(io)
        load_config(file)
    end
    draws = draw_primitives(Xoshiro(config.seed), config; events = MarketEvent[])
    fill!(draws.liquidity_arrivals, 1.0)
    draws.liquidity_arrivals[1, 1] = 0.0
    draws.liquidity_price_draws[1, 1] = 0.0  # Take the best ask after the new policy posts.
    draws.liquidity_sizes[1, 1] = 1.0
    @test_throws ArgumentError initialize_market(config)  # The named additional account has yet to be registered.
    passive = TestPassiveAgent(FinalProject.open_agent_account(config, :extra_maker, 2))
    @test passive.account.cash == 500.0
    result = simulate(config, reference_path(config, draws), draws; additional_agents = [passive])
    fill = only(result.fills)
    @test (fill.seller, fill.buyer, fill.quantity) == (:extra_maker, :liquidity_1, 1.0)
    @test passive.account.inventory[1] == -1
    @test only(turn.rank for rank in result.latency_schedule for turn in rank if turn.agent == :extra_maker) == 2
end

# Send two distinct orders during the same ranked turn and record each result.
struct TestMultiAssetAgent <: TradingAgent
    account::Account
    fills::Vector{Float64}
end

agent_group(::TestMultiAssetAgent) = :arbitrageur
agent_assets(::TestMultiAssetAgent, ::Int) = 1:2
batch_agent_turns(::TestMultiAssetAgent) = true

function agent_order(::TestMultiAssetAgent, context::AgentContext, asset::Int)
    context.time == 0 || return nothing
    # The first book has one unit at the best ask. The second has no bid at the requested price.
    return asset == 1 ? MarketOrder(2) : MarketOrder(-1, 0.01)
end

function record_order_result!(agent::TestMultiAssetAgent, ::AgentContext, request, cursor, filled)
    push!(agent.fills, filled)
    return
end

@testset "Orders on different assets report independent fills" begin
    config = baseline_config
    draws = draw_primitives(Xoshiro(config.seed), config; events = MarketEvent[])
    fill!(draws.liquidity_arrivals, 1.0)
    trader = TestMultiAssetAgent(Account(:multi_asset, 2 * length(config.pairs), 2), Float64[])
    result = simulate(config, reference_path(config, draws), draws; additional_agents = [trader])
    fill = only(result.fills)
    @test (fill.asset, fill.buyer, fill.quantity) == (1, :multi_asset, 1.0)
    @test trader.fills == [1.0, 0.0]
    @test trader.account.inventory == [1, 0, 0, 0]
end

# Record the market view supplied to each policy callback.
struct TestBookViewAgent <: TradingAgent
    account::Account
    observed::Vector{FinalProject.Quote}
end

function opening_order(agent::TestBookViewAgent, context)
    push!(agent.observed, best_bid_ask(context.books[1]))
    return nothing
end

function agent_turn_state(agent::TestBookViewAgent, context)
    push!(agent.observed, best_bid_ask(context.books[1]))
    return 1
end

function agent_order(agent::TestBookViewAgent, context, asset::Int)
    push!(agent.observed, best_bid_ask(context.books[asset]))
    return MarketOrder(1)
end

function record_order_result!(agent::TestBookViewAgent, context, request, cursor, filled)
    push!(agent.observed, best_bid_ask(context.books[request.asset]))
    return
end

@testset "All policy callbacks receive owner-filtered books" begin
    config = baseline_config
    draws = draw_primitives(Xoshiro(config.seed), config)
    viewer = Account(:viewer, 4, 10)
    other = Account(:other, 4, 10)
    market = Market([viewer, other])
    books = [OrderBook(asset) for asset in 1:4]
    @test post_limit_order!(books[1], market, viewer, -1, 99.0, 0) == -1
    @test post_limit_order!(books[1], market, other, -1, 101.0, 0) == -1
    agent = TestBookViewAgent(viewer, FinalProject.Quote[])
    context = TradingContext(market, config, reference_path(config, draws), draws, books, 1)
    FinalProject.execute_opening_turn!(agent, context)
    execute_agent_turn!(agent, context, 1:1)
    @test length(agent.observed) == 4
    @test all(quotes.ask == 101.0 for quotes in agent.observed[1:3])
    @test isnan(last(agent.observed).ask)
    @test only(market.fills).seller == other.id && only(market.fills).price == 101.0
    @test only(books[1].asks).owner == viewer.id && viewer.open_asks[1] == 1
end

@testset "Per-asset latency" begin
    config = baseline_config
    draws = draw_primitives(Xoshiro(config.seed), config; events = [MarketEvent(1, 1.0, 1, 5, 0.05)])
    # Make every first-period liquidity trader sell one unit and reveal a profitable up jump.
    draws.liquidity_arrivals[:, 1] .= 0.0
    draws.liquidity_price_draws[:, 1] .= 0.9  # Pick the bid after the ask.
    draws.liquidity_sizes[:, 1] .= 1
    path = reference_path(config, draws)
    baseline = simulate(config, path, draws)
    @test [batch[1].group for batch in baseline.latency_schedule] ==
        [:dealer, :liquidity, :informed, :arbitrageur]
    @test [batch[1].rank for batch in baseline.latency_schedule] == collect(1:4)

    # A second liquidity account takes its own rank within the same group.
    larger_roster = [[:dealer_1 => :dealer, :liquidity_1 => :liquidity,
        :liquidity_extra => :liquidity, :informed => :informed, :arbitrageur => :arbitrageur]]
    expanded = latency_schedule(config.latency, larger_roster, Xoshiro(1))
    @test [only(batch).agent for batch in expanded] ==
        [:dealer_1, :liquidity_1, :liquidity_extra, :informed, :arbitrageur]

    # Give the informed trader an earlier turn on just the first asset.
    base_text = simulation_fixture_text
    mktemp() do file, io
        print(io, base_text, "\n[[latency.asset_orders]]\nasset = 1\n",
            "agents = [\"dealer_1\", \"informed\", \"liquidity_1\", \"arbitrageur\"]\n")
        close(io)
        varied = simulate(load_config(file), path, draws)
        @test first(fill for fill in baseline.fills if fill.time == 0 && fill.asset == 1).seller == :liquidity_1
        @test first(fill for fill in varied.fills if fill.time == 0 && fill.asset == 1).buyer == :informed
        @test first(fill for fill in varied.fills if fill.time == 0 && fill.asset == 2).seller == :liquidity_2
    end

    mktemp() do file, io
        # Changing only the rank seed leaves the reference and liquidity draws fixed.
        random_text = replace(base_text, "mode = \"fixed\"" => "mode = \"random\"\nseed = 10")
        print(io, random_text)
        close(io)
        randomized = load_config(file)
        assigned = simulate(randomized, path, draws)
        @test simulate(randomized, path, draws).latency_schedule == assigned.latency_schedule
        for asset in eachindex(config.dealers)
            @test [turn.rank for batch in assigned.latency_schedule for turn in batch if turn.asset == asset] ==
                collect(1:4)
        end
        write(file, replace(random_text, "seed = 10" => "seed = 11"))
        @test simulate(load_config(file), path, draws).latency_schedule != assigned.latency_schedule
        fresh_draws = draw_primitives(Xoshiro(randomized.seed), randomized)
        @test fresh_draws.factor_return_increments == draw_primitives(Xoshiro(config.seed), config).factor_return_increments
        @test fresh_draws.liquidity_sizes[:, 2:end] == draws.liquidity_sizes[:, 2:end]
    end
end

@testset "Resting quotes across dealer turns" begin
    config = baseline_config
    draws = draw_primitives(Xoshiro(config.seed), config; events = MarketEvent[])
    # Only asset 1 receives a buy order on date 2. Move its reference before anyone trades that date.
    fill!(draws.liquidity_arrivals, 1.0)
    fill!(draws.factor_return_increments, 0.0)
    draws.liquidity_arrivals[1, 2] = 0.0
    draws.liquidity_sizes[1, 2] = 2
    draws.liquidity_price_draws[1, 2] = 0.375  # Pick the second ask from two asks and two bids.
    draws.factor_return_increments[1, 1:20] .= 0.4
    path = reference_path(config, draws)
    dealer = config.dealers[1]
    horizon = config.dealer_horizon
    old_quote = quote_asset(dealer, SpecialistObservation(path.reference_prices[1, 1], 0), horizon)
    new_quote = quote_asset(dealer, SpecialistObservation(path.reference_prices[1, 2], 0), horizon)
    @test old_quote.ask != new_quote.ask
    tick = config.price_tick

    settings = simulation_fixture_settings()
    settings["book"]["depth"] = 2
    mktemp() do file, io
        TOML.print(io, settings)
        close(io)
        baseline = simulate(load_config(file), path, draws)
        @test length(baseline.fills) == 1
        @test baseline.fills[1].price ≈ (tick_count(new_quote.ask, tick, RoundUp) + 1) * tick +
            expected_fee(config.exchange_fees.maker_rate, new_quote.ask)

        open(file, "a") do out
            print(out, "\n[[latency.asset_orders]]\nasset = 1\n",
                "agents = [\"liquidity_1\", \"dealer_1\", \"informed\", \"arbitrageur\"]\n")
        end
        early = simulate(load_config(file), path, draws)
        @test length(early.fills) == 1
        @test early.fills[1].price ≈ (tick_count(old_quote.ask, tick, RoundUp) + 1) * tick +
            expected_fee(config.exchange_fees.maker_rate, old_quote.ask)
        @test early.fills[1].quantity == 1
        # The other requested unit is unfilled. Only the dealer's turn brings in the new reference.
        current_quote = quote_asset(dealer, SpecialistObservation(path.reference_prices[1, 2], -1), horizon)
        @test early.closing_quotes[1, 2].ask ≈ tick_count(current_quote.ask, tick, RoundUp) * tick +
            expected_fee(config.exchange_fees.maker_rate, current_quote.ask)
    end
end

@testset "Liquidity price and volume draws" begin
    settings = simulation_fixture_settings()
    settings["book"]["depth"] = 3
    flow = settings["flow"]
    flow["liquidity_min_size"] = 2
    flow["liquidity_max_size"] = 5
    mktemp() do file, io
        TOML.print(io, settings)
        close(io)
        config = load_config(file)
        draws = draw_primitives(Xoshiro(config.seed), config)
        @test extrema(draws.liquidity_sizes) == (2, 5)
        market = initialize_market(config)
        spec = config.dealers[1]
        book = fixture_order_book(market, 1, 100.0, spec, config.dealer_horizon;
            depth = config.book_depth, price_tick = config.price_tick)
        @test length(book.asks) == length(book.bids) == 3

        # Give all six distinct resting prices equal probability. The selected side sets the direction.
        levels = [sample_liquidity_price_level(config.flow, book, (index - 0.5) / 6) for index in 1:6]
        @test [level.price for level in levels] == [order.price for order in vcat(book.asks, book.bids)]
        @test [level.side for level in levels] == [1, 1, 1, -1, -1, -1]

        # Put all mass on the second price level and on three units.
        flow["liquidity_price_distribution"] = "weighted"
        flow["liquidity_price_weights"] = [0.0, 1.0, 0.0]
        flow["liquidity_volume_distribution"] = "weighted"
        flow["liquidity_volume_weights"] = [0.0, 1.0, 0.0, 0.0]
        open(file, "w") do out
            TOML.print(out, settings)
        end
        weighted = load_config(file)
        weighted_draws = draw_primitives(Xoshiro(weighted.seed), weighted)
        @test all(==(3), weighted_draws.liquidity_sizes)
        @test weighted_draws.liquidity_price_draws == draws.liquidity_price_draws
        @test weighted_draws.factor_return_increments == draws.factor_return_increments
        @test sample_liquidity_price_level(weighted.flow, book, 0.0).price == book.asks[2].price
        @test sample_liquidity_price_level(weighted.flow, book, 0.75).price == book.bids[2].price

        # Count a shared price once, but include both makers' quantities in the request.
        best_ask = first(book.asks).price
        @test post_limit_order!(book, market, market_account(market, :informed), -4, best_ask, 1) == -4
        extra_ask = last(book.asks).price + 2 * book.price_tick
        @test post_limit_order!(book, market, market_account(market, :informed), -1, extra_ask, 1) == -1
        @test sample_liquidity_price_level(config.flow, book, 3.5 / 7).price ≈ extra_ask
        draws.liquidity_arrivals[1, 1] = 0.0
        draws.liquidity_price_draws[1, 1] = 0.0
        draws.liquidity_sizes[1, 1] = 2.0
        order = liquidity_market_order(config.flow, book, draws, 1, 0)
        @test order.level == best_ask
        @test order.signed_quantity == 2.0
        @test submit_order!(market, market_account(market, :liquidity_1), 1, order, book) == 2.0
        @test [fill.quantity for fill in market.fills] == [1.0, 1.0]
        @test all(fill -> fill.price == best_ask, market.fills)
        # If the random size is larger, the same market order is capped at the selected level.
        draws.liquidity_sizes[1, 1] = 4.0
        order = liquidity_market_order(config.flow, book, draws, 1, 0)
        @test order.signed_quantity == 3.0
        @test order.level == best_ask
        @test submit_order!(market, market_account(market, :liquidity_1), 1, order, book) == 3.0
        @test first(book.asks).price > best_ask

        # Verify fractional quantity ticks through the normal config and simulation.
        settings["book"]["quantity_tick"] = 0.25
        flow["liquidity_min_size"] = 0.5
        flow["liquidity_max_size"] = 1.25
        open(file, "w") do out
            TOML.print(out, settings)
        end
        fractional = load_config(file)
        fractional_draws = draw_primitives(Xoshiro(fractional.seed), fractional)
        @test all(==(0.75), fractional_draws.liquidity_sizes)
        run = simulate(fractional, reference_path(fractional, fractional_draws), fractional_draws)
        @test !isempty(run.fills)
        @test all(fill -> fill.quantity == 0.25, run.fills)
        @test sum(account.cash for account in run.accounts) ≈ 0 atol = 1e-8
        @test all(iszero, sum(account.inventory for account in run.accounts))
    end
end

@testset "Liquidity requests respect the live account" begin
    config = baseline_config
    draws = draw_primitives(Xoshiro(config.seed), config)
    draws.liquidity_arrivals[1, 1] = 0.0
    draws.liquidity_price_draws[1, 1] = 0.0
    draws.liquidity_sizes[1, 1] = 3.0
    path = reference_path(config, draws)
    market, _ = execution_fixture(; dealer_cash = (500.0, 500.0), unlimited_margin = false)
    account = market_account(market, :liquidity_1)
    account.cash = 100.10
    trader = FinalProject.LiquidityTrader(account, 1)
    books = [OrderBook(1), OrderBook(2)]
    @test post_limit_order!(books[1], market, market_account(market, :dealer_1), -3, 100.0, 0) == -3
    context = TradingContext(market, config, path, draws, books, 0)
    @test agent_order(trader, FinalProject.agent_context(context, trader), 1).signed_quantity == 1.0  # Cash funds one unit.
    @test isempty(market.fills) && iszero(account.inventory[1])
    market.unlimited_margin = true
    account.limit = 1
    order = agent_order(trader, FinalProject.agent_context(context, trader), 1)
    @test order.signed_quantity == 1.0  # Position room still limits the request.
    @test submit_order!(market, account, 1, order, books[1]) == 1.0
    @test isnothing(agent_order(trader, FinalProject.agent_context(context, trader), 1))
end

@testset "Starting bankrolls" begin
    @test baseline_config.margin.unlimited
    @test isempty(baseline_config.margin.bankrolls)
    mktemp() do file, io
        # Use a different bankroll on each kind of account and leave some accounts out.
        print(io, simulation_fixture_text, "\n[margin.bankrolls]\n",
            "dealer_2 = 300\nliquidity_1 = 200\ninformed = 1000\narbitrageur = 500\n")
        close(io)
        config = load_config(file)
        market = initialize_market(config)
        @test [market_account(market, Symbol("dealer_$asset")).cash for asset in 1:4] == [0, 300, 0, 0]
        @test [market_account(market, Symbol("liquidity_$asset")).cash for asset in 1:4] == [200, 0, 0, 0]
        @test market_account(market, :informed).cash == 1000
        @test market_account(market, :arbitrageur).cash == 500
        @test market.venue_cash == 0

        # Trading transfers the same initial cash among customers, dealers, and the venue.
        draws = draw_primitives(Xoshiro(config.seed), config)
        result = simulate(config, reference_path(config, draws), draws)
        @test sum(account.cash for account in result.accounts) ≈ 2000

        # Switch on the bankroll check through the same config used by the main run.
        write(file, replace(read(file, String), "unlimited = true" => "unlimited = false"))
        funded = load_config(file)
        @test !initialize_market(funded).unlimited_margin
        funded_result = simulate(funded, reference_path(funded, draws), draws)
        @test sum(account.cash for account in funded_result.accounts) ≈ 2000
    end
end

@testset "Market replay and observation boundary" begin
    config = baseline_config  # Use the same settings for both runs.
    draws = draw_primitives(Xoshiro(config.seed), config)  # Hold the primitive draws fixed.
    path = reference_path(config, draws)  # Both markets face the same fundamentals.
    # Run twice to check the quotes, fills, and dealer inventories match.
    baseline = simulate(config, path, draws)
    replay = simulate(config, path, draws)

    # Price columns, order draws, closes, and fills all use the same integer clock.
    timestamps = simulation_timestamps(config)
    @test timestamps == 0:config.periods
    @test timestamps == simulation_timestamps(path)
    @test length(timestamps) == size(draws.liquidity_arrivals, 2)
    @test timestamps == simulation_timestamps(baseline)
    @test [obs.time for obs in baseline.observations] == timestamps
    @test all(fill -> fill.time in timestamps, baseline.fills)
    @test issorted(fill.time for fill in baseline.fills)

    @test baseline.fills == replay.fills
    @test baseline.dealer_inventory == replay.dealer_inventory
    @test baseline.closing_quotes == replay.closing_quotes
    # The venue is included in the terminal accounts, so all cash should sum to zero.
    @test sum(a.cash for a in baseline.accounts) ≈ 0 atol = 1e-8
    @test all(iszero, sum(a.inventory for a in baseline.accounts))
    @test last(baseline.venue_cash) ≈ sum(f.buyer_fee + f.seller_fee for f in baseline.fills)

    # The market release exposes the close. The path and ledger carry private information.
    @test fieldnames(PublicObservation) == (:time, :quotes)
    @test fieldnames(ShockSignal) == (:time, :jump_time, :next_jump, :event_time)
    @test all(t -> baseline.observations[time_index(t)].quotes == baseline.closing_quotes[:, time_index(t)], timestamps)

    # An extra fill changes the resting queues without changing any exogenous inputs.
    market = initialize_market(config)
    books = [fixture_order_book(market, asset, path.reference_prices[asset, 1], spec, config.dealer_horizon)
        for (asset, spec) in enumerate(config.dealers)]
    original = PublicObservation(1, best_bid_ask.(books))
    before = reference_path(config, draws)  # Fundamentals prior to the extra fill
    trader = market_account(market, :informed)
    @test submit_order!(market, trader, 1, MarketOrder(1), books[1]) == 1
    @test submit_order!(market, trader, 1, MarketOrder(-1), books[2]) == -1
    after = reference_path(config, draws)  # Recompute from those same draws after the trade.
    @test before.reference_prices == after.reference_prices
    @test before.spread_targets == after.spread_targets
    @test before.market_jump_returns == after.market_jump_returns
    updated = PublicObservation(1, best_bid_ask.(books))
    @test isfinite(original.quotes[1].ask) && isnan(updated.quotes[1].ask)
    @test isfinite(original.quotes[2].bid) && isnan(updated.quotes[2].bid)
end

@testset "Input dimensions fail before execution" begin
    config = baseline_config
    draws = draw_primitives(Xoshiro(config.seed), config)
    path = reference_path(config, draws)
    trader = TestMultiAssetAgent(Account(:multi_asset, 2 * length(config.pairs), 2), Float64[])
    ending = pop!(draws.mesh)
    @test_throws ArgumentError reference_path(config, draws)
    @test_throws ArgumentError simulate(config, path, draws; additional_agents = [trader])
    @test isempty(trader.fills) && iszero(trader.account.cash) && all(iszero, trader.account.inventory)
    push!(draws.mesh, ending)
    pop!(path.market_log_prices)
    @test_throws ArgumentError simulate(config, path, draws; additional_agents = [trader])
end

@testset "Order forecasts use local balances and resting quantities" begin
    maker = Account(:maker, 1, 10; starting_cash = 400.0)
    taker = Account(:taker, 1, 10; starting_cash = 300.0)
    other = Account(:other, 1, 10; starting_cash = 300.0)
    market = Market([maker, taker, other]; unlimited_margin = false)
    book = OrderBook(1)
    @test post_limit_order!(book, market, maker, -2, 100.0, 1) == -2
    @test post_limit_order!(book, market, other, -1, 102.0, 1) == -1
    reserved = maker.resting_cash

    # Forecast a market buy and its effects on the two accounts.
    starting_balance = FinalProject.order_balance(taker, 1)
    entry = FinalProject.forecast_immediate_fills(market, taker, MarketOrder(1), book, starting_balance)
    maker_after, filled_orders = FinalProject.forecast_resting_owner_balance(market, book, maker, taker.id, entry)
    @test entry.ticks == entry.balance.inventory == 1
    @test entry.balance.cash ≈ 199.90
    @test maker_after.inventory == -1 && maker_after.asks == 1
    @test maker_after.cash ≈ 499.95
    @test maker_after.collateral ≈ 200.0

    # The projected book replaces one maker's quote and retains the other maker's ask.
    replacements = (LimitOrder(1, 99.0), LimitOrder(-1, 101.0))
    future = FinalProject.project_book_after_cancel_replace(market, maker, 2, book, 1,
        filled_orders, maker_after, replacements)
    @test only(future.bids).price == 99.0
    @test [order.price for order in future.asks] == [101.0, 102.0]
    exit_order = MarketOrder(-1)
    exit = FinalProject.forecast_immediate_fills(market, taker, exit_order, future, entry.balance)
    @test exit.ticks == -1 && exit.balance.inventory == 0
    @test exit.balance.cash ≈ 298.81
    @test_throws MethodError FinalProject.check_taker_order_admission(market, taker, exit_order, future)
    @test_throws MethodError submit_order!(market, taker, 2, exit_order, future)

    # A crossing replacement can consume a surviving ask and leave a resting remainder.
    crossing = FinalProject.project_book_after_cancel_replace(market, maker, 2, book, 1,
        filled_orders, maker_after, (LimitOrder(2, 103.0),))
    @test isempty(crossing.asks)
    @test (only(crossing.bids).price, only(crossing.bids).quantity) == (103.0, 1)

    @test isempty(market.fills) && market.venue_cash == 0.0
    @test [order.quantity for order in book.asks] == [2, 1]
    @test isempty(book.bids)
    @test maker.resting_cash == reserved && maker.cash == 400.0 && all(iszero, maker.inventory)
    @test taker.cash == 300.0 && all(iszero, taker.inventory)

    # Forecast a fill across the taker's own resting ask, which stays in the projected book.
    taker.cash = 500.0
    @test post_limit_order!(book, market, taker, -1, 101.0, 3) == -1
    start = FinalProject.order_balance(taker, 1)
    entry = FinalProject.forecast_immediate_fills(market, taker, LimitOrder(3, 102.0), book, start)
    maker_after, filled_orders = FinalProject.forecast_resting_owner_balance(market, book, maker, taker.id, entry)
    @test entry.ticks == 3 && maker_after.inventory == -2
    future = FinalProject.project_book_after_cancel_replace(market, maker, 4, book, 1,
        filled_orders, maker_after, ())
    @test only(future.asks) == book.asks[2]
    @test length(book.asks) == 3 && isempty(market.fills)

    # The dealer's projected bid can take that ask, changing the trader's balance before its exit.
    future = FinalProject.project_book_after_cancel_replace(market, maker, 4, book, 1,
        filled_orders, maker_after, (LimitOrder(1, 101.0),))
    projected = FinalProject.forecast_resting_fill_balance(market, taker, entry.balance, future)
    @test isempty(future.asks) && projected.inventory == 2 && iszero(projected.asks)
    @test projected.cash ≈ entry.balance.cash + 101.0 - 0.05
    @test length(book.asks) == 3 && taker.inventory[1] == 0 && isempty(market.fills)
end

@testset "Informed entry and shock-date exit" begin
    config = baseline_config
    prices = [100.0, 105.0, 115.0, 92.0]
    horizon = config.dealer_horizon
    draws = draw_primitives(Xoshiro(config.seed), config)
    path = reference_path(config, draws)

    # Supply a known signal while using the normal executor for the turn.
    function run_policy_turn!(agent, market, books, signal, assets = eachindex(books); kwargs...)
        turn_context = TradingContext(market, config, path, draws, books, signal.time)
        cursor = informed_turn_state(signal; kwargs...)
        return execute_agent_turn!(agent, turn_context, assets, cursor)
    end

    # Give the policy explicit dealer state and keep the orders in separate live books.
    function informed_fixture(depth = 1)
        fixture_market = initialize_market(config)
        dealers = [Dealer(market_account(fixture_market, Symbol("dealer_$asset")), asset, spec, horizon,
            depth, prices[asset], FinalProject.Quote(NaN, NaN)) for (asset, spec) in enumerate(config.dealers)]
        fixture_trader = InformedTrader(market_account(fixture_market, :informed), InformedTradingState(length(dealers)), dealers)
        fixture_books = [fixture_order_book(fixture_market, dealer.asset, prices[dealer.asset], dealer.spec, horizon;
            depth, price_tick = config.price_tick) for dealer in dealers]
        return fixture_market, fixture_trader, fixture_books
    end

    function set_quotes!(market, trader, books, references, time)
        for dealer in trader.forecast_dealers
            asset = dealer.asset
            refresh_fixture_book!(books[asset], market, asset, references[asset], dealer.spec, horizon, time;
                depth = dealer.depth)
            dealer.reference_price = references[asset]
        end
    end

    market, trader, books = informed_fixture()
    # A small jump does not cover the posted entry and projected exit prices and fees.
    run_policy_turn!(trader, market, books, ShockSignal(1, 3, 0.0001))
    @test isempty(market.fills)

    short_market, short_trader, short_books = informed_fixture()
    run_policy_turn!(short_trader, short_market, short_books, ShockSignal(1, 3, -0.05), 1:1)
    @test short_trader.account.inventory[1] == -1
    @test only(short_market.fills).seller == :informed

    signal = ShockSignal(1, 3, 0.05)
    moved_prices = prices .* exp.([loading * signal.next_jump
        for pair in config.pairs for loading in (pair.loading_1, pair.loading_2)])

    # A strategy can use a particular resting price for both the entry and the projected exit.
    targeted, target_trader, target_books = informed_fixture(2)
    target_price = target_books[1].asks[2].price
    second_ask(quantity, book) = MarketOrder(quantity, book.asks[2].price)
    read_projected_bid = Ref(false)
    function second_bid(quantity, book::OrderBook)
        read_projected_bid[] |= !(book isa FinalProject.LiveOrderBook)
        return MarketOrder(quantity, book.bids[2].price)
    end
    run_policy_turn!(target_trader, targeted, target_books, signal,
        1:1; entry_order = second_ask, exit_order = second_bid)
    @test read_projected_bid[]
    @test only(targeted.fills).price == target_price
    @test only(target_books[1].asks).price < target_price
    set_quotes!(targeted, target_trader, target_books, moved_prices, 3)
    exit_price = target_books[1].bids[2].price
    run_policy_turn!(target_trader, targeted, target_books, ShockSignal(3, 0, 0.0), 1:1; exit_order = second_bid)
    @test last(targeted.fills).price == exit_price && last(targeted.fills).seller == target_trader.account.id
    @test only(target_books[1].bids).price > exit_price

    # One remaining outside ask would block the dealer's projected replacement bid from resting.
    competing, competing_trader, competing_books = informed_fixture()
    maker = market_account(competing, :liquidity_1)
    book = competing_books[1]
    @test best_bid_ask(book).bid < prices[1] < best_bid_ask(book).ask
    @test post_limit_order!(book, competing, maker, -2, prices[1], 1) == -2
    run_policy_turn!(competing_trader, competing, competing_books, signal, 1:1)
    @test isempty(competing.fills) && iszero(competing_trader.account.inventory[1])
    @test first(book.asks).owner == maker.id && first(book.asks).quantity == 2

    # Taking that maker's entire one-unit ask frees room for the projected bid to rest.
    @test cancel_limit_orders!(book, competing, maker) == 1
    @test post_limit_order!(book, competing, maker, -1, prices[1], 1) == -1
    run_policy_turn!(competing_trader, competing, competing_books, signal, 1:1)
    @test only(competing.fills).seller == maker.id && only(competing.fills).price == prices[1]
    @test competing_trader.account.inventory[1] == 1

    # The up jump is large enough to trade one displayed unit on each asset.
    check_market, check_trader, check_books = informed_fixture()
    context = TradingContext(check_market, config, path, draws, check_books, signal.time)
    starting_asks = copy(check_books[1].asks)
    request, _ = FinalProject.next_agent_order(check_trader, FinalProject.agent_context(context, check_trader), 1:1, informed_turn_state(signal))
    @test request.asset == 1 && request.order == MarketOrder(1)
    @test isempty(check_market.fills) && all(iszero, check_trader.account.inventory)
    @test check_books[1].asks == starting_asks && all(iszero, check_trader.state.exit_dates)
    run_policy_turn!(trader, market, books, signal)
    @test all(==(1), trader.account.inventory)
    entered = copy(trader.account.inventory)
    set_quotes!(market, trader, books, prices, 2)
    run_policy_turn!(trader, market, books, ShockSignal(2, 3, 0.05))
    @test trader.account.inventory == entered
    set_quotes!(market, trader, books, moved_prices, 3)
    run_policy_turn!(trader, market, books, ShockSignal(3, 0, 0.0))
    @test all(iszero, trader.account.inventory)
    @test trader.account.cash > 0
    @test count(fill -> fill.time == 3 && fill.seller == :informed, market.fills) == sum(entered)

    # A liquidity trader consumes the first asset's only bid before the informed trader's exit.
    blocked, blocked_trader, blocked_books = informed_fixture()
    run_policy_turn!(blocked_trader, blocked, blocked_books, signal)
    set_quotes!(blocked, blocked_trader, blocked_books, moved_prices, 3)
    @test submit_order!(blocked, market_account(blocked, :liquidity_1), 3, MarketOrder(-1), blocked_books[1]) == -1
    @test isempty(blocked_books[1].bids)
    run_policy_turn!(blocked_trader, blocked, blocked_books, ShockSignal(3, 4, 0.05))
    @test blocked_trader.account.inventory == [entered[1], 0, 0, 0]
    @test blocked_trader.state.exit_dates[1] == 3

    # The next scheduled dealer turn posts a bid for the remaining exit.
    set_quotes!(blocked, blocked_trader, blocked_books, moved_prices, 4)
    run_policy_turn!(blocked_trader, blocked, blocked_books, ShockSignal(4, 0, 0.0))
    @test all(iszero, blocked_trader.account.inventory)
    @test all(iszero, blocked_trader.state.exit_dates)
end

@testset "Valuation after a partial exit" begin
    trader = Account(:trader, 2, 10)
    maker_1 = Account(:first_maker, 2, 10)
    maker_2 = Account(:second_maker, 2, 10)
    market = Market([trader, maker_1, maker_2])
    books = [OrderBook(1), OrderBook(2)]

    # Enter a long and short with ordinary orders on two different books.
    @test post_limit_order!(books[1], market, maker_1, -2, 100.0, 1) == -2
    @test post_limit_order!(books[2], market, maker_2, 2, 95.0, 1) == 2
    @test submit_order!(market, trader, 1, MarketOrder(2), books[1]) == 2
    @test submit_order!(market, trader, 1, MarketOrder(-2), books[2]) == -2

    # Close the long, then cover what the second book has available at its best ask.
    @test post_limit_order!(books[1], market, maker_1, 2, 104.0, 2) == 2
    @test post_limit_order!(books[2], market, maker_2, 1, 93.0, 2) == 1
    @test post_limit_order!(books[2], market, maker_2, -1, 94.0, 2) == -1
    @test post_limit_order!(books[2], market, maker_2, -1, 96.0, 2) == -1
    @test submit_order!(market, trader, 2, MarketOrder(-2), books[1]) == -2
    @test submit_order!(market, trader, 2, MarketOrder(2), books[2]) == 1
    @test trader.inventory == [0, -1]
    @test trader.cash ≈ 103.32
    @test realized_pnl(market.fills, trader) ≈ 8.415
    @test marked_wealth(trader, PublicObservation(2, best_bid_ask.(books))) ≈ 8.82
end

