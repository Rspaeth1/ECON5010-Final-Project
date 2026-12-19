# Reproducible hypothetical-state refinement, separate from any realized future reference path.
# Usage: julia --project=. scripts/check_specialist_numerics.jl
include(joinpath(@__DIR__,"..","src","main","FinalProject.jl"))
using .FinalProject, TOML
const F=FinalProject
function check_specialist_numerics()
    source=F.read_settings(joinpath(@__DIR__,"..","configs","baseline.toml"))
    source["run"]["periods"]=0
    println("Julia=",VERSION," CPU=",Sys.CPU_NAME," H=",source["dealer"]["horizon"])
    # Include today's configuration alongside the original fixed comparison grids.
    current=load_config(source).dealers[1].model
    for (label,ns,na,nd,solver) in (("configured",current.price_nodes,current.quote_nodes,current.gap_nodes,string(current.solver)),
        ("starting",21,9,5,"cached"),
        ("refined",41,17,9,"cached"),("further_refined",61,25,13,"cached"),
        ("local_reference",21,9,5,"local_reference"))
        model=source["dealer"]["model"]
        for (name,value) in (("price_nodes",ns),("quote_nodes",na),("gap_nodes",nd),("solver",solver))
            model[name]=value
        end
        dealer=F.Dealer(load_config(source),1)
        dealer.belief.log_price=log(100.0)
        dealer.belief.own_midpoint=100.0
        dealer.belief.deviation=0.005
        empty!(F.SHARED_DEALER_CONTINUATIONS)
        measurement=@timed F.dealer_root_quotes(dealer,10)
        result=measurement.value
        println(label," grids=",(ns,na,nd)," q=10 Smedian=100 d=.005 P=",dealer.belief.variance,
            " bid=",result.bid," ask=",result.ask," CE=",result.value," C=",result.baseline,
            " B=",result.bid_value," A=",result.ask_value," boundary=",result.boundary,
            " seconds=",measurement.time," allocated_bytes=",measurement.bytes,
            " retained_cache_bytes=",Base.summarysize(dealer.cache));flush(stdout)
    end
end
if abspath(PROGRAM_FILE)==(@__FILE__)
    check_specialist_numerics()
end
