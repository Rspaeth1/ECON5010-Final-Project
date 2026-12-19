# The reusable variance channel is anchored at each public tick.
struct VarianceChannel
    omega::Float64  # Positive baseline variance input per tick
    alpha::Float64  # Feedback from the squared cumulative continuous innovation
    beta::Float64  # Direct persistence of the tick-start variance
    eta::Float64  # Feedback from the shared squared market-jump marks
    zeta::Float64  # Coefficient of the squared independent Brownian variance driver
    initial_variance::Float64  # Positive deterministic initial diffusion-variance rate
end

# One primitive cumulative factor-return process contributes weighted increments to the market.
struct FactorSpec
    id::String  # Stable identifier used to name both Brownian streams
    weight::Float64  # Fixed market exposure to this factor's increments
    drift::Float64  # Configured constant conditional log-return drift per tick
    variance::VarianceChannel
end

# The nontraded market combines factor increments with one shared marked jump process.
struct FundamentalSpec
    initial_price::Float64
    log_growth::Float64  # Deterministic market log growth per public tick
    max_substep::Float64  # Maximum continuous integration interval in tick units
    jump_rate::Float64  # Compound Poisson event intensity per tick
    jump_up_probability::Float64
    jump_magnitude_mean::Float64  # Mean of the independent Poisson magnitude mark
    jump_scale::Float64  # Log-price units per magnitude unit
    factors::Vector{FactorSpec}
end

# Asset logs follow the common market and correct their spread toward a latent target.
struct PairSpec
    id::String  # Stable stream identifier, independent of array position
    initial_price_1::Float64
    initial_price_2::Float64
    hedge_ratio::Float64  # Fixed h in log(P1) - h log(P2)
    loading_1::Float64  # Asset 1 exposure to the aggregate market log increment dL
    loading_2::Float64  # Asset 2 exposure to the aggregate market log increment dL
    correction_1::Float64  # First-leg error-correction coefficient per tick
    correction_2::Float64  # Second-leg error-correction coefficient per tick
    residual_sigma_1::Float64  # Constant first-leg idiosyncratic log diffusion scale
    residual_sigma_2::Float64  # Constant second-leg idiosyncratic log diffusion scale
    initial_gap::Float64
    initial_target::Float64
    retention_probability::Float64  # Chance each market event permanently shifts this pair's target
end

# Economic and numerical settings for the active reduced dealer model; defaults are uncalibrated.
Base.@kwdef struct DealerModelSpec
    policy::Symbol = :dynamic
    capital_coefficient::Float64 = 0.10  # Fixed KD/(effective physical L * configured S0).
    minimum_fee_spread::Bool = true  # Joint maker-fee condition, applied after price rounding.
    minimum_fill_probability::Float64 = 0.01  # H-tick positive-fill threshold for old/new quotes.
    information_precision::Float64 = 0.0  # Convex weight on the lower observation-noise variance.
    specialist_noise_std::Float64 = 0.002  # Illustrative own-log-price observation error.
    integrated_noise_std::Float64 = 0.0005  # Illustrative high-information error, not another signal.
    observation_seed::Union{Nothing,Int} = nothing  # Independent named streams; nothing uses run seed.
    price_nodes::Int = 21
    quote_nodes::Int = 9
    scenario_count::Int = 5
    gap_nodes::Int = 5
    inventory_block_ticks::Int = 10
    price_half_width::Float64 = 0.03
    gap_half_width::Float64 = 0.02
    quote_range_multiple::Float64 = 4.0
    distance_nodes::Int = 81
    cache_entries::Int = 32
    solver::Symbol = :cached
    diagnostic_interval::Int = 100
end

# Old gamma/sigma/k belong only to the explicitly selected legacy AS benchmark.
struct DealerSpec
    gamma::Float64  # Risk aversion used in the reservation price and spread
    sigma::Float64  # Price volatility per square root of one simulation step
    k::Float64  # How sensitive order arrival is to quote distance in the quoting formula
    limit::Float64  # Physical absolute inventory bound, converted to effective quantity ticks
    quote_quantity::Float64  # Desired total outstanding physical quantity per side
    model::DealerModelSpec
end
DealerSpec(gamma, sigma, k, limit, quantity) = DealerSpec(gamma,sigma,k,limit,quantity,DealerModelSpec())
DealerSpec(gamma, sigma, k, limit) = DealerSpec(gamma, sigma, k, limit, 10.0)

