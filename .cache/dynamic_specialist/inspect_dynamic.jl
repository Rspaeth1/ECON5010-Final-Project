include("../../src/main/FinalProject.jl")
using .FinalProject, TOML, Random, InteractiveUtils
const F=FinalProject
s=TOML.parsefile("configs/baseline.toml");s["run"]["periods"]=20
c=load_config(s);path=reference_path(c,draw_primitives(Xoshiro(c.seed),c));r=prepare_run(c,path)
for t in 0:20
 step!(r)
 d=r.dealers[1];p=only(p for p in r.last_plans if p.owner==:liquidity_1)
 println(t," BBO=",F.best_bid_ask(r.books[1])," midpoint=",d.belief.own_midpoint," target=",(d.last_diagnostic.bid,d.last_diagnostic.ask)," liq=",p.messages," fills=",r.market.fill_count)
end
open(".cache/dynamic_specialist/inference.txt","w") do io
 code_warntype(io,F.build_dealer_continuation,(F.DealerProblem,Int,Float64,Float64);debuginfo=:none)
end
