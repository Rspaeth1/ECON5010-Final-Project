@testset "Inventory index preserves first-match interpolation" begin
    env=arb_test_environment(limits=(20,17))
    for (u,i) in ((9,5),(21,9))
        spec=F.ArbitrageurSpec(utilization_nodes=u,imbalance_nodes=i)
        mesh=F.arbitrageur_inventory_mesh(env,spec,(2,-1))
        index=F.ArbitrageurTriangleIndex(mesh)
        for x in -20:20,y in -17:17
            reference=F.arbitrageur_inventory_weights(mesh,(x,y))
            indexed=F.arbitrageur_inventory_weights(mesh,(x,y),index)
            @test isequal(indexed,reference)
        end
        @test_throws ArgumentError F.arbitrageur_inventory_weights(mesh,(21,0),index)
    end

    # The first triangle lies to the right of the bin boundary x=0, but
    # its tolerance band admits a point in the bin immediately to the left.
    n=10^12
    ticks=[(0,-n),(n,0),(0,n),(-n,0)]
    points=[(x/n,y/n) for (x,y) in ticks]
    triangles=[(1,2,3),(1,3,4)]
    mesh=F.ArbitrageurInventoryMesh(ticks,points,triangles,Dict(q=>i for (i,q) in enumerate(ticks)),(n,n),1.0)
    index=F.ArbitrageurTriangleIndex(mesh)
    reference=F.arbitrageur_inventory_weights(mesh,(-1,0))
    @test first(reference)==triangles[1]
    @test isequal(F.arbitrageur_inventory_weights(mesh,(-1,0),index),reference)
end

# Evaluate uncapped requests one at a time in the original hold/alpha and fill order.
function serial_execution_kernels(env,mesh,model,spec)
    rows=Vector{F.ArbitrageurExecutionKernel}[]
    for direction in (-1.0,0.0,1.0), q in mesh.ticks
        row=F.ArbitrageurExecutionKernel[]
        for alpha in Iterators.flatten(((nothing,),F.arbitrageur_action_alphas(env,q,direction,spec)))
            action=F.arbitrageur_action_distribution(env,q,direction,alpha)
            isnothing(action) && continue
            coefficients=Dict{Int,Float64}()
            for fill in action.fills
                fill.probability>0 || continue
                post=(q[1]+fill.ticks1,q[2]+fill.ticks2)
                indices,weights=F.arbitrageur_inventory_weights(mesh,post)
                for k in 1:3
                    weights[k]>0 || continue
                    i=indices[k]
                    term=log(fill.probability)+model.gamma*fill.cost+log(weights[k])
                    coefficients[i]=F.log_add_exp(get(coefficients,i,-Inf),term)
                end
            end
            ids=sort!(collect(keys(coefficients)))
            logs=[coefficients[i] for i in ids]
            any(x->x.indices==ids && isequal(x.log_weights,logs),row) && continue
            push!(row,F.ArbitrageurExecutionKernel(ids,logs))
        end
        push!(rows,row)
    end
    return rows
end

@testset "Execution kernels preserve candidate order and Bellman bits" begin
    ref=F.ArbitrageurReference(dynamic_fixture(),1)
    est=F.KLSpreadEstimator(ref)
    est.theta=(.001,.015)
    spec=F.ArbitrageurSpec(spread_nodes=9,momentum_nodes=3,utilization_nodes=9,
                           imbalance_nodes=5,action_nodes=17,value_tolerance=.002)
    model=F.ArbitrageurPredictiveModel(ref,est,spec,400.0)
    base=arb_test_environment(limits=(8,7))
    empty_book=arb_test_environment(limits=base.limits,depth=false)
    # One direction cannot open a pair. The other saturates each leg at a different size.
    bids=(empty_book.bids[1],base.bids[2])
    asks=(F.ArbitrageurLadder([base.marks[1]+.1],[1]),base.asks[2])
    uneven=F.ArbitrageurExecutionEnvironment(base.marks,base.limits,base.quantity_tick,
        base.hedge_ratio,base.maximum_exposure,bids,asks,base.demand,base.liquidity_before,base.taker_fee)
    for (env,current) in ((base,(0,0)),(uneven,(2,-1)),(empty_book,(-3,0)))
        ws=F.arbitrageur_workspace(env,model,spec,current,.01,.0001)
        expected=serial_execution_kernels(env,ws.grid.inventory,model,spec)
        @test length(ws.kernels)==length(expected)
        for (actual,row) in zip(ws.kernels,expected)
            @test length(actual)==length(row)
            for (a,b) in zip(actual,row)
                @test a.indices==b.indices
                @test reinterpret(UInt64,a.log_weights)==reinterpret(UInt64,b.log_weights)
            end
        end

        values=F.arbitrageur_initial_values(ws,nothing)
        randn!(Xoshiro(4725),values)
        next,post=similar(values),similar(values)
        reference,intermediate=similar(values),similar(values)
        F.arbitrageur_bellman!(next,post,values,ws)
        copyto!(ws.kernels,expected)
        F.arbitrageur_bellman_columns!(reference,intermediate,values,ws,axes(values,2))
        @test reinterpret(UInt64,next)==reinterpret(UInt64,reference)
        @test reinterpret(UInt64,post)==reinterpret(UInt64,intermediate)
    end
