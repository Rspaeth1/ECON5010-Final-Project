# Evaluation uses researcher-only latent marks and the immutable fill ledger after simulation.
finite_mean(x)=begin y=filter(isfinite,collect(x));isempty(y) ? NaN : sum(y)/length(y) end
function longest_true_run(flags)
    longest=0;current=0
    for flag in flags
        current=flag ? current+1 : 0;longest=max(longest,current)
    end
    return longest
end
function research_performance(run,path,config)
    closing=run.continuation.diagnostics.closing
    metrics=agent_performance_metrics(run.fills,run.accounts,path.reference_prices;quantity_tick=config.quantity_tick)
    seconds=config.time.tick_duration_seconds
    annualizer=isnothing(seconds) ? NaN : sqrt(365*86400/seconds)
    agent_rows=NamedTuple[];asset_rows=NamedTuple[];pair_rows=NamedTuple[]
    for (i,id) in enumerate(metrics.ids)
        fills=filter(f->f.buyer===id || f.seller===id,run.fills)
        fees=sum(f.buyer===id ? f.buyer_fee : f.seller_fee for f in fills;init=0.0)
        push!(agent_rows,(agent=id,net_pnl=metrics.final_pnl[i],gross_pnl=metrics.final_pnl[i]+fees,fees=fees,
            fills=metrics.trades[i],tick_sharpe=metrics.sharpe[i],calendar_annualized_sharpe=metrics.sharpe[i]*annualizer))
        account=only(a for a in run.accounts if a.id===id)
        for asset in 1:length(config.dealers)
            rows=filter(r->r.agent===id && r.asset==asset,closing)
            isempty(rows) && continue
            q=[r.inventory for r in rows];L=something(account.limit,Inf)
            at=[isfinite(L)&&abs(x)>=L for x in q];near=[isfinite(L)&&abs(x)>=.9L for x in q]
            spreads=[r.ask-r.bid for r in rows if isfinite(valid_midpoint(Quote(r.bid,r.ask)))]
            fee_spreads=[(1-config.exchange_fees.maker_rate)*r.ask-(1+config.exchange_fees.maker_rate)*r.bid for r in rows if isfinite(valid_midpoint(Quote(r.bid,r.ask)))]
            push!(asset_rows,(agent=id,asset=asset,mean_abs_inventory=finite_mean(abs.(q)),rms_inventory=sqrt(finite_mean(q.^2)),
                fraction_at_limit=finite_mean(at),fraction_near_limit=finite_mean(near),longest_limit_excursion=longest_true_run(at),
                longest_near_limit_excursion=longest_true_run(near),two_sided_coverage=length(spreads)/length(rows),
                mean_spread=finite_mean(spreads),mean_fee_adjusted_spread=finite_mean(fee_spreads),
                mean_depth=finite_mean(r.bid_depth+r.ask_depth for r in rows),
                log_price_mse=finite_mean((log(r.public_midpoint)-log(r.reference))^2 for r in rows),
                quote_center_bias=finite_mean(r.public_midpoint-r.reference for r in rows)))
        end
    end
    for (i,pair) in enumerate(config.pairs)
        a=first_asset(i);public=[valid_log_spread(valid_midpoint(run.closing_quotes[a,t]),valid_midpoint(run.closing_quotes[a+1,t]),pair.hedge_ratio) for t in axes(run.closing_quotes,2)]
        error=public.-path.spreads[i,:]
        valid=[t for t in 2:length(public) if isfinite(public[t])&&isfinite(public[t-1])]
        x=[public[t-1] for t in valid];y=[public[t] for t in valid];mx=finite_mean(x);my=finite_mean(y)
        denominator=sum((v-mx)^2 for v in x;init=0.0)
        persistence=denominator>0 ? sum((a-mx)*(b-my) for (a,b) in zip(x,y))/denominator : NaN
        push!(pair_rows,(pair=pair.id,public_latent_spread_mse=finite_mean(error.^2),public_spread_persistence=persistence,
            valid_spread_closes=count(isfinite,public),volume=sum(f.quantity for f in run.fills if f.asset in (a,a+1);init=0.0)))
    end
    return (agents=agent_rows,assets=asset_rows,pairs=pair_rows)
end

# Frozen policy rows are joined to actual closing accounts, without reconstructing hypothetical exchange states.
function arbitrageur_realizations(run)
    records=run.continuation.diagnostics
    closing=Dict((r.time,r.agent,r.asset)=>r for r in records.closing)
    rows=NamedTuple[];duration=0
    for d in records.arbitrageur
        c1=closing[(d.time,d.agent,d.asset_1)];c2=closing[(d.time,d.agent,d.asset_2)]
        h=run.continuation.config.pairs[cld(d.asset_1,2)].hedge_ratio
        u=d.valuation_mark_2*c2.inventory+h*d.valuation_mark_1*c1.inventory
        residual=abs(u)>1e-8;duration=residual ? duration+1 : 0
        dq1=c1.inventory-d.inventory_1;dq2=c2.inventory-d.inventory_2
        requested=(d.target_1-d.inventory_1,d.target_2-d.inventory_2)
        changed=dq1!=0 || dq2!=0
        partial=changed && (c1.inventory!=d.target_1 || c2.inventory!=d.target_2)
        before=max(abs(d.inventory_1),abs(d.inventory_2));after=max(abs(c1.inventory),abs(c2.inventory))
        reversal=any(a*b<0 for (a,b) in ((d.inventory_1,c1.inventory),(d.inventory_2,c2.inventory)))
        activity=!changed ? :hold : reversal ? :reversal : before==0 ? :entry : after==0 ? :exit : after<before ? :reduction : :increase
        costs=0.0;fees=0.0
        for f in run.fills
            f.time==d.time && (f.buyer===d.agent || f.seller===d.agent) && f.asset in (d.asset_1,d.asset_2) || continue
            mark=f.asset==d.asset_1 ? d.valuation_mark_1 : d.valuation_mark_2
            side=f.buyer===d.agent ? 1 : -1;fee=side>0 ? f.buyer_fee : f.seller_fee
            costs+=side*f.quantity*(f.price-mark)+fee;fees+=fee
        end
        push!(rows,merge(d,(closing_inventory_1=c1.inventory,closing_inventory_2=c2.inventory,
            actual_change_1=dq1,actual_change_2=dq2,actual_execution_cost=costs,actual_fees=fees,
            partial_fill=partial,activity=activity,closing_residual_exposure=u,residual_duration=duration,
            hedge_repair=changed && abs(u)<abs(d.monetary_residual_exposure))))
    end
    return rows
end

function dealer_realizations(run)
    records=run.continuation.diagnostics;closing=Dict((r.time,r.agent,r.asset)=>r for r in records.closing)
    return [merge(d,(actual_inventory_change=closing[(d.time,d.agent,d.asset)].inventory-d.inventory,
        actual_fill_count=count(f->f.time==d.time && f.asset==d.asset && d.agent in (f.buyer,f.seller),run.fills),
        quote_center_deviation=(d.bid+d.ask)/2-d.true_reference)) for d in records.dealers]
end