# Customer arrival, order-size, and inventory settings; fees belong to the exchange.
struct FlowSpec
    liquidity_probability::Float64  # Order arrival chance per asset and period
    liquidity_min_size::Float64  # Smallest allowed request in asset units
    liquidity_max_size::Float64  # Largest allowed request in asset units
    liquidity_volume_distribution::Symbol  # How a liquidity order chooses its size
    liquidity_volume_weights::Vector{Float64}  # Weight for each feasible order quantity, smallest first
    liquidity_limit::Union{Nothing,Float64}  # Nothing explicitly removes the economic inventory cap
    informed_limit::Float64  # One physical per-asset bound across the entire informed universe
    informed_lookahead::Int  # Number of future steps to scan for the first market-wide jump
    informed_enabled::Bool  # Explicitly disable new event targets while retaining liquidation
    arbitrageur_limit::Float64  # Physical per-asset bound for the continuing paired policy.
    liquidity_buy_probability::Float64
    liquidity_tolerance_mean::Float64  # Mean exponential log-price concession per arrival.
    observation_std::Float64  # Independent contemporaneous fundamental log-price noise.
    valuation_model::Symbol  # :fundamental is active; :public_midpoint isolates the historical experiment.
    informed_hold_ticks::Int  # Public decision ticks to wait after the observed jump.
end
# Existing positional callers inherit the same default as a config without a hold override.
FlowSpec(p,lo,hi,distribution,weights,limit,informed_limit,lookahead,enabled,arb_limit,buy_probability,tolerance_mean,observation_std,valuation_model) =
    FlowSpec(p,lo,hi,distribution,weights,limit,informed_limit,lookahead,enabled,arb_limit,buy_probability,tolerance_mean,observation_std,valuation_model,lookahead)
FlowSpec(p,lo,hi,distribution,weights,limit,informed_limit,lookahead,enabled,arb_limit,buy_probability,tolerance_mean) =
    FlowSpec(p,lo,hi,distribution,weights,limit,informed_limit,lookahead,enabled,arb_limit,buy_probability,tolerance_mean,0.005,:fundamental)
FlowSpec(p,lo,hi,distribution,weights,limit,informed_limit,lookahead,enabled,arb_limit) =
    FlowSpec(p,lo,hi,distribution,weights,limit,informed_limit,lookahead,enabled,arb_limit,0.5,0.001)

# Use uniform distributions when callers supply arrival, size, and inventory settings alone.
function FlowSpec(liquidity_probability, liquidity_max_size, liquidity_limit,
                  informed_size, informed_limit, informed_lookahead)
    informed_size in (0, typemax(Int)) || throw(ArgumentError("informed_size is retired; use informed_limit and informed_enabled"))
    return FlowSpec(liquidity_probability, 1, liquidity_max_size, :uniform, Float64[],
        liquidity_limit, informed_limit, informed_lookahead, informed_size != 0, 200.0)
end

# The funding rule and cash each account starts with are separate from inventory limits.
struct MarginSpec
    unlimited::Bool  # Allow borrowing and shorting without a bankroll check
    bankrolls::Dict{Symbol,Float64}  # Starting cash by account name, defaulting to zero
end

# Control researcher exports and display density independently of the simulation.
struct OutputSpec
    write_substep_csv::Bool  # Full numerical-mesh CSVs can be large and are inspection exports.
    plot_max_points::Int  # Approximate point budget per line, with zero selecting every point
end

# Public-tick exports and extrema-preserving figures are the standard output mode.
OutputSpec() = OutputSpec(false, 5_000)

# List the baseline policy groups in their default rank order.
const DEFAULT_LATENCY_GROUPS = (:dealer, :liquidity, :informed, :arbitrageur)

# Use fixed baseline ranks when the run omits latency settings.
LatencySpec() = LatencySpec(:fixed, collect(DEFAULT_LATENCY_GROUPS), Dict{Int,Vector{Symbol}}(), nothing)

# All learning, preference and discretization controls are static policy information, never realized paths.
Base.@kwdef struct ArbitrageurSpec
    enabled::Bool = true
    pair_index::Int = 1
    capital_coefficient::Float64 = 0.1
    discount_halflife_multiplier::Float64 = 1.0
    reference_weight::Float64 = 100.0
    forgetting_factor::Float64 = 1.0
    spread_nodes::Int = 17
    momentum_nodes::Int = 5
    utilization_nodes::Int = 21
    imbalance_nodes::Int = 9
    action_nodes::Int = 21
    value_tolerance::Float64 = 0.01  # Monetary certainty-equivalent fixed-point accuracy.
    max_iterations::Int = 2000
    domain_standard_deviations::Float64 = 6.0
    diagnostic_interval::Int = 1
end

# Collect the inputs needed to replay one experiment.
struct RunConfig
    periods::Int  # Number of elapsed ticks, with observations at 0 through periods
    seed::Int  # Seed for the separate simulation draws
    pairs::Vector{PairSpec}  # Parameters in the order the pairs are simulated
    fundamentals::FundamentalSpec  # Market factor volatility and aggregate jump settings
    flow::FlowSpec  # Liquidity and informed trader parameters
    dealers::Vector{DealerSpec}  # One dealer per asset, in the same order as the price rows
    dealer_horizon::Float64  # Rolling quote risk horizon measured in simulation steps
    exchange_fees::FeeSchedule  # Maker and taker rates shared by all participants
    margin::MarginSpec  # Whether to enforce cash constraints and each account's starting cash
    latency::LatencySpec  # How to assign the order of agent turns on each asset
    legacy_book_depth::Int  # Compatibility slot; only 1 is accepted and it has no depth/sizing role
    price_tick::Float64  # Minimum spacing between executable prices
    quantity_tick::Float64  # Smallest tradable quantity in asset units
    output::OutputSpec  # File-export and plotting choices
    time::TimeScaleSpec  # Source-unit provenance and independent researcher reporting units
    arbitrageur::ArbitrageurSpec
