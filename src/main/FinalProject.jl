# Reusable components are loaded by responsibility, without constructing or running a market.
module FinalProject
using Random
using TOML
using Serialization
using SHA
using LinearAlgebra
include("../virtual_exchange/order_book.jl")
include("../virtual_exchange/accounting.jl")
include("../virtual_exchange/matching_engine.jl")
include("../virtual_exchange/execution.jl")
include("../virtual_exchange/latency.jl")
include("time_units.jl")
include("config.jl")
include("../price_series_generation/provenance.jl")
include("../price_series_generation/variance.jl")
include("../price_series_generation/random_draws.jl")
include("../price_series_generation/reference_prices.jl")
include("trading_inputs.jl")
include("../agents/agent_interface.jl")
include("../agents/agent_order_logic.jl")
include("../agents/agent_model_math.jl")
include("../agents/agent_liquidity_demand.jl")
include("../agents/agent_structural_moments.jl")
include("../agents/agent_dealer_beliefs.jl")
include("../agents/agent_dealer_solver.jl")
include("../agents/agent_dealer_orders.jl")
include("../agents/agent_dealer_legacy_as.jl")
include("../agents/agent_dealer.jl")
include("../agents/agent_liquidity_trader.jl")
include("../agents/agent_informed_trader.jl")
include("../agents/agent_arbitrageur_beliefs.jl")
include("../agents/agent_arbitrageur_execution.jl")
include("../agents/agent_arbitrageur_grid.jl")
include("../agents/agent_arbitrageur_solver.jl")
include("../agents/agent_arbitrageur.jl")
include("reporting.jl")
include("reporting_units.jl")
include("reference_data.jl")
include("observations.jl")
include("research_diagnostics.jl")
include("simulation.jl")
include("research_performance.jl")
export load_config, rebase_settings, draw_primitives, reference_path, simulate, simulation_timestamps
export prepare_reference_data, draw_trading_inputs, prepare_run, step!, simulation_result
end
