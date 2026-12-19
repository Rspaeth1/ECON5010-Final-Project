# One agent trades one selected pair. Its caches contain subjective models/public snapshots only.
mutable struct Arbitrageur <: TradingAgent
    id::Symbol
    limit::Float64
    hedge_ratios::Tuple{Vararg{Float64}}
    spec::ArbitrageurSpec
    assets::NTuple{2,Int}
    reference::Union{Nothing,ArbitrageurReference}
    estimator::Union{Nothing,KLSpreadEstimator}
    observations::ArbitrageurObservationState
    demand::LiquidityDemandStatistics
    liquidity_before::NTuple{2,Float64}
    capital::Float64
    initial_marks::NTuple{2,Float64}
    previous_solution::Union{Nothing,ArbitrageurValueSolution}
    last_diagnostic::NamedTuple
    nonconvergence_events::Int
end
function Arbitrageur(config::RunConfig)
    spec=config.arbitrageur;assets=(2spec.pair_index-1,2spec.pair_index)
    reference=spec.enabled ? ArbitrageurReference(config,spec.pair_index) : nothing
    estimator=isnothing(reference) ? nothing : KLSpreadEstimator(reference)
    before=spec.enabled ? ntuple(i->arbitrageur_liquidity_before(config,assets[i]),2) : (0.0,0.0)
    return Arbitrageur(:arbitrageur,config.flow.arbitrageur_limit,Tuple(pair.hedge_ratio for pair in config.pairs),
        spec,assets,reference,estimator,ArbitrageurObservationState(),liquidity_demand_statistics(config),before,
        0.0,(NaN,NaN),nothing,NamedTuple(),0)
end
agent_group(::Arbitrageur)=:arbitrageur
agent_limit(agent::Arbitrageur)=agent.limit
policy_label(agent::Arbitrageur)=agent.spec.enabled ? "Arbitrageur (KL-adaptive continuing entropic DP)" : "Arbitrageur (inactive)"

# No usable state means hold actual inventory and cancel outstanding intentions, not fabricate a signal.
function arbitrageur_hold_plan(agent::Arbitrageur,context::AgentContext)
    messages=ExchangeMessage[]
    for asset in agent.assets
        append!(messages,reconcile_sides(context,asset,0,0,nothing,nothing,TICK()))
    end
    return materialize_plan(agent.id,messages)
end

# Missing rows retain the same diagnostic schema; the numerical fields explicitly say N/A.
function arbitrageur_diagnostic(agent::Arbitrageur,context::AgentContext;skipped::Bool,reason::Symbol,
                                solution=nothing,selected=nothing,root_value::Float64=NaN,setup_seconds::Float64=0.0,
                                reducing_only::Bool=false,valuation_time::Int=-1,environment=nothing)
    estimator=agent.estimator;state=agent.observations
    q=ntuple(i->context.own.inventory[agent.assets[i]]*context.own.quantity_tick,2)
    target=isnothing(selected) ? q : ntuple(i->selected.target[i]*context.own.quantity_tick,2)
    expected=isnothing(selected) ? (0.0,0.0) :
        (sum(f.probability*f.ticks1 for f in selected.fills)*context.own.quantity_tick,
         sum(f.probability*f.ticks2 for f in selected.fills)*context.own.quantity_tick)
    grid=isnothing(solution) ? nothing : solution.workspace.grid
    marks=isnothing(environment) ? state.marks : environment.marks
    h=isnothing(agent.reference) ? agent.hedge_ratios[agent.spec.pair_index] : agent.reference.hedge_ratio
    b=isfinite(marks[1]) ? marks[1]*q[1] : NaN
    u=all(isfinite,marks) ? marks[2]*q[2]+h*b : NaN
    A=isnothing(environment) ? NaN : environment.maximum_exposure
    alpha1=b/A;alpha2=isfinite(A) ? -marks[2]*q[2]/(h*A) : NaN
    return (time=context.time,agent=agent.id,asset_1=agent.assets[1],asset_2=agent.assets[2],
        public_spread=state.current_z,spread_movement=state.current_v,current_observation_valid=state.valid,
        valuation_time=valuation_time,reducing_only=reducing_only,
        valuation_mark_1=marks[1],valuation_mark_2=marks[2],
        theta_1=isnothing(estimator) ? NaN : estimator.theta[1],theta_2=isnothing(estimator) ? NaN : estimator.theta[2],
        innovation_variance=isnothing(estimator) ? NaN : estimator.variance,effective_observations=isnothing(estimator) ? 0.0 : estimator.n,
        estimator_updates=isnothing(estimator) ? 0 : estimator.updates,stability_active=isnothing(estimator) ? false : estimator.constraint_active,
        stability_activations=isnothing(estimator) ? 0 : estimator.constrained_updates,risk_capital=agent.capital,
        discount_factor=isnothing(solution) ? NaN : solution.workspace.model.beta,
        inventory_1=q[1],inventory_2=q[2],target_1=target[1],target_2=target[2],
        expected_change_1=expected[1],expected_change_2=expected[2],
        selected_alpha=isnothing(selected) || isnothing(selected.alpha) ? NaN : selected.alpha,
        no_trade=isnothing(selected) || isnothing(selected.alpha),average_utilization=(alpha1+alpha2)/2,residual_imbalance=alpha1-alpha2,
        monetary_spread_exposure=b,monetary_residual_exposure=u,
        expected_execution_cost=isnothing(selected) ? 0.0 : sum(f.probability*f.cost for f in selected.fills),
        root_certainty_equivalent=root_value,skipped=skipped,skip_reason=reason,
        converged=isnothing(solution) ? false : solution.converged,bellman_residual=isnothing(solution) ? NaN : solution.residual,
        fixed_point_error_bound=isnothing(solution) ? NaN : solution.residual/(1-solution.workspace.model.beta),
        iterations=isnothing(solution) ? 0 : solution.iterations,warm_started=isnothing(solution) ? false : solution.warm_started,
        spread_nodes=isnothing(grid) ? 0 : length(grid.z),momentum_nodes=isnothing(grid) ? 0 : length(grid.eta),
        inventory_nodes=isnothing(grid) ? 0 : length(grid.inventory.ticks),
        total_states=isnothing(solution) ? 0 : length(solution.values),boundary_hits=isnothing(solution) ? 0 : solution.workspace.boundary_hits,
        boundary_overshoot=isnothing(solution) ? 0.0 : solution.workspace.boundary_overshoot,
        setup_seconds=setup_seconds,solver_seconds=isnothing(solution) ? 0.0 : solution.solver_seconds,
        allocated_bytes=isnothing(solution) ? 0 : solution.allocated_bytes)