end

# Older direct constructors still receive explicit per-tick objects; the new policy settings have defaults.
RunConfig(periods,seed,pairs,fundamentals,flow,dealers,horizon,fees,margin,latency,depth,pt,qt,output,time::TimeScaleSpec)=
    RunConfig(periods,seed,pairs,fundamentals,flow,dealers,horizon,fees,margin,latency,depth,pt,qt,output,time,ArbitrageurSpec())

# Public timestamps start at zero. Julia storage column time + 1 holds that observation.
simulation_timestamps(config::RunConfig) = 0:config.periods

# Convert a public timestamp to its one-based storage column.
time_index(time::Int) = time + 1

# Supply the default latency, book grid, and output choices when callers omit them.
function RunConfig(periods, seed, pairs, fundamentals, flow, dealers, dealer_horizon, exchange_fees,
                   margin, latency = LatencySpec(), book_depth = 1,
                   price_tick = 0.01, quantity_tick = 1.0)
    return RunConfig(periods, seed, pairs, fundamentals, flow, dealers, dealer_horizon, exchange_fees,
        margin, latency, book_depth, price_tick, quantity_tick, OutputSpec(), TimeScaleSpec())
end

# Preserve the full pre-unit-metadata constructor; its supplied DGP objects are already per tick.
function RunConfig(periods, seed, pairs, fundamentals, flow, dealers, dealer_horizon, exchange_fees,
                   margin, latency, book_depth, price_tick, quantity_tick, output::OutputSpec)
    return RunConfig(periods, seed, pairs, fundamentals, flow, dealers, dealer_horizon, exchange_fees,
        margin, latency, book_depth, price_tick, quantity_tick, output, TimeScaleSpec())
end

# Open a flat account with the run's quantity tick and the bankroll configured for its ID.
function open_agent_account(config::RunConfig, id::Symbol, limit::Union{Nothing,Real})
    return Account(id, 2 * length(config.pairs), limit;
        starting_cash = get(config.margin.bankrolls, id, 0.0), quantity_tick = config.quantity_tick)
end

# The two legs of a pair sit next to each other in the asset arrays.
first_asset(pair_index::Int) = 2 * pair_index - 1

# Read the fixed log-price hedge ratio supplied independently of market exposures.
hedge_ratio(pair::PairSpec) = pair.hedge_ratio

# Validate each nonnegative variance contribution and the finite-mean parameter region.
function validate_variance(channel::VarianceChannel)
    all(isfinite, (channel.omega, channel.alpha, channel.beta, channel.eta, channel.zeta,
        channel.initial_variance)) || throw(ArgumentError("variance channel parameters must be finite"))
    channel.omega > 0 && channel.initial_variance > 0 ||
        throw(ArgumentError("omega and initial_variance must be positive"))
    all(>=(0), (channel.alpha, channel.beta, channel.eta, channel.zeta)) ||
        throw(ArgumentError("alpha, beta, eta and zeta must be nonnegative"))
    channel.alpha + channel.beta < 1 || throw(ArgumentError("each channel requires alpha + beta < 1"))
    return channel
end

# A weighted draw needs one finite, nonnegative weight per outcome and some positive mass.
function validate_liquidity_weights(weights::Vector{Float64}, n_values::Int, field)
    length(weights) == n_values || throw(ArgumentError("$field needs $n_values weights"))
    all(weight -> isfinite(weight) && weight >= 0, weights) && 0 < sum(weights) < Inf ||
        throw(ArgumentError("$field must have finite nonnegative weights and a positive finite sum"))
end

# Only sizes on the quantity grid that fall inside the requested volume range are eligible.
function liquidity_size_ticks(flow::FlowSpec, quantity_tick::Float64)
    largest = tick_count(flow.liquidity_max_size, quantity_tick)
    smallest = -tick_count(-flow.liquidity_min_size, quantity_tick)  # Round the lower bound up.
    1 <= smallest <= largest ||
        throw(ArgumentError("liquidity size range must contain a positive multiple of book.quantity_tick"))
    return smallest:largest
end

