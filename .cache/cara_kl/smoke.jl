using TOML, Random
include(joinpath(@__DIR__,"../../src/main/FinalProject.jl"))
using .FinalProject
const F=FinalProject
s=TOML.parsefile(joinpath(@__DIR__,"../../configs/baseline.toml"))
s["run"]["periods"]=4
c=load_config(s)
p=reference_path(c,draw_primitives(Xoshiro(5010),c))
@time r=prepare_run(c,p)
for i in 0:c.periods
    @time step!(r)
    a=last(r.agents)
    println(a.last_diagnostic)
    flush(stdout)
end
