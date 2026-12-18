# Stable scalar arithmetic is shared by subjective agent models, never by the matching engine.
@inline function log_add_exp(a::Float64,b::Float64)
    (a==Inf || b==Inf) && return Inf
    a==-Inf && return b
    b==-Inf && return a
    largest=max(a,b)
    return largest+log1p(exp(-abs(a-b)))
end
function log_weighted_sum(log_values,weights)
    total=-Inf
    for (value,weight) in zip(log_values,weights)
        weight>0 && (total=log_add_exp(total,log(weight)+value))
    end
    return total
end

# The C library erfc supplies a stable normal CDF without adding a package dependency.
@inline normal_cdf(x::Float64)=0.5*ccall((:erfc,Base.Math.libm),Cdouble,(Cdouble,),-x/sqrt(2.0))

# Mills' asymptotic series is used only in the well-conditioned far normal tail.
function normal_mills_series(t::Float64)
    term,total=1.0,1.0
    inverse=inv(t)^2
    for n in 1:40
        next=-term*(2n-1)*inverse
        abs(next)>=abs(term) && break
        total+=next;term=next
        abs(term)<eps(total) && break
    end
    return total
end

# Survival of independent Gaussian observation error plus an exponential concession, parameterized by rate.
# The left-tail product cancels its large quadratic terms analytically before exponentiation.
function liquidity_survival(c::Float64,sigma::Float64,rate::Float64)
    sigma>=0 && isfinite(sigma) && rate>0 && isfinite(rate) || throw(ArgumentError("invalid liquidity observation/rate"))
    isnan(c) && throw(ArgumentError("NaN demand distance"))
    c==-Inf && return 1.0
    c==Inf && return 0.0
    sigma==0 && return exp(-rate*max(c,0.0))
    a,b=c/sigma,rate*sigma
    y=a-b
    product=if y < -10.0
        t=b-a
        exp(-0.5a*a-log(t)-0.5log(2pi)+log(normal_mills_series(t)))
    else
        exp(-0.5b*(2a-b))*normal_cdf(y)
    end
    probability=normal_cdf(-a)+product
    isfinite(probability) || throw(ArgumentError("nonfinite Gaussian-exponential survival"))
    return clamp(probability,0.0,1.0)
end
