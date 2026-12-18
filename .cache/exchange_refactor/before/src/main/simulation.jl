# Bundle the current exchange state with the inputs for this simulation's policies.
mutable struct TradingContext{C<:RunConfig,B<:AbstractVector{<:OrderBook}}
    market::Market  # Live accounts and execution ledger
    config::C  # Parameters for this run
    path::ReferencePath  # Reference prices and jump path
    draws::PrimitivePaths  # Reproducible order-flow draws
    books::B  # Live books for execution or owner-filtered book views for a policy
    time::Int  # Shared timestamp for the ranked turns
end

# Build the default participants. Each file defines its own account and policy settings.
function baseline_agents(config::RunConfig)
    dealers = [Dealer(config, asset) for asset in eachindex(config.dealers)]
    liquidity = [LiquidityTrader(config, asset) for asset in eachindex(config.dealers)]
    informed = InformedTrader(config, dealers)
    arbitrageur = Arbitrageur(config)
    return (dealers = dealers, agents = TradingAgent[dealers..., liquidity..., informed, arbitrageur])
end

# Register the supplied accounts, using the baseline participants for a default market.
function initialize_market(config::RunConfig, agents = baseline_agents(config).agents)
    market = Market(Account[agent.account for agent in agents]; unlimited_margin = config.margin.unlimited,
        fees = config.exchange_fees)
    for id in keys(config.margin.bankrolls)
        haskey(market.accounts_by_id, id) || throw(ArgumentError("unknown account in margin.bankrolls: $id"))
    end
    return market
end

# Run the baseline policies and any additional participants on the supplied market path.
function simulate(config::RunConfig, path::ReferencePath, draws::PrimitivePaths;
                  additional_agents::AbstractVector{<:TradingAgent} = TradingAgent[])
    validate(config)
    validate_draws(draws, config)
    validate_reference_path(path, config)
    timestamps = simulation_timestamps(config)
    n_assets = size(path.reference_prices, 1)
    baseline = baseline_agents(config)
    agents = isempty(additional_agents) ? baseline.agents : [baseline.agents; additional_agents]
    market = initialize_market(config, agents)
    roster = latency_roster(agents, n_assets)
    latency_seed = something(config.latency.seed, draws.latency_seed)
    schedule = latency_schedule(config.latency, roster, Xoshiro(latency_seed))  # Record ranks by account ID.
    turns = schedule_agent_turns(schedule, agents)  # Bind those ranks to the policies that will run.

    # Open with empty queues. Agents that quote before the first turn must submit real orders.
    books = [OrderBook(asset; price_tick = config.price_tick, quantity_tick = config.quantity_tick)
        for asset in 1:n_assets]
    context = TradingContext(market, config, path, draws, books, first(timestamps))
    for agent in agents
        execute_opening_turn!(agent, context)
    end

    return run_simulation!(context, turns, schedule, baseline.dealers, timestamps)
end

# Keep the typed schedule and concrete market inputs available throughout the tick loop.
function run_simulation!(context::TradingContext, turns::Vector{Vector{T}},
                         schedule, dealers, timestamps) where {T<:ScheduledTurn}
    market = context.market
    books = context.books
    periods = length(timestamps)
    n_assets = length(books)
    observations = Vector{PublicObservation}(undef, periods)
    closing_quotes = Matrix{Quote}(undef, n_assets, periods)
    dealer_inventory = zeros(n_assets, periods)
    venue_cash = zeros(periods)

    for time in timestamps
        column = time_index(time)
        context.time = time
        execute_ranked_turns!(turns, context)

        # Use the specialist's indication for any empty side in the closing report.
        reported_quotes = [reporting_bid_ask(books[asset], dealer.indication) for (asset, dealer) in enumerate(dealers)]
        observations[column] = PublicObservation(time, reported_quotes)
        closing_quotes[:, column] = reported_quotes
        for (asset, dealer) in enumerate(dealers)
            dealer_inventory[asset, column] = quantity_units(dealer.account, dealer.account.inventory[asset])
        end
        venue_cash[column] = market.venue_cash
    end

    return SimulationResult(observations, closing_quotes, dealer_inventory, venue_cash,
        market.fills, account_snapshots(market), schedule)
end
