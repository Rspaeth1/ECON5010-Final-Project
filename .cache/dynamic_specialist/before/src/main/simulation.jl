# Prepared state owns the live exchange and compact inputs; it never retains fine Brownian drivers.
mutable struct PreparedRun
    config::RunConfig
    reference::RuntimeReference
    flow::TradingInputs
    agents::Vector{TradingAgent}
    dealers::Vector{Dealer}
    market::Market
    books::Vector{OrderBook}
    schedule::Vector{Vector{LatencyTurn}}
    latency_rng::Xoshiro
    latency_history::LatencyHistory
    final_ranks::Vector{Int}
    next_tick::Int
    published_midpoints::Vector{Float64}
    collection::Symbol
    closing_quotes::Matrix{Quote}
    indications::Matrix{Float64}
    bid_quantities::Matrix{Float64}
    ask_quantities::Matrix{Float64}
    boundary_adjusted::BitMatrix
    dealer_inventory::Matrix{Float64}
    venue_cash::Vector{Float64}
    last_close::Union{Nothing,PublicObservation}
    last_plans::Vector{OrderPlan}
    message_counts::Dict{Symbol,Int}
end

# One canonical result layout is collected from the same state that the one-tick transition advances.
struct SimulationResult
    observations::ObservationHistory
    closing_quotes::Matrix{Quote}
    indicative_midpoints::Matrix{Float64}
    bid_quantities::Matrix{Float64}
    ask_quantities::Matrix{Float64}
    indication_boundary_adjusted::BitMatrix
    dealer_inventory::Matrix{Float64}
    venue_cash::Vector{Float64}
    fills::Vector{Fill}
    fill_count::Int
    accounts::Vector{AccountSnapshot}
    latency_schedule::Vector{Vector{LatencyTurn}}
    latency_history::LatencyHistory
    terminal_orders::Vector{NamedTuple}
    policies::Vector{NamedTuple}
    continuation::PreparedRun
end
simulation_timestamps(run::SimulationResult) = 0:size(run.closing_quotes, 2)-1

# Agent creation and account registration are runtime assembly, not exchange strategy branches.
function baseline_agents(config::RunConfig)
    dealers = [Dealer(config, asset) for asset in eachindex(config.dealers)]
    liquidity = [LiquidityTrader(config, asset) for asset in eachindex(config.dealers)]
    return (dealers = dealers, agents = TradingAgent[dealers..., liquidity..., InformedTrader(config), Arbitrageur(config)])
end
function initialize_market(config::RunConfig, agents = baseline_agents(config).agents; record_ledger::Bool = true)
    accounts = [open_agent_account(config, agent_id(agent), agent_limit(agent)) for agent in agents]
    market = Market(accounts; unlimited_margin = config.margin.unlimited, fees = config.exchange_fees, record_ledger)
    all(id -> haskey(market.accounts_by_id, id), keys(config.margin.bankrolls)) || throw(ArgumentError("unknown bankroll account"))
    return market
end
function latency_roster(agents, n_assets::Int)
    roster = [Pair{Symbol,Symbol}[] for _ in 1:n_assets]
    for agent in agents, asset in agent_assets(agent, n_assets)
        push!(roster[asset], agent_id(agent) => agent_group(agent))
    end
    return roster
end

# The public tuple is shared across contexts; every private tuple belongs only to this owner.
function agent_context(runtime::PreparedRun, agent::TradingAgent, public_books = Tuple(public_snapshot(book) for book in runtime.books); bootstrap::Bool = false)
    own = own_snapshot(market_account(runtime.market, agent_id(agent)), runtime.books)
    # Only opening specialists need latent information before the first ordinary cutoff.
    information = bootstrap && !(agent isa Dealer) ? nothing : authorized_information(agent, runtime.reference, runtime.flow, runtime.next_tick)
    return AgentContext(runtime.next_tick, public_books, own, runtime.market.fees,
        information, Tuple(runtime.published_midpoints))
end

