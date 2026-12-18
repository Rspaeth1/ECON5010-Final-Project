# Dynamic-policy fixtures are separate from legacy venue/DGP regression fixtures.
function dynamic_fixture(;horizon=2,periods=2,mutate=settings->nothing)
    settings=unit_fixture_settings()
    settings["run"]["periods"]=periods
    settings["dealer"]["policy"]="dynamic"
    settings["dealer"]["horizon"]=horizon
    settings["dealer"]["limit"]=3.0
    settings["dealer"]["quote_quantity"]=2.0
    settings["dealer"]["model"]=Dict("price_nodes"=>21,"quote_nodes"=>5,"gap_nodes"=>5,
        "distance_nodes"=>41,"inventory_block_ticks"=>2,"minimum_fill_probability"=>0.01,
        "specialist_noise_std"=>0.002,"integrated_noise_std"=>0.0005,"diagnostic_interval"=>1)
    settings["flow"]["informed_enabled"]=false
    mutate(settings)
    return load_config(settings)
end

@testset "Analytical specialist moments, scenarios and causal scalar filtering" begin
    config=dynamic_fixture()
    pair=config.pairs[1];m=F.structural_pair_moments(config,pair)
    market=config.fundamentals
    ey=market.jump_scale*(2market.jump_up_probability-1)*market.jump_magnitude_mean
    ey2=market.jump_scale^2*(market.jump_magnitude_mean^2+market.jump_magnitude_mean)
    bars=[(f.variance.omega+f.variance.eta*market.jump_rate*ey2+f.variance.zeta)/(1-f.variance.alpha-f.variance.beta) for f in market.factors]
    qm=sum(f.weight^2*v for (f,v) in zip(market.factors,bars))+market.jump_rate*ey2
    bm=market.log_growth+sum(f.weight*f.drift for f in market.factors)+market.jump_rate*ey
    @test m.market_variance≈qm && m.market_drift≈bm
    @test collect(m.factor_variances)≈bars
    @test m.kappa≈pair.correction_1+pair.hedge_ratio*pair.correction_2
    @test m.equilibrium_gap≈m.chi*bm/m.kappa
    @test m.unconditional_drifts[1]≈pair.loading_1*bm-pair.correction_1*m.equilibrium_gap
    @test m.unconditional_drifts[2]≈pair.loading_2*bm+pair.correction_2*m.equilibrium_gap
    @test m.innovation_variances[1]≈pair.loading_1^2*qm+pair.residual_sigma_1^2
    @test m.innovation_variances[2]≈pair.loading_2^2*qm+pair.residual_sigma_2^2
    @test m.gap_variance≈m.chi^2*qm+pair.residual_sigma_1^2+pair.hedge_ratio^2*pair.residual_sigma_2^2
    @test m.asset_gap_covariances[1]≈pair.loading_1*m.chi*qm+pair.residual_sigma_1^2
    @test m.asset_gap_covariances[2]≈pair.loading_2*m.chi*qm-pair.hedge_ratio*pair.residual_sigma_2^2
    for kappa in (1e-10,1e-4,0.08,2.0)
        i1,i2=F.integrated_gap_loadings(kappa)
        # Midpoint numerical quadrature is independent of the analytical/series implementation.
        a=[-expm1(-kappa*(j-0.5)/10000)/kappa for j in 1:10000]
        @test i1≈sum(a)/10000 rtol=1e-8
        @test i2≈sum(abs2,a)/10000 rtol=1e-8
    end
    i1,i2=F.integrated_gap_loadings(m.kappa)
    @test collect(m.process_variances)≈[m.innovation_variances[i]+2m.correction_coefficients[i]*m.asset_gap_covariances[i]*i1+m.correction_coefficients[i]^2*m.gap_variance*i2 for i in 1:2]
    z,p=F.innovation_scenarios()
    @test collect(z)==[-2,-1,0,1,2]
    @test [sum(p.*z.^j) for j in 0:4]≈[1,0,1,0,3] atol=1e-14
    for n in (3,7)
        z,p=F.innovation_scenarios(n)
        @test [sum(p.*z.^j) for j in 0:4]≈[1,0,1,0,3] atol=1e-12
    end
    @test collect(F.update_scalar_filter(2.0,0.4,3.0,0.1))≈[2.8,0.08,0.8]
    @test F.update_scalar_filter(2.0,0.0,3.0,0.0)==(3.0,0.0,1.0)
    pinf=F.steady_filter_variance(0.03,0.02)
    @test pinf≈(pinf+0.03)*0.02/(pinf+0.03+0.02)
    @test F.steady_filter_variance(1e-300,1e300)≈1.0
    path=reference_path(config,draw_primitives(Xoshiro(34),config))
    runtime=prepare_run(config,path)
    y0=copy(runtime.dealer_observations.current)
    dealer=runtime.dealers[1]
    before=(dealer.belief.log_price,dealer.belief.variance)
    step!(runtime)
    @test runtime.dealer_observations.current==y0
    @test (dealer.belief.log_price,dealer.belief.variance)==before
    prior_x,prior_p,previous_drift=dealer.belief.log_price,dealer.belief.variance,dealer.belief.previous_drift
    step!(runtime)
    y=runtime.dealer_observations.current[1]
    noise=runtime.dealer_observations.variances[1]
    expected=F.update_scalar_filter(prior_x+previous_drift,prior_p+m.process_variances[1],y,noise)
    @test dealer.belief.log_price≈expected[1] && dealer.belief.variance≈expected[2]
    expected_gap=isfinite(dealer.belief.paired_midpoint) ? dealer.belief.log_price-pair.hedge_ratio*log(dealer.belief.paired_midpoint)-pair.initial_target : m.equilibrium_gap
    @test dealer.belief.gap≈expected_gap
    # A rank/mode/flow seed change cannot redraw the private observation stream or alter the DGP.
    changed=dynamic_fixture(mutate=s->begin s["latency"]["mode"]="fixed";s["flow"]["liquidity_probability"]=0.2 end)
    other=prepare_run(changed,path,draw_trading_inputs(changed;seed=UInt64(871)))
    @test other.dealer_observations.current==y0
    @test other.reference.prices==runtime.reference.prices
    @test !hasproperty(F.agent_context(other,other.dealers[1]).information,:reference_price)
    @test all(isnan,F.agent_context(other,other.dealers[1]).published_midpoints)
    precise=dynamic_fixture(mutate=s->(s["dealer"]["model"]["information_precision"]=1.0))
    low=F.DealerObservationState(config);high=F.DealerObservationState(precise)
    reference=F.runtime_reference(path)
    F.advance_dealer_observations!(low,reference,0);F.advance_dealer_observations!(high,reference,0)
    @test high.current.-log.(reference.prices[:,1])≈0.25.*(low.current.-log.(reference.prices[:,1])) atol=1e-15
    market,books=exchange_fixture(;n=4)
    second_leg=F.Dealer(config,2);second_leg.id=:a
    second_context=test_context(market,books,:a;information=(log_price_observation=log(105.0),paired_public_midpoint=100.0))
    F.update_dealer_belief!(second_leg.belief,second_leg.problem,second_context,2)
    @test second_leg.belief.gap≈log(100.0)-pair.hedge_ratio*second_leg.belief.log_price-pair.initial_target
    @test second_leg.belief.previous_drift≈m.unconditional_drifts[2]+pair.correction_2*m.integrated_decay*second_leg.belief.deviation
    retained=dynamic_fixture(mutate=s->(s["pairs"][1]["retention_probability"]=0.5))
    @test reference_path(retained,draw_primitives(Xoshiro(1),retained)) isa F.ReferencePath
    @test_throws ArgumentError F.Dealer(retained,1)
