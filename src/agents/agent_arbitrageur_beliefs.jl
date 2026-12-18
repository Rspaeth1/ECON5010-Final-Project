# Structural reference information is analytical and static; no latent path or dealer belief is retained.
struct ArbitrageurReference
    moments::StructuralPairMoments
    center::Float64
    hedge_ratio::Float64
    phi::Float64
    stationary_variance::Float64
    innovation_variance::Float64
    state_covariance::Matrix{Float64}
    asset2_variance::Float64
    spread_asset2_covariance::Float64
    residual_variance::Float64
    stability_margin::Float64
end
function ArbitrageurReference(config::RunConfig,pair_index::Int)
    pair=config.pairs[pair_index];moments=structural_pair_moments(config,pair)
    phi=moments.phi;stationary=moments.gap_variance/(2moments.kappa)
    variance=stationary*(-expm1(-2moments.kappa))
    variance>0 && isfinite(variance) || throw(ArgumentError("KL Gaussian reference requires positive structural spread innovation variance"))
    a=moments.integrated_decay;k2=pair.correction_2
    # Integral exp(-k*u)*a(u) du = a(Delta)^2/2.
    covariance=moments.asset_gap_covariances[2]*a+0.5k2*moments.gap_variance*a^2
    sigma2=moments.process_variances[2]
    residual=sigma2-covariance^2/variance
    tolerance=64eps(max(sigma2,covariance^2/variance,floatmin(Float64)))
    residual>= -tolerance || throw(ArgumentError("structural spread/asset return covariance is not positive semidefinite"))
    R0=stationary.*[1.0 1-phi;1-phi 2(1-phi)]
    isposdef(Symmetric(R0)) || throw(ArgumentError("singular structural KL state covariance"))
    margin=min(1e-8,(1-phi)/4,(1+phi)/4)
    margin>0 || throw(ArgumentError("structural mean reversion is not representable inside the stability region"))
    return ArbitrageurReference(moments,moments.target+moments.equilibrium_gap,pair.hedge_ratio,phi,
        stationary,variance,R0,sigma2,covariance,max(0.0,residual),margin)
end

# Only observed sufficient statistics accumulate. The persistent KL reference is never forgotten.
mutable struct KLSpreadEstimator
    A::Matrix{Float64}
    b::Vector{Float64}
    c::Float64
    n::Float64
    theta::NTuple{2,Float64}
    variance::Float64
    updates::Int
    constrained_updates::Int
    constraint_active::Bool
end
KLSpreadEstimator(reference::ArbitrageurReference)=KLSpreadEstimator(zeros(2,2),zeros(2),0.0,0.0,(0.0,0.0),reference.innovation_variance,0,0,false)

# These four half-planes enforce the joint AR(2) conditions while retaining the structural theta=0.
function arbitrageur_stability_region(reference::ArbitrageurReference)
    d=reference.stability_margin;phi=reference.phi
    return [0.0 1.0;0.0 -1.0;1.0 0.0;-1.0 -2.0],[1-d,1-d,1-d-phi,1-d+phi]
end
function arbitrageur_stable(theta,reference::ArbitrageurReference)
    region,bounds=arbitrageur_stability_region(reference)
    return all(region*collect(theta).<=bounds.+8eps(Float64))
end

# In two dimensions, the interior, four face minima and feasible vertices exhaust the convex QP optimum.
function constrained_predictive_coefficients(K::Matrix{Float64},b::Vector{Float64},reference::ArbitrageurReference)
    factor=cholesky(Symmetric(K));unconstrained=factor\b
    arbitrageur_stable(unconstrained,reference) && return (Tuple(unconstrained),false)
    region,bounds=arbitrageur_stability_region(reference)
    candidates=Vector{Vector{Float64}}([[0.0,0.0]])
    for i in axes(region,1)
        normal=vec(region[i,:]);direction=factor\normal
        candidate=unconstrained-direction*((dot(normal,unconstrained)-bounds[i])/dot(normal,direction))
        arbitrageur_stable(candidate,reference) && push!(candidates,candidate)
    end
    for i in 1:3,j in i+1:4
        matrix=region[[i,j],:]
        abs(det(matrix))>eps() || continue
        candidate=matrix\bounds[[i,j]]
        arbitrageur_stable(candidate,reference) && push!(candidates,candidate)
    end
    distance(candidate)=dot(candidate-unconstrained,K*(candidate-unconstrained))
    best=candidates[argmin(distance.(candidates))]
    return Tuple(best),true
end