end

@testset "Depth-adaptive arbitrageur targets" begin
    equal=arb_test_environment(limits=(12,12),marks=(100.,100.))
    uneven=arb_test_environment(limits=(10,15),marks=(100.25,90.25))
    # Missing leg-1 bids, two-level asks, fractional tick and non-unit hedge.
    empty_bid=F.ArbitrageurLadder(Float64[],Int[])
    partial=F.ArbitrageurExecutionEnvironment(uneven.marks,uneven.limits,.25,1.25,
        10*.25*uneven.marks[1],(empty_bid,uneven.bids[2]),uneven.asks,
        uneven.demand,uneven.liquidity_before,uneven.taker_fee)
    spec=F.ArbitrageurSpec(action_nodes=32)

    # A dense scan resolves every distinct target interval in these small fixtures.
    for (env,q,z,reducing) in ((equal,(0,0),1.,false),(uneven,(0,0),-1.,false),
            (uneven,(4,-2),-1.,false),(partial,(0,0),1.,false),
            (partial,(0,0),-1.,false),(partial,(8,-10),-1.,true),
            (partial,(3,-2),0.,false))
        bids=map(l->sum(l.depths),env.bids)
        asks=map(l->sum(l.depths),env.asks)
        function request_key(alpha)
            target=F.arbitrageur_target(env,z,alpha)
            reducing && !F.arbitrageur_risk_reducing(env,q,target) && return nothing
            req=ntuple(i->clamp(target[i]-q[i],-bids[i],asks[i]),2)
            q==(0,0) && any(iszero,req) && return nothing
            return req==(0,0) ? nothing : req
        end
        expected=Set{NTuple{2,Int}}()
        for alpha in range(0.,1.;length=4097)
            key=request_key(alpha)
            isnothing(key) || push!(expected,key)
        end
        alphas=F.arbitrageur_action_alphas(env,q,z,spec;reducing_only=reducing)
        @test first(alphas)==0. && issorted(alphas) && last(alphas)<=1.
        @test length(alphas)<=spec.action_nodes
        keys=map(request_key,alphas)
        @test allunique(keys) && all(!isnothing,Iterators.drop(keys,1))
        @test Set(filter(!isnothing,keys))==expected
        if reducing
            # (7,-11) fails the repair rule, but (8,-11) is valid with the same visible request.
            @test isnothing(request_key(.795)) && request_key(.81)==(0,-1)
            @test (0,-1) in keys
        end
    end

    # At the default 200-tick limit a uniform 5% step consumes ten ticks.
    # The action grid must resolve the units inside the two-level book.
    book=arb_test_environment(limits=(200,200),marks=(100.,100.))
    defaults=F.ArbitrageurSpec()
    for (q,expected) in (((0,0),[(k,-k) for k in 0:5]),
                         ((80,-80),[(0,0);[(k,-k) for k in 76:85 if k!=80]]))
        alphas=F.arbitrageur_action_alphas(book,q,-1.,defaults)
        @test [F.arbitrageur_target(book,-1.,a) for a in alphas]==expected
    end

    # Exercise the budget without scanning every tick of a very deep ladder in the oracle.
    n=1_000_000
    ladder=F.ArbitrageurLadder([99.9,99.8],[1,n-1])
    offer=F.ArbitrageurLadder([100.1,100.2],[1,n-1])
    deep=F.ArbitrageurExecutionEnvironment(equal.marks,(n,n),1.,1.,100.0*n,
        (ladder,ladder),(offer,offer),equal.demand,equal.liquidity_before,equal.taker_fee)
    for budget in (2,21)
        small=F.ArbitrageurSpec(action_nodes=budget)
        alphas=F.arbitrageur_action_alphas(deep,(0,0),1.,small)
        @test 2<=length(alphas)<=budget && first(alphas)==0. && issorted(alphas)
        @test allunique(a->F.arbitrageur_target(deep,1.,a),alphas)
        @test alphas==F.arbitrageur_action_alphas(deep,(0,0),1.,small)
    end
end