# Catch invalid inputs before building price paths or executing any orders.
function validate(config::RunConfig)
    config.periods >= 0 || throw(ArgumentError("elapsed ticks must be nonnegative"))
    config.seed >= 0 || throw(ArgumentError("seed must be nonnegative"))
    config.output.plot_max_points == 0 || config.output.plot_max_points >= 4 ||
        throw(ArgumentError("output.plot_max_points must be zero or at least four"))
    isempty(config.pairs) && throw(ArgumentError("configure at least one pair"))
    length(config.dealers) == 2 * length(config.pairs) ||
        throw(ArgumentError("configure one dealer per asset, in pair order"))
    validate_latency(config.latency, length(config.dealers))
    config.legacy_book_depth == 1 || throw(ArgumentError("book.depth is retired; use dealer.quote_quantity"))
    config.margin.unlimited || throw(ArgumentError("funded mode is deferred; set margin.unlimited = true"))
    isfinite(config.price_tick) && config.price_tick > 0 ||
        throw(ArgumentError("book.price_tick must be finite and positive"))
    isfinite(config.quantity_tick) && config.quantity_tick > 0 ||
        throw(ArgumentError("book.quantity_tick must be finite and positive"))

    # Validate the common market independently of the number and properties of the pairs.
    fundamental = config.fundamentals
    isfinite(fundamental.initial_price) && fundamental.initial_price > 0 ||
        throw(ArgumentError("market initial_price must be finite and positive"))
    isfinite(fundamental.log_growth) || throw(ArgumentError("log_growth must be finite"))
    isfinite(fundamental.max_substep) && fundamental.max_substep > 0 ||
        throw(ArgumentError("max_substep must be finite and positive in tick units"))
    mesh_step = 1 / subdivisions_per_tick(fundamental.max_substep)
    physical_time_values(config.time, config.periods, mesh_step)
    all(x -> isfinite(x) && x >= 0, (fundamental.jump_rate, fundamental.jump_magnitude_mean)) ||
        throw(ArgumentError("jump_rate and jump_magnitude_mean must be finite and nonnegative"))
    0 <= fundamental.jump_up_probability <= 1 || throw(ArgumentError("jump_up_probability must lie in [0, 1]"))
    isfinite(fundamental.jump_scale) && fundamental.jump_scale > 0 ||
        throw(ArgumentError("jump_scale must be finite and positive"))
    isfinite(fundamental.jump_rate * fundamental.jump_scale^2 *
        (fundamental.jump_magnitude_mean + fundamental.jump_magnitude_mean^2)) ||
        throw(ArgumentError("configured jump variance rate exceeds floating-point range"))
    !isempty(fundamental.factors) && allunique(factor.id for factor in fundamental.factors) ||
        throw(ArgumentError("provide factors with unique stable IDs"))
    for factor in fundamental.factors
        !isempty(factor.id) && isfinite(factor.weight) && isfinite(factor.drift) ||
            throw(ArgumentError("factor ID, weight and drift must be valid"))
        validate_variance(factor.variance)
    end
    allunique(pair.id for pair in config.pairs) || throw(ArgumentError("pair IDs must be unique"))
    for pair in config.pairs
        !isempty(pair.id) && all(isfinite, (pair.initial_price_1, pair.initial_price_2,
            pair.hedge_ratio, pair.loading_1, pair.loading_2, pair.correction_1,
            pair.correction_2, pair.residual_sigma_1, pair.residual_sigma_2,
            pair.initial_gap, pair.initial_target)) || throw(ArgumentError("pair parameters must be finite"))
        pair.initial_price_1 > 0 && pair.initial_price_2 > 0 && pair.hedge_ratio > 0 ||
            throw(ArgumentError("initial asset prices and hedge_ratio must be positive"))
        all(>=(0), (pair.correction_1, pair.correction_2, pair.residual_sigma_1, pair.residual_sigma_2)) ||
            throw(ArgumentError("correction coefficients and residual sigmas must be nonnegative"))
        kappa = pair.correction_1 + pair.hedge_ratio * pair.correction_2
        kappa > 0 || throw(ArgumentError("pair $(pair.id) requires positive error correction"))
        kappa * mesh_step <= 0.1 ||
            throw(ArgumentError("pair $(pair.id) requires max_substep <= $(0.1 / kappa) for Euler accuracy"))
        0 <= pair.retention_probability <= 1 || throw(ArgumentError("retention_probability must lie in [0, 1]"))
        target = log(pair.initial_price_1) - pair.hedge_ratio * log(pair.initial_price_2) - pair.initial_gap
        isapprox(pair.initial_target, target; atol = 1e-12, rtol = 1e-12) ||
            throw(ArgumentError("initial_target disagrees with initial prices and initial_gap for $(pair.id)"))
    end

    # Check order probabilities and sizes before dealer risk parameters.
    flow = config.flow
    0 <= flow.liquidity_probability <= 1 || throw(ArgumentError("invalid liquidity probability"))
    0 <= flow.liquidity_buy_probability <= 1 || throw(ArgumentError("invalid liquidity buy probability"))
    isfinite(flow.liquidity_tolerance_mean) && flow.liquidity_tolerance_mean > 0 ||
        throw(ArgumentError("liquidity_tolerance_mean must be positive log-price units"))
    isfinite(flow.observation_std) && flow.observation_std>=0 || throw(ArgumentError("invalid liquidity observation_std"))
    flow.valuation_model in (:fundamental,:public_midpoint) || throw(ArgumentError("unknown liquidity valuation_model"))
    1<=config.arbitrageur.pair_index<=length(config.pairs) || throw(ArgumentError("arbitrageur pair_index outside configured pairs"))
    if config.arbitrageur.enabled
        config.pairs[config.arbitrageur.pair_index].retention_probability==0 ||
            throw(ArgumentError("active arbitrageur requires a nonretained cointegration intercept"))
        tick_count(flow.arbitrageur_limit,config.quantity_tick)>0 || throw(ArgumentError("active arbitrageur needs positive inventory capacity"))
    end
    any(d->d.model.policy===:dynamic && d.model.minimum_fee_spread,config.dealers) && config.exchange_fees.maker_rate>=1 &&
        throw(ArgumentError("mandatory fee-adjusted two-sided quotes require maker_fee_rate<1"))
    0 < flow.liquidity_min_size <= flow.liquidity_max_size < Inf ||
        throw(ArgumentError("liquidity sizes must be finite and satisfy 0 < min_size <= max_size"))
    size_ticks = liquidity_size_ticks(flow, config.quantity_tick)
    (isnothing(flow.liquidity_limit) || isfinite(flow.liquidity_limit) && flow.liquidity_limit >= 0) &&
        isfinite(flow.informed_limit) && flow.informed_limit >= 0 && isfinite(flow.arbitrageur_limit) && flow.arbitrageur_limit >= 0 ||
        throw(ArgumentError("invalid order size or customer inventory limit"))
    flow.liquidity_volume_distribution in (:uniform, :weighted) ||
        throw(ArgumentError("liquidity_volume_distribution must be uniform or weighted"))
    if flow.liquidity_volume_distribution === :weighted
        validate_liquidity_weights(flow.liquidity_volume_weights, length(size_ticks), "liquidity_volume_weights")
    end
    flow.informed_hold_ticks >= 0 ||
        throw(ArgumentError("flow.informed_hold_ticks must be nonnegative"))
    flow.informed_lookahead >= 0 ||
        throw(ArgumentError("informed lookahead must be a nonnegative number of periods"))
    isfinite(config.dealer_horizon) && config.dealer_horizon > 0 ||
        throw(ArgumentError("dealer horizon must be finite and positive"))
    for dealer in config.dealers
        validate_dealer_model(dealer.model)
        dealer.model.policy === :dynamic && !isinteger(config.dealer_horizon) &&
            throw(ArgumentError("the dynamic dealer horizon must be a positive integer number of public ticks"))
        if dealer.model.policy===:legacy_as
            all(x->isfinite(x) && x>0,(dealer.gamma,dealer.k)) && isfinite(dealer.sigma) && dealer.sigma>=0 ||
                throw(ArgumentError("invalid legacy AS parameters"))
        end
        isfinite(dealer.limit) && dealer.limit >= 0 &&
            isfinite(dealer.quote_quantity) && dealer.quote_quantity >= 0 ||
            throw(ArgumentError("invalid dealer inventory or desired-quantity parameters"))
        if dealer.model.policy===:dynamic && tick_count(dealer.limit,config.quantity_tick)>0
            tick_count(dealer.quote_quantity,config.quantity_tick)>0 ||
                throw(ArgumentError("a dynamic specialist with inventory capacity needs a positive feasible quote quantity"))
        end
    end

    for (id, bankroll) in config.margin.bankrolls
        isfinite(bankroll) && bankroll >= 0 ||
            throw(ArgumentError("starting bankroll for $id must be finite and nonnegative"))
    end
    return config
