# Independent monetary terminal-utility integration, with accumulated P&L kept explicitly.
function explicit_cara_action(p,q,x,d,bid,ask,P=0.0;nextstage=false)
    S=exp(x);valuation=p.demand.valuation_model===:fundamental ? S : 100.0
    lb=isnothing(bid) ? 0.0 : F.eligible_demand_probability(p.demand,1,bid,valuation)
    la=isnothing(ask) ? 0.0 : F.eligible_demand_probability(p.demand,-1,ask,valuation)
    events=[(q,0.0,1-lb-la)]
    for (v,rho) in zip(p.demand.quantities,p.demand.probabilities)
        if !isnothing(bid)
            f=min(v,p.quote_ticks,p.limit-q);push!(events,(q+f,f*p.quantity_tick*(S-(1+p.maker_fee)*bid),lb*rho))
        end
        if !isnothing(ask)
            f=min(v,p.quote_ticks,p.limit+q);push!(events,(q-f,f*p.quantity_tick*((1-p.maker_fee)*ask-S),la*rho))
        end
    end
    mu=p.moments.unconditional_drifts[p.leg]+p.moments.correction_coefficients[p.leg]*p.moments.integrated_decay*d
    value=0.0
    for (qnext,gain,prob) in events,k in eachindex(p.nodes)
        futurex=x+mu+sqrt(p.moments.process_variances[p.leg])*p.nodes[k]
        profit=P+gain+qnext*p.quantity_tick*(exp(futurex)-S)
        utility=-expm1(-profit/p.capital)
        if nextstage
            bs,as=F.dealer_quote_candidates(p,futurex,p.moments.phi*d,1)
            utility=maximum(explicit_cara_action(p,qnext,futurex,p.moments.phi*d,b==0 ? nothing : bs[b],a==0 ? nothing : as[a],profit)
                for b in (qnext==p.limit ? (0:0) : eachindex(bs)),a in (qnext==-p.limit ? (0:0) : eachindex(as))
                if b==0 || a==0 || F.dealer_pair_feasible(bs[b],as[a],F.dealer_spread_fee(p)))
        end
        value+=prob*p.weights[k]*utility
    end
    return value
end

@testset "Gaussian-exponential law, conditional noise and independent private signals" begin
    rng=Xoshiro(712);draws=.005randn(rng,160000).+randexp(rng,160000)./100
    for c in (-.02,-.005,0.0,.005,.01,.03,.08)
        @test F.liquidity_survival(c,.005,100.0)≈count(>=(c),draws)/length(draws) atol=.004
        @test F.liquidity_survival(c,0.0,100.0)≈exp(-100max(c,0))
    end
    for sigma in (0.0,1e-9,.005,1.0),rate in (.01,100.0,1e5)
        probs=[F.liquidity_survival(c,sigma,rate) for c in (-1e300,-100.0,-1.0,0.0,1.0,100.0,1e300)]
        @test all(isfinite,probs) && all(0 .<=probs.<=1)
        @test all(diff(probs).<=1e-14)
    end
    c=dynamic_fixture(horizon=1,mutate=s->begin
        s["flow"]["valuation_model"]="fundamental";s["flow"]["observation_std"]=.005
        delete!(s["flow"],"liquidity_tolerance_mean");s["flow"]["price_tolerance_rate"]=100.0
    end)
    law=F.liquidity_demand_statistics(c)
    @test F.eligible_demand_probability(law,1,100.2,100.0)>F.eligible_demand_probability(law,1,100.0,100.0)
    @test F.eligible_demand_probability(law,-1,100.2,100.0)<F.eligible_demand_probability(law,-1,100.0,100.0)
    p=reference_path(c,draw_primitives(Xoshiro(3),c));r=prepare_run(c,p)
    a=only(a for a in r.agents if a.id===:liquidity_1);ctx=F.agent_context(r,a)
    @test ctx.information.log_price_observation==r.liquidity_observations.current[1]
    @test all(isnan,ctx.published_midpoints) && !hasproperty(ctx.information,:reference_price)
    old=copy(r.liquidity_observations.current);F.plan_tick!(r)
    @test r.liquidity_observations.current==old
    @test old!=r.dealer_observations.current
    check_policy_cache(a,Any[r.reference.prices,r.flow.concessions,r.liquidity_observations.current];root=true)
