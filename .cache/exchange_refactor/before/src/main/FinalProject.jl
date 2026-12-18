# Load the reusable pieces of the market simulator.
module FinalProject

using Random  # Draw the shocks and order flow from explicit random number generators.
using TOML  # Read parameter files for the experiments.

# Load the exchange types before the matching, execution, and scheduling code that uses them.
include("../virtual_exchange/order_book.jl")  # Define the tick grid, resting queues, and displayed prices.
include("../virtual_exchange/accounting.jl")  # Register accounts and track balances, reservations, and the fill ledger.
include("../virtual_exchange/matching_engine.jl")  # Admit orders and match the resting queues by price and time.
include("../virtual_exchange/execution.jl")  # Request orders from policies and route them to the matching engine.
include("../virtual_exchange/latency.jl")  # Assign ranks and bind scheduled turns to their participants.

# Build the model inputs and simulation context before loading the policy methods.
include("time_units.jl")  # Resolve source horizon units and preserve independent reporting metadata.
include("config.jl")  # Read the run configuration and baseline settings.
include("../price_series_generation/variance.jl")  # Evaluate the anchored variance channel and analytic conditional IV.
include("../price_series_generation/random_draws.jl")  # Coordinate independent primitive streams for prices and order flow.
include("../price_series_generation/reference_prices.jl")  # Build the fundamental factor and cointegrated reference prices.
include("reporting.jl")  # Define closing records and the reported quotes used to mark holdings.
include("reporting_units.jl")  # Derive horizon displays and save reloadable per-tick parameters.
include("simulation.jl")  # Assemble the run, advance the clock, and collect its outputs.
include("../agents/agent_order_logic.jl")  # Share read-only order constraints and fee-aware forecasts across policies.
include("../agents/agent_dealer.jl")  # Calculate dealer quotes and request a replacement ladder.
include("../agents/agent_liquidity_trader.jl")  # Sample occupied price levels and request market orders.
include("../agents/agent_informed_trader.jl")  # Use the advance market-jump signal to enter and close trades.
include("../agents/agent_arbitrageur.jl")  # Reserve the baseline turn for a future strategy.

# These are the steps a script needs to run the baseline.
export load_config, draw_primitives, reference_path, simulate, simulation_timestamps
export rebase_settings

end
