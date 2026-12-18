include("../../src/main/FinalProject.jl")
using .FinalProject, TOML, InteractiveUtils, Profile
const F=FinalProject
s=TOML.parsefile("configs/baseline.toml");s["run"]["periods"]=0
p=F.DealerProblem(load_config(s),1)
b=F.build_dealer_continuation(p,0,0.0,0.02)
fn=only(filter(n->startswith(string(n),"#build_dealer_continuation#"),names(F;all=true)))
open(".cache/dynamic_specialist/inference_body.txt","w") do io
 code_warntype(io,getfield(F,fn),(Bool,Float64,Int,Int,Float64,Float64,typeof(F.build_dealer_continuation),F.DealerProblem,Int,Float64,Float64);debuginfo=:none)
end
measurement=@timed F.build_dealer_continuation(p,0,0.0,0.02)
println("warm seconds=",measurement.time," allocated=",measurement.bytes)
Profile.Allocs.@profile sample_rate=0.005 F.build_dealer_continuation(p,0,0.0,0.02)
a=Profile.Allocs.fetch().allocs
println("allocation record properties=",propertynames(first(a)))
summary=Dict{String,Tuple{Int,Int}}()
for record in a
 frame=findfirst(f->occursin("agent_dealer",string(f.file)),record.stacktrace)
 key=isnothing(frame) ? "other" : string(record.stacktrace[frame].func,":",record.stacktrace[frame].line," ",record.type)
 bytes,count=get(summary,key,(0,0));summary[key]=(bytes+record.size,count+1)
end
for pair in sort!(collect(summary);by=x->last(x)[1],rev=true)[1:min(20,length(summary))]
 println(pair)
end