end

@testset "CARA elimination, exact monetary gains, joint factorization and common posterior action" begin
    c=dynamic_fixture(horizon=1,mutate=s->begin
        s["flow"]["valuation_model"]="fundamental";s["flow"]["observation_std"]=.005
    end)
    p=F.DealerProblem(c,1);table=F.build_dealer_continuation(p,0,0.0,.02)
    @test ndims(table.values)==3 && !hasproperty(table,:wealth)
    bids=[99.6,99.9];asks=[100.1,100.4];Pvar=4e-6
    for q in (-2,0,2),P in (-100.0,0.0,100.0)
        I=F.dealer_action_integrals(p,table,q,log(100.0),Pvar,0.0,100.0,bids,asks)
        expected=Float64[]
        for b in eachindex(bids),a in eachindex(asks)
            eu=sum(p.weights[k]*explicit_cara_action(p,q,log(100.0)+sqrt(Pvar)*p.nodes[k],0.0,bids[b],asks[a],P) for k in eachindex(p.nodes))
            factored=-expm1(-P/p.capital+F.dealer_pair_log_loss(I,b,a))
            @test eu≈factored atol=2e-14 rtol=1e-14
            push!(expected,eu)
        end
        ib,ia,_=F.dealer_best_pair(bids,I.bid_values,asks,I.ask_values;maker_fee=p.maker_fee)
        @test -expm1(-P/p.capital+F.dealer_pair_log_loss(I,ib,ia))≈maximum(expected) atol=2e-14 rtol=1e-14
        for k in eachindex(p.nodes)
            S=100exp(sqrt(Pvar)*p.nodes[k])
            @test I.lb[k,1]≈F.eligible_demand_probability(p.demand,1,bids[1],S)
        end
    end
    # A two-step explicit-P tree independently checks the continuation recursion as price resolution increases.
    c2=dynamic_fixture(horizon=2,mutate=s->begin
        s["dealer"]["model"]["quote_nodes"]=3
        s["flow"]["valuation_model"]="fundamental";s["flow"]["observation_std"]=.005
    end)
    p2=F.DealerProblem(c2,1);b=99.8;a=100.2
    exact=explicit_cara_action(p2,1,log(100.0),0.0,b,a;nextstage=true)
    errors=Float64[]
    for n in (21,41,81)
        t=F.build_dealer_continuation(p2,1,0.0,.02;local_reference=true,price_nodes=n)
        I=F.dealer_action_integrals(p2,t,1,log(100.0),0.0,0.0,100.0,[b],[a])
        push!(errors,abs(-expm1(F.dealer_pair_log_loss(I,1,1))-exact))
    end
    @test last(errors)<first(errors) && last(errors)<.001
    println("CARA two-stage absolute utility errors=",errors)
    for q in -3:3
        quotes=F.dealer_root_quotes(F.Dealer(c,1),q)
        @test isnothing(quotes.bid)==(q==3) && isnothing(quotes.ask)==(q==-3)
        if -3<q<3
            @test F.dealer_pair_feasible(quotes.bid,quotes.ask,p.maker_fee)
        end
    end
end

function arb_test_environment(;competition=.5,depth=true,limits=(20,20),marks=(100.0,110.0))
    law=F.LiquidityDemandStatistics(.8,.5,100.0,.005,:fundamental,(1,2,4),(.2,.3,.5),1.0)
    bids=ntuple(i->F.ArbitrageurLadder(depth ? [marks[i]-.1,marks[i]-.2] : Float64[],depth ? [2,3] : Int[]),2)
    asks=ntuple(i->F.ArbitrageurLadder(depth ? [marks[i]+.1,marks[i]+.2] : Float64[],depth ? [2,3] : Int[]),2)
    return F.ArbitrageurExecutionEnvironment(marks,limits,1.0,1.0,min(limits[1]*marks[1],limits[2]*marks[2]),bids,asks,law,(competition,competition),.001)
end