end

# Read an optional array of weights without treating booleans as numbers.
function read_liquidity_weights(flow, field)
    weights = get(flow, field, Float64[])
    weights isa AbstractVector && all(weight -> weight isa Real && !(weight isa Bool), weights) ||
        throw(ArgumentError("$field must be an array of numbers"))
    return Float64.(weights)
end

# Read a factor channel with an explicit or finite-mean benchmark initial variance.
function load_factor(settings, jump_variance_rate::Float64)
    omega = Float64(settings["omega"])
    alpha = Float64(settings["alpha"])
    beta = Float64(settings["beta"])
    eta = Float64(settings["eta"])
    zeta = Float64(settings["zeta"])
    validate_variance(VarianceChannel(omega, alpha, beta, eta, zeta, 1.0))
    initial = haskey(settings, "initial_variance") ? settings["initial_variance"] :
        (omega + eta * jump_variance_rate + zeta) / (1 - alpha - beta)
    channel = validate_variance(VarianceChannel(omega, alpha, beta, eta, zeta, initial))
    return FactorSpec(settings["id"], settings["weight"], settings["drift"],
        channel)
end

# Read group or account names from TOML in their configured rank order.
function latency_names(values, field)
    values isa AbstractVector && all(value -> value isa AbstractString && !isempty(value), values) ||
        throw(ArgumentError("$field must be an array of names"))
    return Symbol[Symbol(value) for value in values]
end

