# Research records are collected outside the venue and never re-enter an agent's information set.
mutable struct ResearchDiagnostics
    dealers::Vector{NamedTuple}
    dealer_orders::Vector{NamedTuple}
    informed::Vector{NamedTuple}
    submissions::Vector{NamedTuple}
    arbitrageur::Vector{NamedTuple}
    liquidity::Vector{NamedTuple}
    closing::Vector{NamedTuple}
end
ResearchDiagnostics()=ResearchDiagnostics(NamedTuple[],NamedTuple[],NamedTuple[],NamedTuple[],NamedTuple[],NamedTuple[],NamedTuple[])
record_policy_diagnostics!(records::ResearchDiagnostics,::TradingAgent,context,reference,periods)=nothing
function record_policy_diagnostics!(records::ResearchDiagnostics,agent::Dealer,context,reference,periods)
    interval=agent.spec.model.diagnostic_interval
    interval>0 && (context.time%interval==0 || context.time==periods) || return nothing
    isempty(agent.last_diagnostic) && return nothing
    public_mid=valid_midpoint(best_bid_ask(observed_book(context,agent.asset;include_own=true)))
    push!(records.dealers,merge(agent.last_diagnostic,(true_reference=reference.prices[agent.asset,time_index(context.time)],
        public_midpoint=public_mid,paired_public_midpoint=context.information.paired_public_midpoint)))
    for row in agent.last_order_diagnostics
        push!(records.dealer_orders,merge((time=context.time,agent=agent.id,asset=agent.asset),row))
    end
    return nothing
end
function record_policy_diagnostics!(records::ResearchDiagnostics,agent::InformedTrader,context,reference,periods)
    append!(records.informed,agent.last_diagnostics)
    return nothing
end
function record_policy_diagnostics!(records::ResearchDiagnostics,agent::Arbitrageur,context,reference,periods)
    interval=agent.spec.diagnostic_interval
    interval>0 && (context.time%interval==0 || context.time==periods) || return nothing
    isempty(agent.last_diagnostic) || push!(records.arbitrageur,agent.last_diagnostic)
    return nothing
end
function record_policy_diagnostics!(records::ResearchDiagnostics,agent::LiquidityTrader,context,reference,periods)
    isempty(agent.last_diagnostic) || push!(records.liquidity,agent.last_diagnostic)
    return nothing
end

# Read-only closing snapshots let researchers compare frozen intentions with actual fills.
# They are never passed to strategies and do not change accounts, orders, filters or random streams.
function record_closing_diagnostics!(records::ResearchDiagnostics,agents,market,books,reference,time)
    for agent in agents
        account=market_account(market,agent_id(agent))
        for asset in agent_assets(agent,length(books))
            q=account.inventory[asset]*account.quantity_tick
            book=books[asset];touch=best_bid_ask(book)
            bids=price_levels(book,1);asks=price_levels(book,-1)
            push!(records.closing,(time=time,agent=agent_id(agent),asset=asset,inventory=q,cash=account.cash,
                reference=reference.prices[asset,time_index(time)],public_midpoint=valid_midpoint(touch),
                bid=touch.bid,ask=touch.ask,bid_depth=sum(level.ticks for level in bids;init=Int128(0))*book.quantity_tick,
                ask_depth=sum(level.ticks for level in asks;init=Int128(0))*book.quantity_tick))
        end
    end
    return nothing
end

# Submission records associate frozen strategy intentions with actual arrival IDs and admission outcomes.
function record_submission!(records::ResearchDiagnostics,owner::Symbol,message::ExchangeMessage,result,time,rank,book)
    owner===:informed && message isa NewOrder || return nothing
    order=message.order
    push!(records.submissions,(time=time,asset=book.asset,rank=rank,order_id=isnothing(result) ? 0 : result,
        requested_quantity=order.signed_quantity,limit_price=order isa LimitOrder ? order.price : NaN,
        lifetime=order.tif isa DATE ? "DATE($(order.tif.tick))" : string(nameof(typeof(order.tif))),
        admission=isnothing(result) ? :rejected : :accepted))
    return nothing
end

