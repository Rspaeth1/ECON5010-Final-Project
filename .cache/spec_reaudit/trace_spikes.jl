using Random, Test
include(joinpath(pwd(),"src/main/FinalProject.jl"))
using .FinalProject
const F=FinalProject
config=load_config("outputs/garch_ito_baseline/config.toml")
path=reference_path(config,draw_primitives(Xoshiro(config.seed),config))
state=prepare_run(config,path,draw_trading_inputs(config))
selected=Set([23,26,272,273,274,275,354,375,414])
saved=split.(readlines("outputs/garch_ito_baseline/data/public_quotes.csv"),',')[2:end]
checked=Ref(0)
open(".cache/spec_reaudit/spike_orders.csv","w") do io
    println(io,"time,phase,asset,side,price,remaining,owner,order_id,arrival_tick")
    for time in 0:config.periods
        if time in selected
            for book in state.books, order in [book.bids;book.asks]
                println(io,join((time,"cutoff",book.asset,order.side,order.price,order.quantity,order.owner,order.id,order.time),','))
            end
        end
        before=length(state.market.fills)
        step!(state)
        for asset in 1:4
            row=saved[4time+asset]
            bbo=state.last_close.quotes[asset]
            @assert isequal((bbo.bid,bbo.ask),(parse(Float64,row[3]),parse(Float64,row[4])))
            checked[]+=1
        end
        if time in selected
            asset=time==375 ? 1 : time==414 ? 2 : 3
            book=state.books[asset]
            plan=only(plan for plan in state.last_plans if plan.owner==Symbol("dealer_$asset"))
            println("tick=",time," asset=",asset," reference=",path.reference_prices[asset,time+1]," indicated=",state.last_close.indicative_midpoints[asset])
            println("  dealer plan=",plan.messages)
            println("  fills=",[(fill.quantity,fill.price,fill.buyer,fill.seller,fill.maker_order_id) for fill in state.market.fills[before+1:end] if fill.asset==asset])
            println("  close bids=",[(order.id,order.price,order.quantity,order.time) for order in book.bids])
            println("  close asks=",[(order.id,order.price,order.quantity,order.time) for order in book.asks])
            for book in state.books, order in [book.bids;book.asks]
                println(io,join((time,"close",book.asset,order.side,order.price,order.quantity,order.owner,order.id,order.time),','))
            end
        end
    end
end
println("Exactly reproduced ",checked[]," exported BBO rows and ",state.market.fill_count," fills.")