# Turn the optional latency config tables into one set of settings for the run.
function load_latency(settings)
    settings isa AbstractDict || throw(ArgumentError("latency must be a TOML table"))
    mode = get(settings, "mode", "fixed")  # Keep fixed ranks for older configs.
    mode isa AbstractString || throw(ArgumentError("latency.mode must be fixed or random"))
    seed = get(settings, "seed", nothing)  # The market supplies the default seed.
    (isnothing(seed) || seed isa Int) || throw(ArgumentError("latency.seed must be a nonnegative integer"))
    group_order = latency_names(get(settings, "group_order", String.(collect(DEFAULT_LATENCY_GROUPS))),
        "latency.group_order")
    asset_tables = get(settings, "asset_orders", [])  # Each table gives one asset's entire order.
    asset_tables isa AbstractVector || throw(ArgumentError("use [[latency.asset_orders]] for asset overrides"))
    asset_orders = Dict{Int,Vector{Symbol}}()
    for table in asset_tables
        table isa AbstractDict || throw(ArgumentError("use [[latency.asset_orders]] for asset overrides"))
        asset = get(table, "asset", nothing)
        asset isa Int || throw(ArgumentError("latency.asset_orders needs an integer asset index"))
        haskey(asset_orders, asset) && throw(ArgumentError("multiple latency overrides for asset $asset"))
        asset_orders[asset] = latency_names(get(table, "agents", nothing), "latency.asset_orders.agents")
    end
    return LatencySpec(Symbol(mode), group_order, asset_orders, seed)
end

include("dp_nodes.jl")

# Resolve links relative to the input file even when Julia runs in a different directory.
load_config(file::AbstractString) = load_config(read_settings(file))