# FIFO lot accounting allocates each actual entry/exit fee by matched physical quantity.
# Public-tick latent reference marks define the decomposition; they are researcher-only valuation marks.
mutable struct InformedLot
    side::Int
    quantity::Float64
    price::Float64
    reference::Float64
    fee_per_unit::Float64
    time::Int
    rank::Int
    order_id::Int
end
function informed_pnl_decomposition(fills,reference_prices::AbstractMatrix;owner::Symbol=:informed)
    lots=[InformedLot[] for _ in axes(reference_prices,1)]
    rows=NamedTuple[]
    function report(lot,quantity,exit_price,exit_reference,exit_fee,time,exit_rank,exit_id,realized)
        fundamental=lot.side*quantity*(exit_reference-lot.reference)
        entry_execution=lot.side*quantity*(lot.reference-lot.price)
        exit_execution=lot.side*quantity*(exit_price-exit_reference)
        fees=quantity*(lot.fee_per_unit+exit_fee)
        push!(rows,(asset=current_asset,side=lot.side,quantity=quantity,entry_time=lot.time,exit_time=time,
            holding_ticks=time-lot.time,entry_rank=lot.rank,exit_rank=exit_rank,entry_order_id=lot.order_id,exit_order_id=exit_id,
            entry_price=lot.price,exit_price=exit_price,entry_reference=lot.reference,exit_reference=exit_reference,
            fundamental_pnl=fundamental,entry_execution_pnl=entry_execution,exit_execution_pnl=exit_execution,
            entry_fees=quantity*lot.fee_per_unit,exit_fees=quantity*exit_fee,
            fees=fees,net_pnl=fundamental+entry_execution+exit_execution-fees,realized=realized))
    end
    current_asset=0
    for fill in fills
        owner in (fill.buyer,fill.seller) || continue
        current_asset=fill.asset
        side=fill.buyer===owner ? 1 : -1
        fee=(side>0 ? fill.buyer_fee : fill.seller_fee)/fill.quantity
        id=(fill.side==side ? fill.taker_order_id : fill.maker_order_id)
        reference=reference_prices[fill.asset,time_index(fill.time)]
        quantity=fill.quantity
        queue=lots[fill.asset]
        while quantity>0 && !isempty(queue) && first(queue).side!=side
            lot=first(queue)
            matched=min(quantity,lot.quantity)
            report(lot,matched,fill.price,reference,fee,fill.time,fill.rank,id,true)
            quantity-=matched;lot.quantity-=matched
            lot.quantity==0 && popfirst!(queue)
        end
        quantity>0 && push!(queue,InformedLot(side,quantity,fill.price,reference,fee,fill.time,fill.rank,id))
    end
    time=size(reference_prices,2)-1
    for asset in axes(reference_prices,1),lot in lots[asset]
        current_asset=asset
        mark=reference_prices[asset,end]
        report(lot,lot.quantity,mark,mark,0.0,time,0,0,false)
    end
    return rows
end

# Join research intentions with final ledger states without reconstructing or resubmitting any order.
function informed_order_diagnostics(run)
    metadata=Dict((row.time,row.asset)=>row for row in run.continuation.diagnostics.informed)
    fills=Dict{Int,Float64}()
    for fill in run.fills
        for (owner,id) in ((fill.side>0 ? fill.buyer : fill.seller,fill.taker_order_id),
                           (fill.side>0 ? fill.seller : fill.buyer,fill.maker_order_id))
            owner===:informed || continue
            fills[id]=get(fills,id,0.0)+fill.quantity
        end
    end
    status=Dict{Int,Symbol}()
    for outcome in run.continuation.market.outcomes
        outcome.owner===:informed && outcome.status!==:inactive || continue
        status[outcome.order_id]=outcome.status
    end
    active=Dict(order.id=>order.remaining_ticks*run.continuation.config.quantity_tick for order in run.terminal_orders)
    return [merge(row,metadata[(row.time,row.asset)],(filled_quantity=get(fills,row.order_id,0.0),
        unfilled_quantity=max(0.0,abs(row.requested_quantity)-get(fills,row.order_id,0.0)),
        remaining_quantity=get(active,row.order_id,0.0),
        final_status=row.order_id==0 ? :rejected : haskey(active,row.order_id) ? :live : get(status,row.order_id,:accepted)))
        for row in run.continuation.diagnostics.submissions]
end
