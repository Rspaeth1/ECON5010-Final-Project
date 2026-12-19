@testset "Parallel Bellman columns preserve serial arithmetic" begin
    env=arb_test_environment(limits=(8,8))
    ref=F.ArbitrageurReference(dynamic_fixture(),1)
    spec=F.ArbitrageurSpec(spread_nodes=9,momentum_nodes=3,utilization_nodes=9,
                            imbalance_nodes=5,action_nodes=9,value_tolerance=.002)
    @test isequal(F.FIVE_PRICE_LOG_WEIGHTS,map(log,F.FIVE_PRICE_WEIGHTS))
    for momentum in (0.0,.015)
        est=F.KLSpreadEstimator(ref)
        est.theta=(.001,momentum)
        model=F.ArbitrageurPredictiveModel(ref,est,spec,400.0)
        ws=F.arbitrageur_workspace(env,model,spec,(2,-1),.01,.0001)
        values=F.arbitrageur_initial_values(ws,nothing)
        randn!(Xoshiro(4725),values)
        before=copy(values)
        next,post=fill(NaN,size(values)),fill(NaN,size(values))
        expected,intermediate=similar(values),similar(values)
        F.arbitrageur_bellman_columns!(expected,intermediate,values,ws,axes(values,2))
        F.arbitrageur_bellman!(next,post,values,ws)
        @test all(isfinite,post) && all(isfinite,next)
        @test isequal(next,expected) && isequal(post,intermediate)
        @test isequal(values,before)
    end
end

@testset "Dealer probability cache respects inputs and tick boundaries" begin
    d=F.Dealer(dynamic_fixture(),1)
    p=d.problem
    cache=d.fill_cache
    m=exp(d.belief.log_price)
    base=(1,m-0.01,m,0.0,0,p.horizon,d.belief.variance)
    for j in 0:length(base)
        key=j==0 ? base : Base.setindex(base,j==1 ? -1 : j in (5,6) ? base[j]+1 : nextfloat(base[j]),j)
        side,price,mid,dev,ahead,horizon,posterior_variance=key
        expected=F.dealer_cumulative_fill_probability(p,side,price,mid,dev,ahead;horizon,posterior_variance)
        for _ in 1:2
            actual=F.dealer_cumulative_fill_probability(p,side,price,mid,dev,ahead;horizon,posterior_variance,fill_cache=cache)
            @test isequal(expected,actual)
        end
        @test length(cache.values)==j+1
    end
    d.belief.time+=1
    quote1=F.dealer_root_quotes(d,0)
    @test cache.time==d.belief.time
    @test !haskey(cache.values,Base.setindex(base,p.horizon+1,6))
    n=length(cache.values)
    quote2=F.dealer_root_quotes(d,0)
    @test n>0 && length(cache.values)==n
    @test isequal(quote1,quote2)
end