@testset "KL sufficient statistics, constrained batch reference, causality and missing observations" begin
    c=dynamic_fixture();ref=F.ArbitrageurReference(c,1);spec=F.ArbitrageurSpec()
    est=F.KLSpreadEstimator(ref)
    @test est.theta==(0.0,0.0) && est.variance==ref.innovation_variance
    @test ref.state_covariance≈ref.stationary_variance.*[1 1-ref.phi;1-ref.phi 2(1-ref.phi)]
    # Independent quadrature verifies the structural spread/asset-2 covariance integral.
    m=ref.moments
    quad=sum(exp(-m.kappa*u)*(m.asset_gap_covariances[2]+m.correction_coefficients[2]*m.gap_variance*(-expm1(-m.kappa*u)/m.kappa)) for u in ((1:10000).-.5)./10000)/10000
    @test ref.spread_asset2_covariance≈quad rtol=1e-9
    rng=Xoshiro(981);z=.01randn(rng,100);A=zeros(2,2);b=zeros(2);cc=0.0
    for i in 3:100
        X=[z[i-1],z[i-1]-z[i-2]];Y=z[i]-ref.phi*z[i-1]
        A+=X*X';b+=X*Y;cc+=Y^2
        F.update_kl_estimator!(est,ref,spec,z[i-1],z[i-1]-z[i-2],z[i])
    end
    @test est.A≈A && est.b≈b && est.c≈cc && est.n==98
    theta,_=F.constrained_predictive_coefficients(A+spec.reference_weight*ref.state_covariance,b,ref)
    @test collect(est.theta)≈collect(theta)
    t=collect(theta)
    @test est.variance≈(cc-2dot(t,b)+dot(t,A*t)+spec.reference_weight*(ref.innovation_variance+dot(t,ref.state_covariance*t)))/(98+spec.reference_weight)
    for i in 1:60
        K=[2.0 .8;.8 1.0];bb=20randn(rng,2)
        t,active=F.constrained_predictive_coefficients(K,bb,ref)
        @test F.arbitrageur_stable(t,ref)
        @test abs(t[2])<1 && ref.phi+t[1]<1 && ref.phi+t[1]+2t[2]>-1
        # No feasible nearby point improves the joint quadratic; this detects coordinate clipping.
        objective(x)=dot(x,K*x)-2dot(bb,x)
        for delta in ((.001,0.0),(-.001,0.0),(0.0,.001),(0.0,-.001))
            trial=collect(t)+collect(delta)
            F.arbitrageur_stable(trial,ref) && @test objective(collect(t))<=objective(trial)+1e-10
        end
    end
    obs=F.ArbitrageurObservationState();est=F.KLSpreadEstimator(ref)
    for (time,mids) in ((0,(100.0,105.0)),(1,(100.1,105.0)),(2,(100.2,105.0)),(3,(NaN,105.0)),(4,(100.3,105.0)),(5,(100.4,105.0)),(6,(100.5,105.0)))
        before=est.updates;F.update_arbitrageur_observations!(obs,est,ref,spec,mids,time)
        @test est.updates-before==(time in (2,6) ? 1 : 0)
        F.update_arbitrageur_observations!(obs,est,ref,spec,mids,time)
        @test est.updates-before==(time in (2,6) ? 1 : 0)
    end
end