# Resolve source units once at this boundary; all runtime constructors and consumers remain per tick.
function load_config(source::AbstractDict)
    source_time = load_time_scale(source)
    settings = resolve_dp_nodes!(rebase_settings(source, 1.0))
    run = settings["run"]  # Length and random seed
    market = settings["fundamentals"]  # Ordinary market moves and aggregate jump settings
    flow = settings["flow"]  # Customer trading settings
    dealer = settings["dealer"]  # Default quote parameters
    exchange = get(settings, "exchange", Dict())
    exchange isa AbstractDict || throw(ArgumentError("exchange must be a TOML table"))
    rates = (get(exchange, "maker_fee_rate", 0.0005), get(exchange, "taker_fee_rate", 0.001))
    all(rate -> rate isa Real && !(rate isa Bool), rates) ||
        throw(ArgumentError("exchange fee rates must be numbers"))
    fees = FeeSchedule(rates...)
    # Per-agent cash fees have different units and must not silently survive this migration.
    if haskey(dealer, "fee") || any(key -> haskey(flow, key), ("liquidity_fee", "informed_fee", "arbitrageur_fee"))
        throw(ArgumentError("replace per-agent fees with exchange.maker_fee_rate and exchange.taker_fee_rate"))
    end
    margin = get(settings, "margin", Dict())  # Older configs have unrestricted funding and zero starting cash.
    latency = load_latency(get(settings, "latency", Dict()))  # Keep the baseline ranks when omitted.
    book = get(settings, "book", Dict())
    output = get(settings, "output", Dict())
    output isa AbstractDict || throw(ArgumentError("output must be a TOML table"))
    substep_csv = get(output, "write_substep_csv", false)
    plot_max_points = get(output, "plot_max_points", 5_000)
    substep_csv isa Bool || throw(ArgumentError("output.write_substep_csv must be true or false"))
    plot_max_points isa Int && !(plot_max_points isa Bool) ||
        throw(ArgumentError("output.plot_max_points must be an integer"))
    output_spec = OutputSpec(substep_csv, plot_max_points)
    book isa AbstractDict || throw(ArgumentError("book must be a TOML table"))
    haskey(book, "depth") && throw(ArgumentError("book.depth is retired; use dealer.quote_quantity for total side volume"))
    price_tick = get(book, "price_tick", 0.01)
    quantity_tick = get(book, "quantity_tick", 1.0)
    all(tick -> tick isa Real && !(tick isa Bool), (price_tick, quantity_tick)) ||
        throw(ArgumentError("book.price_tick and book.quantity_tick must be numbers"))

    get(market, "model", "") == "project_garch_ito" ||
        throw(ArgumentError("fundamentals.model must be project_garch_ito; discrete GARCH settings require migration"))
    rate, magnitude, scale = market["jump_rate"], market["jump_magnitude_mean"], market["jump_scale"]
    jump_variance_rate = Float64(rate * scale^2 * (magnitude + magnitude^2))
    factors = [load_factor(factor, jump_variance_rate) for factor in market["factors"]]
    fundamentals = FundamentalSpec(market["initial_price"], market["log_growth"], market["max_substep"],
        rate, market["jump_up_probability"], magnitude, scale, factors)
    pairs = PairSpec[]
    for pair in settings["pairs"]
        get(pair, "residual_model", "constant") == "constant" ||
            throw(ArgumentError("this configuration uses constant residual diffusion scales"))
        all(price -> price isa Real && isfinite(price) && price > 0,
            (pair["initial_price_1"], pair["initial_price_2"])) ||
            throw(ArgumentError("initial asset prices must be finite and positive"))
        gap = get(pair, "initial_gap", 0.0)
        target = log(pair["initial_price_1"]) - pair["hedge_ratio"] * log(pair["initial_price_2"]) - gap
        push!(pairs, PairSpec(pair["id"], pair["initial_price_1"], pair["initial_price_2"],
            pair["hedge_ratio"], pair["loading_1"], pair["loading_2"], pair["correction_1"],
            pair["correction_2"], pair["residual_sigma_1"], pair["residual_sigma_2"], gap,
            get(pair, "initial_target", target), get(pair, "retention_probability", 0.0)))
    end

    min_size = get(flow, "liquidity_min_size", 1.0)
    max_size = flow["liquidity_max_size"]
    all(size -> size isa Real && !(size isa Bool), (min_size, max_size)) ||
        throw(ArgumentError("liquidity sizes must be numbers"))
    any(key -> haskey(flow, key), ("liquidity_price_distribution", "liquidity_price_weights", "informed_size")) &&
        throw(ArgumentError("price-selected liquidity and informed_size are retired; use unpriced flow and informed_enabled/informed_limit"))
    volume_distribution = get(flow, "liquidity_volume_distribution", "uniform")
    get(flow, "informed_enabled", true) isa Bool || throw(ArgumentError("flow.informed_enabled must be true or false"))
    lookahead = get(flow, "informed_lookahead", 1)
    lookahead isa Int && !(lookahead isa Bool) || throw(ArgumentError("flow.informed_lookahead must be an integer tick count"))
    hold = get(flow, "informed_hold_ticks", "lookahead")
    isequal(hold, "lookahead") && (hold = lookahead)
    hold isa Int || throw(ArgumentError("flow.informed_hold_ticks must be a nonnegative integer or \"lookahead\""))
    volume_distribution isa String ||
        throw(ArgumentError("liquidity distributions must be strings"))
    flows = FlowSpec(flow["liquidity_probability"], min_size, max_size,
        Symbol(volume_distribution), read_liquidity_weights(flow, "liquidity_volume_weights"),
        read_inventory_limit(get(flow, "liquidity_limit", "unlimited")),
        checked_unit_number(get(flow, "informed_limit", 200.0), "flow.informed_limit"; nonnegative = true), lookahead,
        get(flow, "informed_enabled", true), checked_unit_number(get(flow, "arbitrageur_limit", 200.0), "flow.arbitrageur_limit"; nonnegative = true),
        checked_unit_number(get(flow,"liquidity_buy_probability",0.5),"flow.liquidity_buy_probability";nonnegative=true),
        haskey(flow,"price_tolerance_rate") ? inv(checked_unit_number(flow["price_tolerance_rate"],"flow.price_tolerance_rate";positive=true)) :
            checked_unit_number(get(flow,"liquidity_tolerance_mean",0.01),"flow.liquidity_tolerance_mean";positive=true),
        checked_unit_number(get(flow,"observation_std",0.005),"flow.observation_std";nonnegative=true),
        Symbol(get(flow,"valuation_model","fundamental")), hold)

    # Store starting bankrolls by the same account names that appear in the fill ledger.
    bankrolls = Dict{Symbol,Float64}(Symbol(id) => bankroll for
        (id, bankroll) in get(margin, "bankrolls", Dict()))
    margin_spec = MarginSpec(get(margin, "unlimited", true), bankrolls)

    # Default to the same quoting parameters on each asset. Per-asset tables may override them.
    dealers = fill(DealerSpec(get(dealer,"gamma",0.06), get(dealer,"sigma",0.8), get(dealer,"k",1.35),
        checked_unit_number(get(dealer, "limit", 200.0), "dealer.limit"; nonnegative = true),
        checked_unit_number(get(dealer, "quote_quantity", 10.0), "dealer.quote_quantity"; nonnegative = true),read_dealer_model(dealer)),
        2 * length(pairs))
    for asset in get(settings, "dealer_overrides", [])
        index = asset["asset"]  # Asset number whose dealer settings change
        original = dealers[index]  # Keep these values for any fields left out.
        dealers[index] = DealerSpec(get(asset, "gamma", original.gamma),
            get(asset, "sigma", original.sigma), get(asset, "k", original.k),
            checked_unit_number(get(asset, "limit", original.limit), "dealer_overrides.$index.limit"; nonnegative = true),
            checked_unit_number(get(asset, "quote_quantity", original.quote_quantity), "dealer_overrides.$index.quote_quantity"; nonnegative = true),
            read_dealer_model(asset,original.model))
    end

    return validate(RunConfig(run["periods"], run["seed"], pairs, fundamentals, flows,
        dealers, get(dealer,"horizon",10.0), fees, margin_spec, latency,
        1, Float64(price_tick), Float64(quantity_tick), output_spec, source_time,read_arbitrageur_spec(get(settings,"arbitrageur",Dict()))))