end

# Every choice uses the common cutoff. No later fill, rank, customer signal or specialist plan enters this solve.
function agent_plan(agent::Arbitrageur,context::AgentContext)
    agent.spec.enabled || return OrderPlan(agent.id)
    reference=agent.reference::ArbitrageurReference;estimator=agent.estimator::KLSpreadEstimator
    mids=ntuple(i->valid_midpoint(best_bid_ask(observed_book(context,agent.assets[i]))),2)
    update_arbitrageur_observations!(agent.observations,estimator,reference,agent.spec,mids,context.time)
    state=agent.observations
    if agent.capital==0 && state.valid
        agent.initial_marks=mids
        effective_limit=something(context.own.limit,tick_count(agent.limit,context.own.quantity_tick))*context.own.quantity_tick
        agent.capital=agent.spec.capital_coefficient*effective_limit*sum(mids)
    end
    current_ready=state.valid && (estimator.theta[2]==0 || isfinite(state.current_v))
    reducing_only=!current_ready
    z=current_ready ? state.current_z : state.complete_z
    v=current_ready ? state.current_v : state.complete_v
    marks=state.marks
    if !all(x->isfinite(x)&&x>0,marks) || !isfinite(z) || agent.capital==0 || estimator.theta[2]!=0 && !isfinite(v)
        agent.last_diagnostic=arbitrageur_diagnostic(agent,context;skipped=true,reason=:missing_predictive_state)
        return arbitrageur_hold_plan(agent,context)
    end
    eta=estimator.theta[2]==0 ? 0.0 : estimator.theta[2]*v
    q=ntuple(i->context.own.inventory[agent.assets[i]],2)
    limit=something(context.own.limit,tick_count(agent.limit,context.own.quantity_tick))
    setup_started=time_ns()
    environment=frozen_arbitrageur_environment(context,agent.assets,marks,(limit,limit),reference.hedge_ratio,agent.demand,agent.liquidity_before)
    target_z=state.valid ? state.current_z : z
    actions=NamedTuple[]
    alphas=arbitrageur_action_alphas(environment,q,target_z,agent.spec;reducing_only)
    for alpha in Iterators.flatten(((nothing,),alphas))
        outcome=arbitrageur_action_distribution(environment,q,target_z,alpha;reducing_only)
        isnothing(outcome) || push!(actions,merge(outcome,(alpha=alpha,)))
    end
    any_exec=any(any(f->f.ticks1!=0 || f.ticks2!=0,action.fills) for action in actions)
    valuation_time=current_ready ? context.time : state.complete_time
    if !any_exec
        agent.last_diagnostic=arbitrageur_diagnostic(agent,context;skipped=true,reason=:zero_executable_actions,
            reducing_only,valuation_time,environment)
        return arbitrageur_hold_plan(agent,context)
    end
    model=ArbitrageurPredictiveModel(reference,estimator,agent.spec,agent.capital)
    workspace=arbitrageur_workspace(environment,model,agent.spec,q,z,eta)
    setup_seconds=(time_ns()-setup_started)/1e9
    solution=solve_arbitrageur(workspace,agent.spec;previous=agent.previous_solution)
    if solution.converged
        agent.previous_solution=solution
    else
        agent.nonconvergence_events+=1
        if agent.nonconvergence_events==1 || agent.nonconvergence_events%100==0
            @warn "Arbitrageur Bellman iteration cap reached; current iterate used with explicit nonconvergence diagnostics" time=context.time residual=solution.residual error_bound=solution.residual/(1-model.beta)
        end
    end
    best=-Inf;selected=first(actions)
    for action in actions
        value=arbitrageur_root_value(solution,q,z,eta,action.fills)
        if value>best
            best=value;selected=action
        end
    end
    agent.last_diagnostic=arbitrageur_diagnostic(agent,context;skipped=false,reason=:none,solution,selected,
        root_value=best,setup_seconds,reducing_only,valuation_time,environment)
    return arbitrageur_order_plan(agent.id,context,agent.assets,environment,selected.target,isnothing(selected.alpha))
end