@testset "Frozen bounded partial fills, inventory mesh and five versus 25 scenarios" begin
    env=arb_test_environment();spec=F.ArbitrageurSpec();ref=F.ArbitrageurReference(dynamic_fixture(),1)
    est=F.KLSpreadEstimator(ref);model=F.ArbitrageurPredictiveModel(ref,est,spec,400.0)
    for req in (-7,-4,-2,0,2,4,7)
        dist=F.arbitrageur_leg_fill_distribution(env,1,req)
        @test sum(f.probability for f in dist)≈1
        @test all(f->abs(f.ticks)<=min(abs(req),5) && (f.ticks==0 || sign(f.ticks)==sign(req)),dist)
        @test all(f->f.cost>=0,dist)
    end
    dist=F.arbitrageur_leg_fill_distribution(env,1,2)
    @test any(f->f.ticks==0,dist) && any(f->f.ticks==2,dist)
    # Original request fits at best ask. Competition cannot permit a fill at the second level.
    @test all(f->f.cost≈f.ticks*(.1+.001*100.1),dist)
    joint=F.arbitrageur_joint_fills(env,(4,-4))
    @test sum(f.probability for f in joint)≈1
    @test any(f->f.ticks1 != -f.ticks2,joint)
    prefixes=F.arbitrageur_competition_prefixes(env,1,1)
    for k in 1:2
        mass=sum(p for (prefix,q,p) in prefixes if prefix>=k)
        @test mass≈.5*.8*.5*F.liquidity_survival(log(env.asks[1].prices[k]/100),.005,100.0)
    end
    emptyenv=arb_test_environment(depth=false)
    @test isnothing(F.arbitrageur_action_distribution(emptyenv,(0,0),.01,1.0))
    @test all(f->f.ticks1==0 && f.ticks2==0,F.arbitrageur_joint_fills(emptyenv,(4,-4)))
    for q in ((0,0),(10,-9),(-10,9)),z in (-.02,0.0,.02)
        @test !isnothing(F.arbitrageur_action_distribution(env,q,z,nothing))
        @test !isnothing(F.arbitrageur_action_distribution(env,q,z,0.0))
        @test !isnothing(F.arbitrageur_action_distribution(env,q,z,1.0))
    end
    @test !F.arbitrageur_risk_reducing(env,(0,0),(10,-9))
    @test F.arbitrageur_risk_reducing(env,(10,0),(5,-4))
    @test !F.arbitrageur_risk_reducing(env,(10,0),(-5,4))
    mesh=F.arbitrageur_inventory_mesh(env,spec,(3,-2));rng=Xoshiro(84)
    @test haskey(mesh.exact,(1,0)) && haskey(mesh.exact,(-1,0)) && haskey(mesh.exact,(0,0))
    for _ in 1:300
        q=(40rand(rng)-20,40rand(rng)-20);idx,w=F.arbitrageur_inventory_weights(mesh,q)
        @test all(>=(0),w) && sum(w)≈1
        @test sum(w[k]*mesh.ticks[idx[k]][1] for k in 1:3)≈q[1] atol=1e-10
        @test sum(w[k]*mesh.ticks[idx[k]][2] for k in 1:3)≈q[2] atol=1e-10
    end
    grid=F.arbitrageur_grid(env,model,spec,(0,0),.01,0.0)
    @test length(grid.eta)==1 && first(grid.z)<0<last(grid.z)
    est.theta=(.01,1e-12);nonzero=F.ArbitrageurPredictiveModel(ref,est,spec,400.0)
    @test length(F.arbitrageur_grid(env,nonzero,spec,(0,0),.01,0.0).eta)==5
    for b in (-500.0,0.0,500.0),u in (-120.0,0.0,120.0)
        cont=(z,e)->10z+20e
        @test F.arbitrageur_linear_log_post(nonzero,.01,.0001,b,u,cont)≈F.arbitrageur_linear_log_post(nonzero,.01,.0001,b,u,cont;factorized=false) atol=1e-14
    end
end