end

@testset "Full demand law and bounded cumulative fill estimates" begin
    config=dynamic_fixture(horizon=3)
    problem=F.DealerProblem(config,1)
    law=problem.demand
    @test sum(law.probabilities)≈1
    @test F.eligible_demand_probability(law,1,99.9,100.0)+F.eligible_demand_probability(law,-1,100.1,100.0)<=law.arrival_probability
    samples=randexp(Xoshiro(93),100000).*inv(law.rate)
    @test sum(samples)/length(samples)≈inv(law.rate) rtol=0.01
    threshold=0.001
    @test count(>=(threshold),samples)/length(samples)≈exp(-threshold/inv(law.rate)) atol=0.006
    @test F.capped_fill_distribution(law,2).ticks==[1,2]
    @test F.capped_fill_distribution(law,2).probabilities≈[1/3,2/3]
    for probability in (0.0,1.0)
        directed=dynamic_fixture(mutate=s->(s["flow"]["liquidity_buy_probability"]=probability))
        draws=draw_trading_inputs(directed)
        @test all(==(probability==1),draws.directions)
        @test draws.arrivals==draw_trading_inputs(config).arrivals
        @test draws.sizes==draw_trading_inputs(config).sizes
    end
    for side in (-1,1),distance in (-0.005,0.0,0.005),d in (-0.02,0.0,0.02)
        price=100exp(side>0 ? -distance : distance)
        values=[F.dealer_cumulative_fill_probability(problem,side,price,100.0,d,0;horizon=h) for h in 0:5]
        @test first(values)==0 && all(0 .<=values.<=1)
        @test minimum(diff(values))>=-1e-12
        @test F.dealer_cumulative_fill_probability(problem,side,price,100.0,d,3)==0
    end
    # H=2 direct weighted survival confirms the return sign on both distance definitions.
    for side in (-1,1),d in (-0.02,0.02)
        distance=0.001
        price=100exp(side>0 ? -distance : distance)
        mu=problem.moments.unconditional_drifts[1]+problem.moments.correction_coefficients[1]*problem.moments.integrated_decay*d
        sigma=sqrt(problem.moments.process_variances[1])
        expected=1-(1-F.dealer_positive_fill_probability(problem,side,distance,0))*sum(problem.weights[k]*(1-F.dealer_positive_fill_probability(problem,side,distance+side*(mu+sigma*problem.nodes[k]),0)) for k in eachindex(problem.nodes))
        @test F.dealer_cumulative_fill_probability(problem,side,price,100.0,d,0;horizon=2)≈expected atol=0.003
    end
