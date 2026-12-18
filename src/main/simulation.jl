# Prepared state owns the live exchange and compact inputs; it never retains fine Brownian drivers.
mutable struct PreparedRun
    config::RunConfig
    reference::RuntimeReference
    flow::TradingInputs
    dealer_observations::DealerObservationState
    liquidity_observations::LiquidityObservationState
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
    diagnostics::ResearchDiagnostics
    last_timings::NamedTuple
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
    # Opening specialists receive the same authorized noisy observation as ordinary tick zero.
    information = bootstrap && !(agent isa Dealer) ? nothing : authorized_information(agent,runtime.reference,runtime.flow,runtime.next_tick,runtime.dealer_observations,public_books,runtime.liquidity_observations)
    return AgentContext(runtime.next_tick, authorized_public_books(agent,public_books), own, runtime.market.fees,
        information, authorized_published_midpoints(agent,runtime.published_midpoints))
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
    reference=runtime_reference(path)
    dealer_observations=DealerObservationState(config)
    advance_dealer_observations!(dealer_observations,reference,0)
    liquidity_observations=LiquidityObservationState(config)
    advance_liquidity_observations!(liquidity_observations,reference,0)
    runtime = PreparedRun(config, reference, flow, dealer_observations, liquidity_observations, agents, baseline.dealers, market, books, schedule, latency_rng, latency_history, ranks, 0,
        fill(NaN, n), collection, fill(Quote(NaN, NaN), n, columns), fill(NaN, n, columns), zeros(n, columns), zeros(n, columns),
        falses(n, columns), zeros(n, columns), zeros(columns), nothing, OrderPlan[], Dict(agent_id(agent) => 0 for agent in agents),ResearchDiagnostics(),NamedTuple())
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
        runtime.collection===:full && record_policy_diagnostics!(runtime.diagnostics,agent,context,runtime.reference,runtime.config.periods)
    end
    runtime.last_plans = plans
    return plans
end

# Closing indications use actual inventory and the already frozen belief, without changing any book.
function collect_close!(runtime::PreparedRun)
    n, time = length(runtime.books), runtime.next_tick
    quotes, indications, bid_sizes, ask_sizes, boundaries = Quote[], Float64[], Float64[], Float64[], Bool[]
    for asset in 1:n
        book = runtime.books[asset]
        quote_record = best_bid_ask(book)
        bid, ask = price_levels(book, 1), price_levels(book, -1)
        account = market_account(runtime.market, runtime.dealers[asset].id)
        mark = dealer_indication(runtime.dealers[asset],account.inventory[asset],account.quantity_tick,book.price_tick)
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
        record_closing_diagnostics!(runtime.diagnostics,runtime.agents,runtime.market,runtime.books,runtime.reference,time)
    end
    return observation
end

# One public transition is observe -> plan all -> fixed ranked arrivals/expiry -> publish the close.
function step!(runtime::PreparedRun)
    time = runtime.next_tick
    time <= runtime.config.periods || return nothing
    started=time_ns()
    cash_before, fills_before = runtime.market.venue_cash, runtime.market.fill_count
    # Logical latency zero: use a dedicated persistent RNG before any policy plan or exchange arrival.
    if runtime.config.latency.mode === :random
        runtime.schedule = latency_schedule(runtime.config.latency,runtime.latency_history.roster,runtime.latency_rng)
    end
    advance_dealer_observations!(runtime.dealer_observations,runtime.reference,time)
    advance_liquidity_observations!(runtime.liquidity_observations,runtime.reference,time)
    observed=time_ns()
    plans = plan_tick!(runtime)
    planned=time_ns()
    record_latency_ranks!(runtime.latency_history,runtime.schedule,time)
    by_owner = Dict(plan.owner => plan for plan in plans)
    for turns in runtime.schedule, turn in turns
        book, plan = runtime.books[turn.asset], by_owner[turn.agent]
        for message in plan.messages
            message.asset == turn.asset || continue
            result=execute_message!(runtime.market, book, plan.owner, time, turn.rank, runtime.final_ranks[turn.asset], message)
            runtime.collection===:full && record_submission!(runtime.diagnostics,plan.owner,message,result,time,turn.rank,book)
            runtime.message_counts[plan.owner] += 1
        end
        end_latency_step!(runtime.market, book, time, turn.rank, runtime.final_ranks[turn.asset])
    end
    executed=time_ns()
    close = collect_close!(runtime)
    closed=time_ns()
    runtime.last_timings=(observation_seconds=(observed-started)/1e9,planning_seconds=(planned-observed)/1e9,
        exchange_seconds=(executed-planned)/1e9,closing_seconds=(closed-executed)/1e9)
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
        sequence = order.sequence, resting_priority=order.resting_priority,expiry = order.expiry, kind = order.kind,
        lifetime = order.tif isa DATE ? "DATE($(order.tif.tick))" : string(nameof(typeof(order.tif)))) for book in runtime.books for order in values(book.active)]
    sort!(orders; by = order -> order.id)
    policies = NamedTuple[(id = agent_id(agent), policy = policy_label(agent), messages = runtime.message_counts[agent_id(agent)]) for agent in runtime.agents]
    return SimulationResult(ObservationHistory(quotes, indications), quotes, indications,
        runtime.bid_quantities[:, 1:columns], runtime.ask_quantities[:, 1:columns], runtime.boundary_adjusted[:, 1:columns],
        runtime.dealer_inventory[:, 1:columns], runtime.venue_cash[1:columns], runtime.market.fills, runtime.market.fill_count,
        account_snapshots(runtime.market), runtime.schedule, runtime.latency_history, orders, policies, runtime)