# Bootstrap is completed once, before the first ordinary common observation and its policy cache updates.
function prepare_run(config::RunConfig, path::ReferencePath, flow::TradingInputs = draw_trading_inputs(config);
                     additional_agents::AbstractVector{<:TradingAgent} = TradingAgent[], collection::Symbol = :full)
    validate(config)
    validate_reference_path(path, config)
    validate_trading_inputs(flow, config)
    collection in (:full, :light) || throw(ArgumentError("collection must be full or light"))
    baseline = baseline_agents(config)
    agents = TradingAgent[baseline.agents; additional_agents]
    market = initialize_market(config, agents; record_ledger = collection === :full)
    n = length(config.dealers)
    roster = latency_roster(agents, n)
    latency_rng = Xoshiro(something(config.latency.seed, flow.latency_seed))
    # Random ranks are drawn at ordinary tick zero, after bootstrap, with no unused initialization draw.
    fixed = config.latency.mode === :fixed
    schedule = fixed ? latency_schedule(config.latency, roster, latency_rng) : Vector{LatencyTurn}[]
    latency_history = LatencyHistory(roster,config.periods;fixed,collect_history=collection===:full)
    ranks = length.(roster)
    all(>(0), ranks) || throw(ArgumentError("each asset needs an arrival schedule"))
    books = [OrderBook(asset; price_tick = config.price_tick, quantity_tick = config.quantity_tick) for asset in 1:n]
    columns = collection === :full ? config.periods + 1 : 0
    runtime = PreparedRun(config, runtime_reference(path), flow, agents, baseline.dealers, market, books, schedule, latency_rng, latency_history, ranks, 0,
        fill(NaN, n), collection, fill(Quote(NaN, NaN), n, columns), fill(NaN, n, columns), zeros(n, columns), zeros(n, columns),
        falses(n, columns), zeros(n, columns), zeros(columns), nothing, OrderPlan[], Dict(agent_id(agent) => 0 for agent in agents))
    public_books = Tuple(public_snapshot(book) for book in books)
    bootstrap = OrderPlan[]
    for agent in agents
        selected = bootstrap_plan(agent, agent_context(runtime, agent, public_books; bootstrap = true))
        validate_plan_routing(agent, selected, n)
        push!(bootstrap, materialize_plan(selected.owner, selected.messages))
    end
    for plan in bootstrap, message in plan.messages
        message isa NewOrder || throw(ArgumentError("bootstrap supports new GTC limits only"))
        message.order isa LimitOrder || throw(ArgumentError("bootstrap must be priced"))
        submit_order!(market, plan.owner, -1, 0, ranks[message.asset], message.order, books[message.asset]; bootstrap = true)
    end
    return runtime
end

# Compatibility accepts prepared fine drivers only at the boundary; the returned runtime drops them.
function prepare_run(config::RunConfig, path::ReferencePath, draws::PrimitivePaths; kwargs...)
    draws.provenance.identity == dgp_identity(config) || throw(ArgumentError("primitive provenance mismatch"))
    return prepare_run(config, path, draw_trading_inputs(config; seed = draws.seed); kwargs...)
end

# Capture plans at a common cutoff, validate ownership/routing, and materialize every message before execution.
function plan_tick!(runtime::PreparedRun)
    public_books = Tuple(public_snapshot(book) for book in runtime.books)
    plans = OrderPlan[]
    for agent in runtime.agents
        context = agent_context(runtime, agent, public_books)
        selected = agent_plan(agent, context)
        validate_plan_routing(agent, selected, length(runtime.books))
        plan = materialize_plan(selected.owner, selected.messages)
        push!(plans, plan)
    end
    runtime.last_plans = plans
    return plans
end

