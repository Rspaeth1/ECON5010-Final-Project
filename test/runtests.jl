# Load local scripts directly; no package registration or generated CSV is required.
include(joinpath(@__DIR__, "..", "src", "main", "FinalProject.jl"))
using .FinalProject
using Random, Test, TOML, LinearAlgebra
const F = FinalProject
include("helpers.jl")
@testset "Market, agents, DGP and runtime" begin
    include("reference_prices.jl")
    include("time_units.jl")
    include("order_book.jl")
    include("execution.jl")
    include("fees.jl")
    include("limit_conversion.jl")
    include("book_views.jl")
    include("agent_policies.jl")
    include("simulation.jl")
    include("simulation_progress.jl")
    include("reporting.jl")
    include("architecture.jl")
    include("timing_boundaries.jl")
    include("latency.jl")
    include("exchange_invariants.jl")
    include("dynamic_specialist.jl")
    include("specialist_integration.jl")
    include("mandatory_quoting.jl")
    include("cara_kl.jl")
    include("cpu_optimizations.jl")
    include("workspace_optimizations.jl")
    include("paired_experiment.jl")
    include("dp_nodes.jl")
end