end

# Parse one typed model table; all economic units here are per tick or dimensionless, never annualized twice.
function read_dealer_model(dealer, original::DealerModelSpec=DealerModelSpec())
    table=get(dealer,"model",Dict{String,Any}())
    table isa AbstractDict || throw(ArgumentError("dealer.model must be a table"))
    allowed=string.(fieldnames(DealerModelSpec))
    all(key -> key in allowed && key != "policy",keys(table)) || throw(ArgumentError("unknown dealer.model key; select policy with dealer.policy"))
    values=map(fieldnames(DealerModelSpec)) do field
        value=field===:policy ? get(dealer,"policy",string(original.policy)) : get(table,string(field),getfield(original,field))
        if field in (:policy,:solver)
            value isa Union{Symbol,AbstractString} || throw(ArgumentError("$field must be a string"))
            Symbol(value)
        elseif field===:observation_seed
            value=="run_seed" && (value=nothing)
            isnothing(value) || value isa Int && !(value isa Bool) && value>=0 || throw(ArgumentError("observation_seed must be a nonnegative integer"))
            value
        elseif getfield(original,field) isa Bool
            value isa Bool || throw(ArgumentError("$field must be true or false"))
            value
        elseif getfield(original,field) isa Int
            value isa Int && !(value isa Bool) || throw(ArgumentError("$field must be an integer"))
            value
        else
            checked_unit_number(value,"dealer.model.$field";nonnegative=true)
        end
    end
    return validate_dealer_model(DealerModelSpec(values...))
end

# Numerical resolutions are explicit controls, while unsupported economic choices fail clearly.
function validate_dealer_model(model::DealerModelSpec)
    model.policy in (:dynamic,:legacy_as) || throw(ArgumentError("dealer.policy must be dynamic or legacy_as"))
    model.capital_coefficient > 0 && isfinite(model.capital_coefficient) || throw(ArgumentError("risk capital coefficient must be positive"))
    0<=model.minimum_fill_probability<=1 || throw(ArgumentError("fill probability threshold must be in [0,1]"))
    0 <= model.information_precision <= 1 || throw(ArgumentError("information_precision must be in [0,1]"))
    isfinite(model.specialist_noise_std^2) && 0 <= model.integrated_noise_std <= model.specialist_noise_std || throw(ArgumentError("invalid observation-noise scales"))
    model.price_nodes >= 3 && model.quote_nodes >= 3 && model.scenario_count >= 3 && model.gap_nodes >= 3 ||
        throw(ArgumentError("insufficient dealer numerical grid resolution"))
    model.inventory_block_ticks > 0 && model.cache_entries > 0 && model.distance_nodes >= 5 || throw(ArgumentError("invalid dealer cache/distance grid"))
    all(x -> isfinite(x) && x > 0,(model.price_half_width,model.gap_half_width,model.quote_range_multiple)) || throw(ArgumentError("dealer grid widths must be positive"))
    model.solver in (:cached,:local_reference) || throw(ArgumentError("dealer solver must be cached or local_reference"))
    model.diagnostic_interval >= 0 || throw(ArgumentError("diagnostic_interval must be nonnegative"))
    return model
end

# Unknown keys fail early, and no rate or covariance here is independently annualized.
function read_arbitrageur_spec(table)
    allowed=string.(fieldnames(ArbitrageurSpec))
    all(key->key in allowed,keys(table)) || throw(ArgumentError("unknown arbitrageur setting"))
    defaults=ArbitrageurSpec()
    values=map(fieldnames(ArbitrageurSpec)) do field
        value=get(table,string(field),getfield(defaults,field))
        if getfield(defaults,field) isa Bool
            value isa Bool || throw(ArgumentError("arbitrageur.$field must be Boolean"))
        elseif getfield(defaults,field) isa Int
            value isa Int && !(value isa Bool) || throw(ArgumentError("arbitrageur.$field must be an integer"))
        else
            value=checked_unit_number(value,"arbitrageur.$field";positive=true)
        end
        value
    end
    spec=ArbitrageurSpec(values...)
    spec.pair_index>0 && spec.spread_nodes>=3 && spec.momentum_nodes>=3 && spec.utilization_nodes>=3 &&
        spec.imbalance_nodes>=3 && spec.action_nodes>=2 && spec.max_iterations>0 && spec.diagnostic_interval>=0 ||
        throw(ArgumentError("invalid arbitrageur pair or numerical resolution"))
    spec.forgetting_factor<=1 || throw(ArgumentError("arbitrageur forgetting_factor must be in (0,1]"))
    return spec
end

# TOML cannot represent nothing; the explicit string avoids Inf in integer-grid conversion.
function read_inventory_limit(value)
    value == "unlimited" && return nothing
    value isa Real && !(value isa Bool) && isfinite(value) && value >= 0 || throw(ArgumentError("inventory limit must be nonnegative or unlimited"))
    return Float64(value)
end