end
# Terminal progress is separate from economic state; every completed public step updates its EMA.
mutable struct SimulationProgress
    total_steps::Int
    completed_steps::Int
    ema_seconds::Float64
    alpha::Float64
    report_interval::Float64
    elapsed_seconds::Float64
    last_report_seconds::Float64
end
function SimulationProgress(total_steps::Int; completed_steps::Int=0,alpha::Real=0.1,report_interval::Real=5.0)
    0<=completed_steps<=total_steps || throw(ArgumentError("invalid simulation progress counts"))
    isfinite(alpha) && 0<alpha<=1 || throw(ArgumentError("progress alpha must be in (0,1]"))
    isfinite(report_interval) && report_interval>=0 || throw(ArgumentError("progress interval must be finite and nonnegative"))
    return SimulationProgress(total_steps,completed_steps,NaN,Float64(alpha),Float64(report_interval),0.0,0.0)
end

# Round remaining durations upward so a small positive estimate is never displayed as complete.
function simulation_duration_label(seconds::Float64)
    hours,remainder=divrem(ceil(Int,seconds),3600)
    minutes,seconds=divrem(remainder,60)
    hours>0 && return "$(hours)h $(lpad(string(minutes),2,'0'))m $(lpad(string(seconds),2,'0'))s"
    minutes>0 && return "$(minutes)m $(lpad(string(seconds),2,'0'))s"
    return "$(seconds)s"
end

# Timing samples include the complete step, with no setup/export time or terminal-writing overhead.
function update_simulation_progress!(progress::SimulationProgress,step_seconds::Real;io::IO=stdout)
    duration=Float64(step_seconds)
    isfinite(duration) && duration>=0 || throw(ArgumentError("step duration must be finite and nonnegative"))
    progress.completed_steps<progress.total_steps || throw(ArgumentError("simulation progress is already complete"))
    first_sample=isnan(progress.ema_seconds)
    progress.ema_seconds=first_sample ? duration :
        muladd(progress.alpha,duration-progress.ema_seconds,progress.ema_seconds)
    progress.completed_steps+=1
    progress.elapsed_seconds+=duration
    remaining_seconds=progress.ema_seconds*(progress.total_steps-progress.completed_steps)
    if first_sample || progress.completed_steps==progress.total_steps ||
        progress.elapsed_seconds-progress.last_report_seconds>=progress.report_interval
        println(io,"Simulation: ",progress.completed_steps,"/",progress.total_steps," steps (",
            round(100progress.completed_steps/progress.total_steps;digits=1),"%) | elapsed: ",
            simulation_duration_label(progress.elapsed_seconds)," | ETA: ",simulation_duration_label(remaining_seconds),
            " | EMA: ",round(progress.ema_seconds;sigdigits=3)," s/step")
        flush(io)  # Progress also appears promptly when terminal output is redirected to a log.
        progress.last_report_seconds=progress.elapsed_seconds
    end
    return remaining_seconds
end

# Progress is opt-in for reusable API calls; the main terminal runner enables it by default.
function simulate(runtime::PreparedRun;progress::Bool=false,progress_io::IO=stdout,
                  progress_interval::Real=5.0,progress_alpha::Real=0.1)
    if progress
        monitor=SimulationProgress(runtime.config.periods+1;completed_steps=runtime.next_tick,
            alpha=progress_alpha,report_interval=progress_interval)
        println(progress_io,"Simulation: ",monitor.completed_steps,"/",monitor.total_steps,
            " steps | ETA: ",monitor.completed_steps==monitor.total_steps ? "0s (complete)" : "estimating...")
        flush(progress_io)
        while runtime.next_tick<=runtime.config.periods
            started=time_ns()
            step!(runtime)
            update_simulation_progress!(monitor,(time_ns()-started)/1e9;io=progress_io)
        end
    else
        while !isnothing(step!(runtime)) end
    end
    return simulation_result(runtime)
end
function simulate(config::RunConfig, path::ReferencePath, inputs = draw_trading_inputs(config);
                  progress::Bool=false,progress_io::IO=stdout,progress_interval::Real=5.0,
                  progress_alpha::Real=0.1,kwargs...)
    return simulate(prepare_run(config, path, inputs; kwargs...);progress,progress_io,progress_interval,progress_alpha)
end
