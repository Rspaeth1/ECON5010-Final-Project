# A recorder receives only the same frozen protocol values as any other policy.
mutable struct CutoffRecorder <: F.TradingAgent
    id::Symbol
    bootstrap::Vector{Any}
    ordinary::Vector{Any}
end
F.agent_group(::CutoffRecorder)=:recorder
F.agent_assets(::CutoffRecorder,::Int)=1:1
F.agent_limit(::CutoffRecorder)=0.0
function F.bootstrap_plan(agent::CutoffRecorder,context::F.AgentContext)
    push!(agent.bootstrap,context)
    return F.OrderPlan(agent.id)
end
function F.agent_plan(agent::CutoffRecorder,context::F.AgentContext)
    push!(agent.ordinary,context)
    return F.OrderPlan(agent.id)
end

# Invalid opening instructions must not bypass the ordinary plan's owner/asset contract.
struct InvalidOpeningAgent <: F.TradingAgent
    id::Symbol
    wrong_owner::Bool
end
F.agent_group(::InvalidOpeningAgent)=:recorder
F.agent_assets(::InvalidOpeningAgent,::Int)=1:1
F.agent_limit(::InvalidOpeningAgent)=1.0
F.bootstrap_plan(agent::InvalidOpeningAgent,::F.AgentContext)=F.OrderPlan(
    agent.wrong_owner ? :dealer_1 : agent.id,
    (F.NewOrder(agent.wrong_owner ? 1 : 2,F.LimitOrder(1,50.0)),))

@testset "Bootstrap ownership and routing use the common policy contract" begin
    config=dgp_fixture(periods=0,mutate=settings ->
        (settings["latency"]["group_order"]=["dealer","liquidity","informed","arbitrageur","recorder"]))
    drivers=draw_primitives(Xoshiro(1),config)
    path=reference_path(config,drivers)
    for wrong_owner in (true,false)
        @test_throws ArgumentError prepare_run(config,path,drivers;
            additional_agents=[InvalidOpeningAgent(:invalid_opening,wrong_owner)])
    end
end

@testset "Dealer and informed decisions precede earlier arrivals and closing publication" begin
    config=dgp_fixture(periods=2,mutate=settings -> begin
        settings["flow"]["informed_lookahead"]=2
        settings["flow"]["liquidity_min_size"]=3
        settings["flow"]["liquidity_max_size"]=3
        settings["latency"]["mode"]="fixed"
        settings["latency"]["group_order"]=["liquidity","informed","arbitrageur","dealer","recorder"]
    end)
    drivers=zero_brownian!(draw_primitives(Xoshiro(8),config;
        events=[F.MarketEvent(1,0.5,1,10,0.1)]))
    path=reference_path(config,drivers)
    drawn=draw_trading_inputs(config)
    flow=F.TradingInputs(drawn.arrivals,trues(size(drawn.directions)),drawn.sizes,fill(1.0,size(drawn.sizes)),
        drawn.latency_seed,drawn.root_seed,drawn.identity,"fixed buys for cutoff audit")
    recorder=CutoffRecorder(:cutoff_recorder,Any[],Any[])
    state=prepare_run(config,path,flow;additional_agents=[recorder])
    opening=only(recorder.bootstrap)
    @test all(book -> isempty(book.book.bids) && isempty(book.book.asks),opening.books)
    @test opening.information === nothing && all(isnan,opening.published_midpoints)
    @test isempty(recorder.ordinary)
    informed=only(agent for agent in state.agents if agent isa F.InformedTrader)
    dealer=state.dealers[1]
    dealer_context=F.agent_context(state,dealer)
    informed_context=F.agent_context(state,informed)
    frozen=unit_snapshot(informed_context)
    dealer_expected=F.agent_plan(dealer,dealer_context)
    informed_expected=F.agent_plan(F.InformedTrader(config),informed_context)
    @test isempty(dealer_expected.messages)
    @test length(informed_expected.messages)==4
    @test all(message -> message.order.signed_quantity==200.0,informed_expected.messages)
    step!(state)
    @test unit_snapshot(only(plan for plan in state.last_plans if plan.owner===dealer.id))==unit_snapshot(dealer_expected)
    @test unit_snapshot(only(plan for plan in state.last_plans if plan.owner===informed.id))==unit_snapshot(informed_expected)
    @test F.market_account(state.market,dealer.id).inventory[1]==-10
    @test F.market_account(state.market,informed.id).inventory[1]==7
    @test isempty(state.books[1].asks)
    F.advance_dealer_observations!(state.dealer_observations,state.reference,1)
    next_dealer_context=F.agent_context(state,dealer)
    @test isempty(F.agent_plan(dealer,dealer_context).messages)
    @test !isempty(F.agent_plan(dealer,next_dealer_context).messages)
    @test isequal(unit_snapshot(informed_context),frozen)
    @test unit_snapshot(F.agent_plan(F.InformedTrader(config),informed_context))==unit_snapshot(informed_expected)
    @test all(isnan,only(recorder.ordinary).published_midpoints)
    @test informed.spread_times==zeros(Int,4)
    spreads=copy(informed.spreads)
    published=Tuple(state.published_midpoints)
    # At tick one the initial asks are absent; new closing quotes must not refresh this cutoff's spread.
    step!(state)
    @test recorder.ordinary[2].published_midpoints==published
    @test informed.spreads==spreads && informed.spread_times==zeros(Int,4)
    @test any(book -> !isempty(book.asks),state.books)
    @test all(context -> context.information===nothing,recorder.ordinary)
    foreach(check_private_boundary,(opening,recorder.ordinary...,dealer_context,informed_context))
    check_exchange(state.market,state.books)
end
