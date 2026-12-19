# A frozen synthetic public book tests numerical controls without altering the fundamental DGP.
using TOML
include(joinpath(@__DIR__,"../src/main/FinalProject.jl"))
using .FinalProject
const F=FinalProject
function check_arbitrageur_numerics()
    config_file=isempty(ARGS) ? joinpath(@__DIR__,"../configs/baseline.toml") : ARGS[1]
    c=load_config(config_file);ref=F.ArbitrageurReference(c,1)
    estimator=F.KLSpreadEstimator(ref);estimator.theta=(.001,.015)
    marks=(100.0,105.0);L=200;law=F.liquidity_demand_statistics(c)
    bids=ntuple(i->F.ArbitrageurLadder([marks[i]-.01],[10]),2)
    asks=ntuple(i->F.ArbitrageurLadder([marks[i]+.01],[10]),2)
    env=F.ArbitrageurExecutionEnvironment(marks,(L,L),1.,1.,20000.,bids,asks,law,(.5,.5),.001)
    q=(20,-19);z=.01;eta=.0001;rows=NamedTuple[]
    # Include today's configuration alongside the original fixed comparison grids.
    for (label,spec,width) in ((:configured,c.arbitrageur,1.),(:default,F.ArbitrageurSpec(),1.),(:domain,F.ArbitrageurSpec(),1.5),
        (:spread,F.ArbitrageurSpec(spread_nodes=33),1.),(:momentum,F.ArbitrageurSpec(momentum_nodes=9),1.),
        (:inventory,F.ArbitrageurSpec(utilization_nodes=33,imbalance_nodes=13),1.),(:actions,F.ArbitrageurSpec(action_nodes=41),1.))
        model=F.ArbitrageurPredictiveModel(ref,estimator,spec,4100.)
        setup=@timed F.arbitrageur_workspace(env,model,spec,q,z,eta;domain_multiplier=width)
        measurement=@timed F.solve_arbitrageur(setup.value,spec);sol=measurement.value
        sol.converged||error("numerical comparison failed to converge")
        actions=[(alpha=a,outcome=F.arbitrageur_action_distribution(env,q,z,a)) for a in Iterators.flatten(((nothing,),F.arbitrageur_action_alphas(env,q,z,spec)))]
        objective_values=[isnothing(a.outcome) ? -Inf : F.arbitrageur_root_value(sol,q,z,eta,a.outcome.fills) for a in actions]
        k=argmax(objective_values)
        row=(case=label,root=objective_values[k],alpha=isnothing(actions[k].alpha) ? NaN : actions[k].alpha,
            total_states=length(sol.values),inventory_nodes=length(sol.workspace.grid.inventory.ticks),
            iterations=sol.iterations,residual=sol.residual,error_bound=sol.residual/(1-model.beta),
            boundary_hits=sol.workspace.boundary_hits,boundary_overshoot=sol.workspace.boundary_overshoot,
            setup_seconds=setup.time,solver_seconds=measurement.time,setup_bytes=setup.bytes,solver_bytes=measurement.bytes)
        push!(rows,row);println(row);flush(stdout)
    end
    out=mkpath(joinpath(@__DIR__,"../outputs/cara_kl_verification/data"))
    open(joinpath(out,"default_grid_sensitivity.csv"),"w") do io
        println(io,join(keys(first(rows)),','))
        for row in rows println(io,join(values(row),',')) end
    end
    return rows
end
check_arbitrageur_numerics()