@testset "Entropic Bellman residual, warm starts, exact root and grid sensitivity" begin
    env=arb_test_environment(limits=(8,8));ref=F.ArbitrageurReference(dynamic_fixture(),1)
    est=F.KLSpreadEstimator(ref);est.theta=(.001,.015)
    spec=F.ArbitrageurSpec(spread_nodes=9,momentum_nodes=3,utilization_nodes=9,imbalance_nodes=5,action_nodes=9,value_tolerance=.002)
    model=F.ArbitrageurPredictiveModel(ref,est,spec,400.0)
    work=F.arbitrageur_workspace(env,model,spec,(2,-1),.01,.0001)
    cold=F.solve_arbitrageur(work,spec);warm=F.solve_arbitrageur(work,spec;previous=cold)
    @test cold.converged && warm.converged && warm.iterations<=cold.iterations
    @test maximum(abs.(cold.values-warm.values))<=2spec.value_tolerance
    @test cold.residual<=(1-model.beta)*spec.value_tolerance
    next=similar(cold.values);post=similar(next)
    F.arbitrageur_bellman!(next,post,cold.values,work)
    @test maximum(abs.(next-cold.values))≈cold.residual
    F.arbitrageur_bellman!(next,post,cold.values.+2,work)
    @test maximum(abs.(next.-cold.values))<=2model.beta+cold.residual+1e-10
    q=(2,-1);fills=F.arbitrageur_joint_fills(env,(-1,2));z=.01;eta=.0001
    terms=Float64[]
    for f in fills,j in 1:5,k in 1:5
        zn=(model.phi0+model.theta1)*z+eta+model.sigma*F.FIVE_PRICE_NODES[j];en=model.theta2*(zn-z)
        R2=model.mu2+model.correction2*model.decay_integral*z+model.covariance_ratio*(zn-model.phi0*z)+model.sigma_perp*F.FIVE_PRICE_NODES[k]
        R1=zn-z+model.hedge_ratio*R2
        gain=env.marks[1]*(q[1]+f.ticks1)*expm1(R1)+env.marks[2]*(q[2]+f.ticks2)*expm1(R2)-f.cost
        cont=F.arbitrageur_value(cold,zn,en,(Float64(q[1]+f.ticks1),Float64(q[2]+f.ticks2)))
        push!(terms,f.probability*F.FIVE_PRICE_WEIGHTS[j]*F.FIVE_PRICE_WEIGHTS[k]*exp(-model.gamma*(gain+model.beta*cont)))
    end
    @test F.arbitrageur_root_value(cold,q,z,eta,fills)≈-log(sum(terms))/model.gamma atol=1e-10
    # Discrete small-risk-aversion limit independently approaches expected linear monetary gain.
    neutral=F.ArbitrageurPredictiveModel(ref,est,spec,1e10)
    b=300.0;u=40.0;dz=(neutral.phi0+neutral.theta1-1)*z+eta
    expected=b*dz+u*(neutral.mu2+neutral.correction2*neutral.decay_integral*z+neutral.covariance_ratio*(dz+(1-neutral.phi0)*z))
    @test -F.arbitrageur_linear_log_post(neutral,z,eta,b,u,(z,e)->0.0)/neutral.gamma≈expected atol=1e-5
    capspec=F.ArbitrageurSpec(max_iterations=1)
    capped=F.solve_arbitrageur(work,capspec)
    @test !capped.converged && capped.residual>0
    sensitivity=NamedTuple[]
    for (label,sp,domain) in ((:starting,spec,1.0),(:domain,spec,1.5),
        (:spread,F.ArbitrageurSpec(spread_nodes=17,momentum_nodes=3,utilization_nodes=9,imbalance_nodes=5,action_nodes=9,value_tolerance=.002),1.0),
        (:momentum,F.ArbitrageurSpec(spread_nodes=9,momentum_nodes=5,utilization_nodes=9,imbalance_nodes=5,action_nodes=9,value_tolerance=.002),1.0),
        (:inventory,F.ArbitrageurSpec(spread_nodes=9,momentum_nodes=3,utilization_nodes=21,imbalance_nodes=9,action_nodes=9,value_tolerance=.002),1.0),
        (:actions,F.ArbitrageurSpec(spread_nodes=9,momentum_nodes=3,utilization_nodes=9,imbalance_nodes=5,action_nodes=21,value_tolerance=.002),1.0))
        ws=F.arbitrageur_workspace(env,model,sp,q,z,eta;domain_multiplier=domain);sol=F.solve_arbitrageur(ws,sp)
        @test sol.converged
        actions=[F.arbitrageur_action_distribution(env,q,z,a) for a in Iterators.flatten(((nothing,),F.arbitrageur_action_alphas(env,q,z,sp))) ]
        root=maximum(F.arbitrageur_root_value(sol,q,z,eta,a.fills) for a in actions if !isnothing(a))
        push!(sensitivity,(label=label,root=root,states=length(sol.values),iterations=sol.iterations,hits=ws.boundary_hits,residual=sol.residual))
    end
    println("Arbitrageur grid/domain sensitivity=",sensitivity)
end

