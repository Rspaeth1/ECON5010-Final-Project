using Random, TOML
include(joinpath(pwd(), "src", "main", "FinalProject.jl"))
using .FinalProject
source = TOML.parsefile("configs/baseline.toml")
source["run"]["periods"] = 64
base = load_config(source)
daily = load_config(rebase_settings(source, 1440.0))
for entry in FinalProject.DGP_HORIZON_FIELDS
    count = entry.scope === :market ? 1 : entry.scope === :factor ? length(base.fundamentals.factors) : length(base.pairs)
    for index in 1:count
        a = entry.scope === :market ? base.fundamentals : entry.scope === :factor ? base.fundamentals.factors[index] : base.pairs[index]
        b = entry.scope === :market ? daily.fundamentals : entry.scope === :factor ? daily.fundamentals.factors[index] : daily.pairs[index]
        for key in entry.runtime
            a, b = getproperty(a, key), getproperty(b, key)
        end
        isequal(a, b) || println(entry.scope, ".", index, ".", entry.field, ": ", a, " -> ", b, "; ulps = ", (b-a)/eps(a))
    end
end
a, b = draw_primitives(Xoshiro(base.seed), base), draw_primitives(Xoshiro(daily.seed), daily)
pa, pb = reference_path(base, a; retain_trace = true), reference_path(daily, b; retain_trace = true)
coupled = reference_path(daily, a; retain_trace = true)
println("max event time error = ", maximum(abs(x.time-y.time) for (x,y) in zip(a.events, b.events)))
for field in (:factor_return_increments, :factor_variance_increments, :residual_increments)
    za = getproperty(a, field) ./ sqrt.(diff(a.mesh))'
    zb = getproperty(b, field) ./ sqrt.(diff(b.mesh))'
    println(field, " standardized max error = ", maximum(abs, za-zb))
end
println("factor variance max absolute error = ", maximum(abs, pa.trace.factor_variances - pb.trace.factor_variances))
println("factor variance max relative error = ", maximum(abs, (pa.trace.factor_variances - pb.trace.factor_variances) ./ pa.trace.factor_variances))
println("same-draw variance max absolute error = ", maximum(abs, pa.trace.factor_variances - coupled.trace.factor_variances))
println("same-draw reference price max absolute error = ", maximum(abs, pa.reference_prices - coupled.reference_prices))
