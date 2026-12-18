include("../../src/main/FinalProject.jl")
using .FinalProject, TOML, Random, Profile
const F=FinalProject
s=TOML.parsefile("configs/baseline.toml");s["run"]["periods"]=0
c=load_config(s);r=prepare_run(c,reference_path(c,draw_primitives(Xoshiro(c.seed),c)))
d=r.dealers[1];context=F.agent_context(r,d)
F.agent_plan(d,context)
for i in 1:3
 m=@timed F.agent_plan(d,context)
 println("warm plan seconds=",m.time," bytes=",m.bytes)
end
Profile.Allocs.@profile sample_rate=0.01 F.agent_plan(d,context)
summary=Dict{String,Tuple{Int,Int}}()
for record in Profile.Allocs.fetch().allocs
 frame=findfirst(f->occursin("agent_",string(f.file)),record.stacktrace)
 key=isnothing(frame) ? "other" : string(record.stacktrace[frame].func,":",record.stacktrace[frame].line," ",record.type)
 bytes,count=get(summary,key,(0,0));summary[key]=(bytes+record.size,count+1)
end
for pair in sort!(collect(summary);by=x->last(x)[1],rev=true)[1:min(20,length(summary))]
 println(pair)
end
