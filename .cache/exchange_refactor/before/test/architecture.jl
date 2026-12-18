# Keep the strategy/exchange boundary explicit as additional policies and order types are added.
@testset "Exchange and strategy file boundaries" begin
    root = joinpath(@__DIR__, "..", "src")
    policy_types = r"\b(Dealer|DealerSpec|LiquidityTrader|InformedTrader|InformedTradingState|Arbitrageur|ShockSignal)\b"
    policy_decisions = r"\b(profitable_entry_quantity|projected_cash_after_full_exit|quote_asset|informed_jump_signal)\s*\("
    exchange_writes = r"\b(submit_order!|settle_fill!|settle_trade!|cancel_limit_orders!|reserve_order_ticks!|apply_taker_fills!)\s*\("
    for name in ("accounting.jl", "execution.jl", "latency.jl", "matching_engine.jl", "order_book.jl")
        source = read(joinpath(root, "virtual_exchange", name), String)
        @test !occursin(policy_types, source)
        @test !occursin(policy_decisions, source)
        @test !occursin(r"\b(forecast_immediate_fills|project_book_after_cancel_replace|build_agent_order)\s*\(", source)
    end
    shared = read(joinpath(root, "agents", "agent_order_logic.jl"), String)
    @test !occursin(policy_types, shared)
    @test !occursin(policy_decisions, shared)
    @test !occursin(exchange_writes, shared)
    for name in ("agent_dealer.jl", "agent_informed_trader.jl", "agent_liquidity_trader.jl", "agent_arbitrageur.jl")
        source = read(joinpath(root, "agents", name), String)
        @test !occursin(exchange_writes, source)
        @test !occursin(r"\.cash\s*=(?!=)|\.inventory\[[^\]\r\n]*\]\s*=(?!=)", source)
    end
    simulation = read(joinpath(root, "main", "simulation.jl"), String)
    @test !occursin(policy_decisions, simulation)
    @test !occursin(exchange_writes, simulation)
    @test !occursin(r"\b(execution_fee|fee_adjusted_execution_price|fee_adjusted_limit_price)\s*\(", simulation)
end
