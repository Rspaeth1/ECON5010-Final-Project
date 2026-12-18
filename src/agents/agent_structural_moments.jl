# Static continuous-time structural moments, independently of realized DGP states or dealer noise.
struct StructuralPairMoments
    target::Float64
    hedge_ratio::Float64
    kappa::Float64
    chi::Float64
    market_drift::Float64
    market_variance::Float64
    factor_variances::Tuple{Vararg{Float64}}
    equilibrium_gap::Float64
    unconditional_drifts::NTuple{2,Float64}
    innovation_variances::NTuple{2,Float64}
    gap_variance::Float64
    asset_gap_covariances::NTuple{2,Float64}
    correction_coefficients::NTuple{2,Float64}
    process_variances::NTuple{2,Float64}
    phi::Float64
    integrated_decay::Float64
end

# Stable integrals of a(s) and a(s)^2, including the small-kappa limit.
function integrated_gap_loadings(kappa::Float64,delta::Float64=1.0)
    kappa>0 && delta>0 || throw(ArgumentError("positive mean reversion and tick interval required"))
    x=kappa*delta
    if abs(x)<1e-3
        first=delta^2*(1/2-x/6+x^2/24-x^3/120+x^4/720)
        second=delta^3*(1/3-x/4+7x^2/60-x^3/24+31x^4/2520)
    else
        first=(x+expm1(-x))/kappa^2
        second=(x+2expm1(-x)-expm1(-2x)/2)/kappa^3
    end
    return first,second
end
function structural_pair_moments(config::RunConfig,pair::PairSpec;require_fixed_intercept::Bool=true)
    require_fixed_intercept && pair.retention_probability!=0 && throw(ArgumentError(
        "structural policies require retention_probability=0 (fixed intercept)"))
    market=config.fundamentals
    ey=market.jump_scale*(2market.jump_up_probability-1)*market.jump_magnitude_mean
    ey2=market.jump_scale^2*(market.jump_magnitude_mean+market.jump_magnitude_mean^2)
    bars=Tuple(begin
        channel=factor.variance
        denominator=1-channel.alpha-channel.beta
        denominator>0 || throw(ArgumentError("dealer long-run variance needs alpha+beta<1"))
        (channel.omega+channel.eta*market.jump_rate*ey2+channel.zeta)/denominator
    end for factor in market.factors)
    qm=sum(factor.weight^2*bars[index] for (index,factor) in enumerate(market.factors))+market.jump_rate*ey2
    bm=market.log_growth+sum(factor.weight*factor.drift for factor in market.factors)+market.jump_rate*ey
    h=pair.hedge_ratio
    kappa=pair.correction_1+h*pair.correction_2
    chi=pair.loading_1-h*pair.loading_2
    ebar=chi*bm/kappa
    residual1,residual2=pair.residual_sigma_1^2,pair.residual_sigma_2^2
    qi=(pair.loading_1^2*qm+residual1,pair.loading_2^2*qm+residual2)
    qe=chi^2*qm+residual1+h^2*residual2
    ci=(pair.loading_1*chi*qm+residual1,pair.loading_2*chi*qm-h*residual2)
    c=(-pair.correction_1,pair.correction_2)
    mu=(pair.loading_1*bm-pair.correction_1*ebar,pair.loading_2*bm+pair.correction_2*ebar)
    i1,i2=integrated_gap_loadings(kappa)
    process=ntuple(2) do leg
        variance=qi[leg]+2c[leg]*ci[leg]*i1+c[leg]^2*qe*i2
        variance >= -64eps(max(qi[leg],qe,eps())) || throw(ArgumentError("negative dealer process variance"))
        max(0.0,variance)
    end
    all(isfinite,(bm,qm,ebar,qi...,qe,ci...,process...)) || throw(ArgumentError("nonfinite analytical dealer moments"))
    return StructuralPairMoments(pair.initial_target,h,kappa,chi,bm,qm,bars,ebar,mu,qi,qe,ci,c,process,exp(-kappa),-expm1(-kappa)/kappa)
end

# Fixed tuples keep the arbitrageur's inner Bellman loops type stable.
const FIVE_PRICE_NODES=(-2.0,-1.0,0.0,1.0,2.0)
const FIVE_PRICE_WEIGHTS=(1/12,1/6,1/2,1/6,1/12)
# The five-node default is exactly the specified moment-matched distribution, not fitted to a realized path.
function innovation_scenarios(count::Int=5)
    count>=3 || throw(ArgumentError("at least three price scenarios required"))
    count==5 && return (FIVE_PRICE_NODES,FIVE_PRICE_WEIGHTS)
    decomposition=eigen(SymTridiagonal(zeros(count),sqrt.(Float64.(1:count-1))))
    return Tuple(decomposition.values),Tuple(vec(decomposition.vectors[1,:].^2))
end

