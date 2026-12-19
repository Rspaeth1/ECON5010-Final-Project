# A sparse execution row integrates every discrete partial fill onto the full two-inventory mesh.
struct ArbitrageurExecutionKernel
    indices::Vector{Int}
    log_weights::Vector{Float64}
end
struct ArbitrageurPredictiveTransition
    indices::NTuple{4,Int}
    weights::NTuple{4,Float64}
    znext::Float64
    etanext::Float64
end
struct ArbitrageurWorkspace
    grid::ArbitrageurGrid
    model::ArbitrageurPredictiveModel
    environment::ArbitrageurExecutionEnvironment
    transitions::Matrix{ArbitrageurPredictiveTransition}
    kernels::Vector{Vector{ArbitrageurExecutionKernel}}
    holdings::Matrix{Float64}
    residual_log_mgf::Vector{Float64}
    predictive_signs::Vector{Int}
    boundary_hits::Int
    boundary_overshoot::Float64
end
struct ArbitrageurValueSolution
    workspace::ArbitrageurWorkspace
    values::Matrix{Float64}
    converged::Bool
    residual::Float64
    iterations::Int
    warm_started::Bool
    solver_seconds::Float64
    allocated_bytes::Int
end

# Preserve the original signature comparison, including signed zeros.
function same_execution_kernel(kernel::ArbitrageurExecutionKernel,ids::Vector{Int},coefficients::Vector{Float64})
    kernel.indices==ids || return false
    for i in eachindex(ids)
        isequal(kernel.log_weights[i],coefficients[ids[i]]) || return false
    end
    return true
end

# Only identical execution rows can be collapsed. Keep the first in action order.
function arbitrageur_execution_kernels(environment::ArbitrageurExecutionEnvironment,mesh::ArbitrageurInventoryMesh,
                                      model::ArbitrageurPredictiveModel,spec::ArbitrageurSpec)
    rows=Vector{ArbitrageurExecutionKernel}[]
    leg_cache=Dict{Tuple{Int,Int},Vector{ArbitrageurLegFill}}()
    projection_cache=Dict{NTuple{2,Int},Tuple{NTuple{3,Int},NTuple{3,Float64}}}()
    index=ArbitrageurTriangleIndex(mesh)
    actions=ArbitrageurActionGrid(environment)
    # Reuse scratch storage across actions, copying only the retained rows.
    coeff=fill(-Inf,length(mesh.ticks))
    touched=Int[]
    used=falses(length(mesh.ticks))
    for direction in (-1.0,0.0,1.0),q in mesh.ticks
        alphas=arbitrageur_action_alphas(actions,q,direction,spec)
        kernels=ArbitrageurExecutionKernel[]
        for ai in 0:length(alphas)
            target=ai==0 ? q : arbitrageur_target(environment,direction,alphas[ai])
            request=(target[1]-q[1],target[2]-q[2])
            # Capping here only reuses equivalent modeled fill distributions.
            effective=ntuple(i->clamp(request[i],-actions.sells[i],actions.buys[i]),2)
            first=get!(leg_cache,(1,effective[1])) do
                arbitrageur_leg_fill_distribution(environment,1,effective[1])
            end
            second=get!(leg_cache,(2,effective[2])) do
                arbitrageur_leg_fill_distribution(environment,2,effective[2])
            end
            if q==(0,0) && target!=(0,0)
                all(request[i]!=0 && any(f->f.ticks!=0,i==1 ? first : second) for i in 1:2) || continue
            end
            empty!(touched)
            for a in first,b in second
                probability=a.probability*b.probability
                probability>0 || continue
                post=(q[1]+a.ticks,q[2]+b.ticks)
                indices,weights=get!(projection_cache,post) do
                    arbitrageur_inventory_weights(mesh,post,index)
                end
                for k in 1:3
                    weights[k]>0 || continue
                    term=log(probability)+model.gamma*(a.cost+b.cost)+log(weights[k])
                    id=indices[k]
                    if !used[id]
                        push!(touched,id)
                        used[id]=true
                    end
                    coeff[id]=log_add_exp(coeff[id],term)
                end
            end
            sort!(touched)
            if !any(kernel->same_execution_kernel(kernel,touched,coeff),kernels)
                push!(kernels,ArbitrageurExecutionKernel(copy(touched),[coeff[i] for i in touched]))
            end
            for id in touched
                coeff[id]=-Inf
                used[id]=false
            end
        end
        isempty(kernels) && error("no-trade kernel missing")
        push!(rows,kernels)
    end
    return rows
end