@testset "Active arbitrageur frozen information, missing-state reductions and skip causality" begin
    s=unit_fixture_settings();s["run"]["periods"]=3
    s["arbitrageur"]=Dict("enabled"=>true,"spread_nodes"=>5,"momentum_nodes"=>3,
        "utilization_nodes"=>5,"imbalance_nodes"=>3,"action_nodes"=>5)
    c=load_config(s);agent=F.Arbitrageur(c);agent.id=:a
    market,books=exchange_fixture(;n=4,limits=(200.,200.,200.))
    for i in 1:2
        send!(market,books,:b,F.LimitOrder(10,99.9+(i-1)*5);asset=i)
        send!(market,books,:c,F.LimitOrder(-10,100.1+(i-1)*5);asset=i)
    end
    for t in 0:2
        F.agent_plan(agent,test_context(market,books,:a;time=t))
    end
    @test agent.estimator.updates==1
    capital=agent.capital;complete=(agent.observations.complete_z,agent.observations.complete_v)
    for o in collect(values(books[2].active))
        F.execute_message!(market,books[2],o.owner,3,1,4,F.CancelOrder(2,o.id))
    end
    plan=F.agent_plan(agent,test_context(market,books,:a;time=3))
    @test agent.capital==capital && agent.estimator.updates==1
    @test agent.last_diagnostic.reducing_only && agent.last_diagnostic.valuation_time==2
    @test (agent.observations.complete_z,agent.observations.complete_v)==complete
    @test !any(m->m isa F.NewOrder,plan.messages)
    @test agent.last_diagnostic.skip_reason===:zero_executable_actions
    # Public observations continue updating even when the opposite book sides have zero depth.
    obs=agent.observations
    @test obs.marks[2]==105.0
    path=reference_path(c,draw_primitives(Xoshiro(6),c));r=prepare_run(c,path);other=prepare_run(c,path)
    a=last(r.agents);b=last(other.agents)
    # Private dealer/customer noises and the realized rank RNG cannot affect the same frozen arb decision.
    other.dealer_observations.current .+= .3;other.liquidity_observations.current .-= .5
    rand(other.latency_rng,100)
    p1=F.agent_plan(a,F.agent_context(r,a));p2=F.agent_plan(b,F.agent_context(other,b))
    @test unit_snapshot(p1)==unit_snapshot(p2)
    @test a.estimator.theta==b.estimator.theta && a.capital==b.capital
    check_policy_cache(a,Any[r.reference.prices,r.flow.arrivals,r.dealer_observations.current,r.liquidity_observations.current];root=true)
    @test all(isnan,F.agent_context(r,a).published_midpoints)
    @test F.agent_context(r,a).information===nothing
    # Fee-adjusted mandatory quotes can conflict with a high probability threshold, but neither side is withdrawn.
    expensive=dynamic_fixture(horizon=1,mutate=s->begin
        s["exchange"]["maker_fee_rate"]=.02
        s["dealer"]["model"]["minimum_fill_probability"]=.45
    end)
    quote_result=F.dealer_root_quotes(F.Dealer(expensive,1),0)
    @test F.dealer_pair_feasible(quote_result.bid,quote_result.ask,.02)
    @test quote_result.bid_threshold_conflict || quote_result.ask_threshold_conflict
    # A deliberately profitable public mispricing must produce real independent orders, rather than a dormant policy.
    active=F.Arbitrageur(c);active.id=:a
    venue,ladders=exchange_fixture(;n=4)
    for (asset,mid) in enumerate((112.0,105.0))
        send!(venue,ladders,:b,F.LimitOrder(10,mid-.01);asset)
        send!(venue,ladders,:c,F.LimitOrder(-10,mid+.01);asset)
    end
    intentions=F.agent_plan(active,test_context(venue,ladders,:a))
    requests=filter(m->m isa F.NewOrder,intentions.messages)
    @test length(requests)==2
    @test all(m->m.order isa F.LimitOrder && m.order.marketable && m.order.tif isa F.TICK,requests)
    @test only(m for m in requests if m.asset==1).order.signed_quantity<0
    @test only(m for m in requests if m.asset==2).order.signed_quantity>0
    # Remove leg-2 offers AFTER the cutoff. Leg 1 must still fill, leaving real residual risk.
    for o in collect(ladders[2].asks)
        F.execute_message!(venue,ladders[2],o.owner,0,1,4,F.CancelOrder(2,o.id))
    end
    for m in intentions.messages
        F.execute_message!(venue,ladders[m.asset],:a,0,3,4,m)
    end
    @test F.market_account(venue,:a).inventory[1]<0 && F.market_account(venue,:a).inventory[2]==0
    for book in ladders F.end_latency_step!(venue,book,0,4,4) end
    check_exchange(venue,ladders)
end