# Closing marks are recomputed from actual inventory and current reference, without changing any book.
function collect_close!(runtime::PreparedRun)
    n, time = length(runtime.books), runtime.next_tick
    quotes, indications, bid_sizes, ask_sizes, boundaries = Quote[], Float64[], Float64[], Float64[], Bool[]
    for asset in 1:n
        book = runtime.books[asset]
        quote_record = best_bid_ask(book)
        bid, ask = price_levels(book, 1), price_levels(book, -1)
        account = market_account(runtime.market, runtime.dealers[asset].id)
        mark = dealer_indication(runtime.dealers[asset], runtime.reference.prices[asset, time_index(time)],
            account.inventory[asset], account.quantity_tick, book.price_tick)
        push!(quotes, quote_record); push!(indications, mark.midpoint); push!(boundaries, mark.boundary_adjusted)
        push!(bid_sizes, isempty(bid) ? 0.0 : Float64(first(bid).ticks) * book.quantity_tick)
        push!(ask_sizes, isempty(ask) ? 0.0 : Float64(first(ask).ticks) * book.quantity_tick)
    end
    runtime.published_midpoints .= indications
    observation = PublicObservation(time, quotes, indications)
    runtime.last_close = observation
    if runtime.collection === :full
        column = time_index(time)
        runtime.closing_quotes[:, column] = quotes
        runtime.indications[:, column] = indications
        runtime.bid_quantities[:, column], runtime.ask_quantities[:, column] = bid_sizes, ask_sizes
        runtime.boundary_adjusted[:, column] = boundaries
        for (asset, dealer) in enumerate(runtime.dealers)
            account = market_account(runtime.market, dealer.id)
            runtime.dealer_inventory[asset, column] = quantity_units(account, account.inventory[asset])
        end
        runtime.venue_cash[column] = runtime.market.venue_cash
    end
    return observation
end

# One public transition is observe -> plan all -> fixed ranked arrivals/expiry -> publish the close.
function step!(runtime::PreparedRun)
    time = runtime.next_tick
    time <= runtime.config.periods || return nothing
    cash_before, fills_before = runtime.market.venue_cash, runtime.market.fill_count
    # Logical latency zero: use a dedicated persistent RNG before any policy plan or exchange arrival.
    if runtime.config.latency.mode === :random
        runtime.schedule = latency_schedule(runtime.config.latency,runtime.latency_history.roster,runtime.latency_rng)
    end
    plans = plan_tick!(runtime)
    record_latency_ranks!(runtime.latency_history,runtime.schedule,time)
    by_owner = Dict(plan.owner => plan for plan in plans)
    for turns in runtime.schedule, turn in turns
        book, plan = runtime.books[turn.asset], by_owner[turn.agent]
        for message in plan.messages
            message.asset == turn.asset || continue
            execute_message!(runtime.market, book, plan.owner, time, turn.rank, runtime.final_ranks[turn.asset], message)
            runtime.message_counts[plan.owner] += 1
        end
        end_latency_step!(runtime.market, book, time, turn.rank)
    end
    close = collect_close!(runtime)
    runtime.next_tick += 1
    return (observation = close, venue_fee_increment = runtime.market.venue_cash - cash_before,
        fill_count = runtime.market.fill_count - fills_before)
end

# Terminal order records preserve economic state; reporting performs no administrative cancellation.
function simulation_result(runtime::PreparedRun)
    columns = runtime.collection === :full ? runtime.next_tick : 0
    quotes = runtime.next_tick == size(runtime.closing_quotes, 2) ? runtime.closing_quotes : runtime.closing_quotes[:, 1:columns]
    indications = runtime.next_tick == size(runtime.indications, 2) ? runtime.indications : runtime.indications[:, 1:columns]
    orders = NamedTuple[(id = order.id, owner = order.owner, asset = order.asset, side = order.side,
        price = order.price, remaining_ticks = order.quantity, arrival_tick = order.time, rank = order.rank,
        sequence = order.sequence, expiry = order.expiry, kind = order.kind,
        lifetime = order.tif isa DATE ? "DATE($(order.tif.tick))" : string(nameof(typeof(order.tif)))) for book in runtime.books for order in values(book.active)]
    sort!(orders; by = order -> order.id)
    policies = NamedTuple[(id = agent_id(agent), policy = policy_label(agent), messages = runtime.message_counts[agent_id(agent)]) for agent in runtime.agents]
    return SimulationResult(ObservationHistory(quotes, indications), quotes, indications,
        runtime.bid_quantities[:, 1:columns], runtime.ask_quantities[:, 1:columns], runtime.boundary_adjusted[:, 1:columns],
        runtime.dealer_inventory[:, 1:columns], runtime.venue_cash[1:columns], runtime.market.fills, runtime.market.fill_count,
        account_snapshots(runtime.market), runtime.schedule, runtime.latency_history, orders, policies, runtime)
end
function simulate(runtime::PreparedRun)
    while !isnothing(step!(runtime)) end
    return simulation_result(runtime)
end
function simulate(config::RunConfig, path::ReferencePath, inputs = draw_trading_inputs(config); kwargs...)
    return simulate(prepare_run(config, path, inputs; kwargs...))
end