# Five price transitions replace 25 without discarding independent residual-hedge risk.
function arbitrageur_workspace(environment::ArbitrageurExecutionEnvironment,model::ArbitrageurPredictiveModel,
                               spec::ArbitrageurSpec,current::NTuple{2,Int},z::Float64,eta::Float64;
                               domain_multiplier::Float64=1.0)
    grid=arbitrageur_grid(environment,model,spec,current,z,eta;domain_multiplier)
    nodes,weights=FIVE_PRICE_NODES,FIVE_PRICE_WEIGHTS;nq=length(grid.inventory.ticks);np=length(grid.z)*length(grid.eta)
    transitions=Matrix{ArbitrageurPredictiveTransition}(undef,5,np)
    holdings=zeros(nq,2);mgf=zeros(nq);signs=zeros(Int,np);hits=0;overshoot=0.0
    for (i,q) in enumerate(grid.inventory.ticks)
        b=environment.marks[1]*q[1]*environment.quantity_tick
        u=environment.marks[2]*q[2]*environment.quantity_tick+model.hedge_ratio*b
        holdings[i,1]=b;holdings[i,2]=u;mgf[i]=arbitrageur_log_mgf(-model.gamma*u*model.sigma_perp)
    end
    for (ei,e) in enumerate(grid.eta),(zi,x) in enumerate(grid.z)
        p=zi+(ei-1)*length(grid.z);signs[p]=Int(sign(x))
        for j in 1:5
            next=(model.phi0+model.theta1)*x+e+model.sigma*nodes[j]
            next_eta=model.theta2*(next-x)
            indices,weights,outside=arbitrageur_predictive_weights(grid,next,next_eta)
            hits+=outside>0;overshoot=max(overshoot,outside)
            transitions[j,p]=ArbitrageurPredictiveTransition(indices,weights,next,next_eta)
        end
    end
    kernels=arbitrageur_execution_kernels(environment,grid.inventory,model,spec)
    return ArbitrageurWorkspace(grid,model,environment,transitions,kernels,holdings,mgf,signs,hits,overshoot)
end

# These five quadrature probabilities are fixed across states, sweeps and ticks.
const FIVE_PRICE_LOG_WEIGHTS = map(log, FIVE_PRICE_WEIGHTS)

# The execution interpolation is a positive projection of the post-decision B function.
# It is a numerical inventory discretization, not an assumption that both orders fill or that hedges are exact.
function arbitrageur_bellman_columns!(next::Matrix{Float64},post::Matrix{Float64},values::Matrix{Float64},workspace::ArbitrageurWorkspace,columns)
    model=workspace.model;grid=workspace.grid;nq=size(values,1)
    log_weights=FIVE_PRICE_LOG_WEIGHTS
    @inbounds for p in columns
        z=grid.z[(p-1)%length(grid.z)+1]
        m2=model.mu2+model.correction2*model.decay_integral*z
        for q in 1:nq
            total=-Inf;b=workspace.holdings[q,1];u=workspace.holdings[q,2]
            for j in 1:5
                transition=workspace.transitions[j,p]
                continuation=0.0
                for k in 1:4
                    continuation+=transition.weights[k]*values[q,transition.indices[k]]
                end
                holding=b*(transition.znext-z)+u*(m2+model.covariance_ratio*(transition.znext-model.phi0*z))
                total=log_add_exp(total,log_weights[j]-model.gamma*(holding+model.beta*continuation))
            end
            post[q,p]=workspace.residual_log_mgf[q]+total
        end
        offset=(workspace.predictive_signs[p]+1)*nq
        for q in 1:nq
            best=Inf
            for kernel in workspace.kernels[offset+q]
                loss=-Inf
                for k in eachindex(kernel.indices)
                    loss=log_add_exp(loss,kernel.log_weights[k]+post[kernel.indices[k],p])
                end
                best=min(best,loss)
            end
            next[q,p]=-best/model.gamma
        end
    end
    return nothing
end

# Read the prior iterate throughout the sweep. Each column owns its post and next
# entries. Join all workers before the caller measures the residual or swaps arrays.
function arbitrageur_bellman!(next::Matrix{Float64},post::Matrix{Float64},values::Matrix{Float64},workspace::ArbitrageurWorkspace)
    np=size(values,2)
    workers=min(np,Threads.nthreads(:default))
    if workers==1
        return arbitrageur_bellman_columns!(next,post,values,workspace,axes(values,2))
    end
    Threads.@threads :dynamic for k in 1:workers
        first_col=fld((k-1)*np,workers)+1
        last_col=fld(k*np,workers)
        arbitrageur_bellman_columns!(next,post,values,workspace,first_col:last_col)
    end
    return nothing
end

# Interpolation uses both physical inventories and signed predictive coordinates, with explicit edge extension.
function arbitrageur_value(solution::ArbitrageurValueSolution,z::Float64,eta::Float64,q::NTuple{2,Float64})
    grid=solution.workspace.grid
    pi,pw,_=arbitrageur_predictive_weights(grid,z,eta)
    qi,qw=arbitrageur_inventory_weights(grid.inventory,q)
    value=0.0
    for i in 1:3,j in 1:4
        value+=qw[i]*pw[j]*solution.values[qi[i],pi[j]]
    end
    return value
end

