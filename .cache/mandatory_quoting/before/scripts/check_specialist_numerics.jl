# Reproducible hypothetical-state refinement, separate from any realized future reference path.
# Usage: julia --project=. scripts/check_specialist_numerics.jl
include(joinpath(@__DIR__,"..","src","main","FinalProject.jl"))
using .FinalProject, TOML
const F=FinalProject
function check_specialist_numerics()
    source=TOML.parsefile(joinpath(@__DIR__,"..","configs","baseline.toml"))
    source["run"]["periods"]=0
    println("Julia=",VERSION," CPU=",Sys.CPU_NAME," H=",source["dealer"]["horizon"])
    for (label,nw,ns,na,nd,solver) in (("starting",31,21,9,5,"cached"),
        ("refined",61,41,17,9,"cached"),("further_refined",91,61,25,13,"cached"),
        ("local_reference",31,21,9,5,"local_reference"))
        model=source["dealer"]["model"]
        for (name,value) in (("wealth_nodes",nw),("price_nodes",ns),("quote_nodes",na),("gap_nodes",nd),("solver",solver))
            model[name]=value
        end
        dealer=F.Dealer(load_config(source),1)
        dealer.belief.log_price=log(100.0)
        dealer.belief.own_midpoint=100.0
        dealer.belief.deviation=0.005
        empty!(F.SHARED_DEALER_CONTINUATIONS)
        measurement=@timed F.dealer_root_quotes(dealer,10)
        result=measurement.value
        println(label," grids=",(nw,ns,na,nd)," q=10 Smedian=100 d=.005 P=",dealer.belief.variance,
            " bid=",result.bid," ask=",result.ask," EU=",result.value," C=",result.baseline,
            " B=",result.bid_value," A=",result.ask_value," boundary=",result.boundary,
            " seconds=",measurement.time," allocated_bytes=",measurement.bytes,
            " retained_cache_bytes=",Base.summarysize(dealer.cache));flush(stdout)
    end
end
if abspath(PROGRAM_FILE)==(@__FILE__)
    check_specialist_numerics()
end