# The variance is recomputed with the constrained coefficients, including the KL variance term.
function update_kl_estimator!(state::KLSpreadEstimator,reference::ArbitrageurReference,spec::ArbitrageurSpec,
                              previous_z::Float64,previous_v::Float64,current_z::Float64)
    X=[previous_z,previous_v];Y=current_z-reference.phi*previous_z
    all(isfinite,(X...,Y)) || throw(ArgumentError("invalid causal spread regression observation"))
    state.A .*=spec.forgetting_factor;state.A .+=X*X'
    state.b .*=spec.forgetting_factor;state.b .+=X.*Y
    state.c=spec.forgetting_factor*state.c+Y^2;state.n=spec.forgetting_factor*state.n+1
    K=state.A+spec.reference_weight*reference.state_covariance
    theta,active=constrained_predictive_coefficients(K,state.b,reference)
    t=collect(theta)
    numerator=state.c-2dot(t,state.b)+dot(t,state.A*t)+
        spec.reference_weight*(reference.innovation_variance+dot(t,reference.state_covariance*t))
    tolerance=128eps(max(state.c,abs(dot(t,state.b)),floatmin(Float64)))
    numerator>= -tolerance || throw(ArgumentError("negative penalized predictive variance"))
    variance=max(0.0,numerator)/(state.n+spec.reference_weight)
    variance>0 && isfinite(variance) || throw(ArgumentError("nonpositive learned predictive innovation variance"))
    state.theta=theta;state.variance=variance;state.updates+=1;state.constraint_active=active
    state.constrained_updates+=active
    return nothing
end

# Separate stale valuation marks from the consecutive observations required by the estimator.
mutable struct ArbitrageurObservationState
    seen_time::Int
    last_time::Int
    last_z::Float64
    last_v::Float64
    marks::NTuple{2,Float64}
    complete_z::Float64
    complete_v::Float64
    complete_time::Int
    current_z::Float64
    current_v::Float64
    valid::Bool
end
ArbitrageurObservationState()=ArbitrageurObservationState(-1,-2,NaN,NaN,(NaN,NaN),NaN,NaN,-1,NaN,NaN,false)
function update_arbitrageur_observations!(state::ArbitrageurObservationState,estimator::KLSpreadEstimator,
                                         reference::ArbitrageurReference,spec::ArbitrageurSpec,midpoints::NTuple{2,Float64},time::Int)
    time==state.seen_time && return nothing
    time>state.seen_time || throw(ArgumentError("arbitrageur observations cannot move backward"))
    state.seen_time=time
    state.marks=ntuple(i->isfinite(midpoints[i]) && midpoints[i]>0 ? midpoints[i] : state.marks[i],2)
    state.valid=all(x->isfinite(x)&&x>0,midpoints)
    state.current_z=NaN;state.current_v=NaN
    state.valid || return nothing
    z=log(midpoints[1])-reference.hedge_ratio*log(midpoints[2])-reference.center
    consecutive=time==state.last_time+1
    v=consecutive ? z-state.last_z : NaN
    consecutive && isfinite(state.last_v) && update_kl_estimator!(estimator,reference,spec,state.last_z,state.last_v,z)
    state.current_z=z;state.current_v=v
    if isfinite(v) || estimator.theta[2]==0
        state.complete_z=z;state.complete_v=v;state.complete_time=time
    end
    state.last_z=z;state.last_v=v;state.last_time=time
    return nothing
end

# Estimates are frozen in this immutable snapshot throughout one continuing Bellman solve.
struct ArbitrageurPredictiveModel
    phi0::Float64
    theta1::Float64
    theta2::Float64
    sigma::Float64
    mu2::Float64
    correction2::Float64
    decay_integral::Float64
    covariance_ratio::Float64
    sigma_perp::Float64
    hedge_ratio::Float64
    gamma::Float64
    beta::Float64
end
function ArbitrageurPredictiveModel(reference::ArbitrageurReference,estimator::KLSpreadEstimator,spec::ArbitrageurSpec,capital::Float64)
    capital>0 || throw(ArgumentError("positive fixed arbitrageur risk capital required"))
    return ArbitrageurPredictiveModel(reference.phi,estimator.theta...,sqrt(estimator.variance),
        reference.moments.unconditional_drifts[2],reference.moments.correction_coefficients[2],
        reference.moments.integrated_decay,reference.spread_asset2_covariance/reference.innovation_variance,
        sqrt(reference.residual_variance),reference.hedge_ratio,inv(capital),exp(-reference.moments.kappa/spec.discount_halflife_multiplier))
end

# Exact five-node discrete MGF, not the continuous-normal substitute exp(c^2/2).
function arbitrageur_log_mgf(c::Float64)
    nodes,weights=FIVE_PRICE_NODES,FIVE_PRICE_WEIGHTS
    return log_weighted_sum((c*x for x in nodes),weights)
end