# Warm starts map eta through the underlying v and map inventory through physical units.
function arbitrageur_initial_values(workspace::ArbitrageurWorkspace,previous::Union{Nothing,ArbitrageurValueSolution})
    grid=workspace.grid;values=zeros(length(grid.inventory.ticks),length(grid.z)*length(grid.eta))
    isnothing(previous) && return values
    old_model=previous.workspace.model;old_mesh=previous.workspace.grid.inventory
    for (ei,eta) in enumerate(grid.eta),(zi,z) in enumerate(grid.z),(qi,q) in enumerate(grid.inventory.ticks)
        old_eta=workspace.model.theta2==0 ? 0.0 : old_model.theta2/workspace.model.theta2*eta
        physical=(q[1]*grid.inventory.quantity_tick/old_mesh.quantity_tick,q[2]*grid.inventory.quantity_tick/old_mesh.quantity_tick)
        values[qi,zi+(ei-1)*length(grid.z)]=arbitrageur_value(previous,z,old_eta,physical)
    end
    return values
end

# The returned iterate has its own measured residual. A capped solve is explicitly nonconverged.
function solve_arbitrageur(workspace::ArbitrageurWorkspace,spec::ArbitrageurSpec;
                           previous::Union{Nothing,ArbitrageurValueSolution}=nothing)
    started=time_ns();allocated_before=Base.gc_bytes();values=arbitrageur_initial_values(workspace,previous)
    next=similar(values);post=similar(values);threshold=(1-workspace.model.beta)*spec.value_tolerance
    residual=Inf;iterations=0;converged=false
    for iteration in 1:spec.max_iterations
            arbitrageur_bellman!(next,post,values,workspace)
            residual=0.0
            @inbounds for i in eachindex(values)
                residual=max(residual,abs(next[i]-values[i]))
            end
            isfinite(residual) || error("nonfinite arbitrageur Bellman residual")
            iterations=iteration
            if residual<=threshold
                converged=true;break
            end
            values,next=next,values
    end
    if !converged
            arbitrageur_bellman!(next,post,values,workspace)
            residual=0.0
            @inbounds for i in eachindex(values)
                residual=max(residual,abs(next[i]-values[i]))
            end
            converged=residual<=threshold
    end
    allocation=Int(Base.gc_bytes()-allocated_before)
    return ArbitrageurValueSolution(workspace,values,converged,residual,iterations,!isnothing(previous),(time_ns()-started)/1e9,allocation)
end

# The mathematical five-by-five check is independent of the optimized post-decision operator.
function arbitrageur_linear_log_post(model::ArbitrageurPredictiveModel,z::Float64,eta::Float64,b::Float64,u::Float64,continuation;
                                    factorized::Bool=true)
    nodes,weights=FIVE_PRICE_NODES,FIVE_PRICE_WEIGHTS;total=-Inf
    for j in 1:5
        next=(model.phi0+model.theta1)*z+eta+model.sigma*nodes[j];next_eta=model.theta2*(next-z)
        mean=model.mu2+model.correction2*model.decay_integral*z+model.covariance_ratio*(next-model.phi0*z)
        common=b*(next-z)+u*mean+model.beta*continuation(next,next_eta)
        if factorized
            total=log_add_exp(total,log(weights[j])-model.gamma*common)
        else
            for k in 1:5
                total=log_add_exp(total,log(weights[j])+log(weights[k])-model.gamma*(common+u*model.sigma_perp*nodes[k]))
            end
        end
    end
    return factorized ? total+arbitrageur_log_mgf(-model.gamma*u*model.sigma_perp) : total
end

# Actual-root P&L keeps both exponentiated returns and all 25 price scenarios, plus each exact modeled fill cost.
function arbitrageur_root_value(solution::ArbitrageurValueSolution,q::NTuple{2,Int},z::Float64,eta::Float64,fills)
    model=solution.workspace.model;environment=solution.workspace.environment
    nodes,weights=FIVE_PRICE_NODES,FIVE_PRICE_WEIGHTS;total=-Inf
    for fill in fills
        b=environment.marks[1]*(q[1]+fill.ticks1)*environment.quantity_tick
        second=environment.marks[2]*(q[2]+fill.ticks2)*environment.quantity_tick
        post=(Float64(q[1]+fill.ticks1),Float64(q[2]+fill.ticks2))
        for j in 1:5,k in 1:5
            next=(model.phi0+model.theta1)*z+eta+model.sigma*nodes[j];next_eta=model.theta2*(next-z)
            R2=model.mu2+model.correction2*model.decay_integral*z+
                model.covariance_ratio*(next-model.phi0*z)+model.sigma_perp*nodes[k]
            R1=next-z+model.hedge_ratio*R2
            gain=b*expm1(R1)+second*expm1(R2)-fill.cost
            future=arbitrageur_value(solution,next,next_eta,post)
            total=log_add_exp(total,log(fill.probability)+log(weights[j])+log(weights[k])-model.gamma*(gain+model.beta*future))
        end
    end
    return -total/model.gamma
end