end

@testset "Liquidity bounds, observed-midpoint fallback and empirical execution eligibility" begin
    config=dynamic_fixture(horizon=1)
    agent=F.LiquidityTrader(config,1);agent.id=:a
    market,books=exchange_fixture(;n=4)
    info=(arrival=0.0,direction=true,size=1.0,concession=0.001)
    @test isempty(F.agent_plan(agent,test_context(market,books,:a;information=info,published=fill(500.0,4))).messages)
    bid=send!(market,books,:b,F.LimitOrder(3,99))
    send!(market,books,:c,F.LimitOrder(-3,101))
    for side in (-1,1)
        observation=merge(info,(direction=side>0,))
        plan=F.agent_plan(agent,test_context(market,books,:a;information=observation))
        @test length(plan.messages)==1
        request=only(plan.messages).order
        @test request isa F.LimitOrder && request.marketable && request.tif isa F.TICK
        @test sign(request.signed_quantity)==side
        bound=100exp(side*0.001)
        @test side>0 ? request.price<=bound : request.price>=bound
        @test isinteger(round(request.price/0.01;digits=10))
        id=send!(market,books,:a,request)
        @test books[1].active[id].kind===:marketable_limit
        F.end_latency_step!(market,books[1],0,4,4)
        @test !haskey(books[1].active,id)
    end
    F.execute_message!(market,books[1],:b,1,1,4,F.CancelOrder(1,bid))
    fallback=F.agent_plan(agent,test_context(market,books,:a;time=1,information=info,published=fill(500.0,4)))
    @test only(fallback.messages).order.price==F.bounded_limit_price(100exp(0.001),1,0.01)
    fresh=F.LiquidityTrader(config,1);fresh.id=:a
    @test isempty(F.agent_plan(fresh,test_context(market,books,:a;time=1,information=info,published=fill(500.0,4))).messages)
    law=F.DealerProblem(config,1).demand
    rng=Xoshiro(913);counts=zeros(Int,2);n=50000
    for _ in 1:n
        arrival=rand(rng)<law.arrival_probability
        buy=rand(rng)<law.buy_probability
        u=randexp(rng)*inv(law.rate)
        bound=100exp(buy ? u : -u)
        rounded=F.bounded_limit_price(bound,buy ? 1 : -1,0.01)
        if arrival && !isnothing(rounded) && (buy ? rounded>=100.1 : rounded<=99.9)
            counts[buy ? 2 : 1]+=1
        end
    end
    @test counts[1]/n≈F.eligible_demand_probability(law,1,99.9,100.0) atol=0.006
    @test counts[2]/n≈F.eligible_demand_probability(law,-1,100.1,100.0) atol=0.006
end

