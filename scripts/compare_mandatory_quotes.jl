# Compare saved runs read-only. No orders, beliefs, inputs, or simulation states are changed here.
# Usage: julia --project=. scripts/compare_mandatory_quotes.jl [COMPARISON_ROOT] [COMMON_INPUTS]
using Serialization, Statistics, Printf, TOML, SHA
ENV["GKSwstype"]="100"
using Plots
include(joinpath(@__DIR__,"..","src","main","FinalProject.jl"))
const F=FinalProject

# CSV fields in these research tables are scalar and have no embedded newlines.
function comparison_csv(path,rows)
    isempty(rows) && return
    open(path,"w") do io
        names=keys(first(rows));println(io,join(string.(names),','))
        for row in rows
            println(io,join((string(getproperty(row,name)) for name in names),','))
        end
    end
end
finite_mean(values)=isempty(values) ? NaN : mean(values)
finite_rms(values)=isempty(values) ? NaN : sqrt(mean(abs2,values))
finite_quantile(values,p)=isempty(values) ? NaN : quantile(values,p)
decision(case,name,asset)=vec(case["decisions"][findfirst(==(name),case["decision_fields"]),asset,:])
display_number(x;digits=3)=isfinite(x) ? @sprintf("%.*f",digits,x) : "N/A"

# A run is defined at public closes. Also retain elapsed spans and censoring to avoid overstating duration.
function comparison_excursions(inventory,limit,threshold,case_name,asset)
    rows=NamedTuple[];first_column=0;side=0
    for column in 1:length(inventory)+1
        active=column<=length(inventory) && abs(inventory[column])>=threshold*limit
        current_side=active ? sign(inventory[column]) : 0
        if first_column>0 && (!active || current_side!=side)
            last_column=column-1
            push!(rows,(case=case_name,asset=asset,threshold_fraction=threshold,side=side,
                start_tick=first_column-1,end_tick=last_column-1,consecutive_closes=last_column-first_column+1,
                elapsed_span_ticks=last_column-first_column,left_censored=first_column==1,
                exit_tick=column>length(inventory) ? NaN : column-1,
                observed_duration_ticks=(column>length(inventory) ? last_column : column)-first_column,
                right_censored=column>length(inventory)))
            first_column=0
        end
        if active && first_column==0
            first_column=column;side=current_side
        end
    end
    return rows
end

# Desired prices are the root optimizer's controls, distinct from retained prices and executable public BBOs.
function comparison_asset_rows(case,case_name,references)
    rows=NamedTuple[];excursions=NamedTuple[]
    maker_fee=TOML.parse(case["config_text"])["exchange"]["maker_fee_rate"]
    for asset in axes(case["inventory"],1)
        q=vec(case["inventory"][asset,:]);limit=case["inventory_limits"][asset]
        rootq=decision(case,:inventory,asset)
        bid,ask=decision(case,:bid,asset),decision(case,:ask,asset)
        hasbid,hasask=isfinite.(bid),isfinite.(ask);both=hasbid .& hasask
        bbo_bid,bbo_ask=vec(case["bid"][asset,:]),vec(case["ask"][asset,:])
        public_both=isfinite.(bbo_bid) .& isfinite.(bbo_ask)
        reservation=(bid[both].+ask[both])./2
        spread=ask[both].-bid[both]
        ref=vec(references[asset,:])
        reservation_error=reservation.-ref[both]
        exact=comparison_excursions(q,limit,1.0,case_name,asset)
        near=comparison_excursions(q,limit,0.95,case_name,asset)
        append!(excursions,exact);append!(excursions,near)
        longest(events)=isempty(events) ? 0 : maximum(e.consecutive_closes for e in events)
        average_length(events)=isempty(events) ? 0.0 : mean(e.consecutive_closes for e in events)
        longest_duration(events)=isempty(events) ? 0 : maximum(e.observed_duration_ticks for e in events)
        mean_duration(events)=isempty(events) ? 0.0 : mean(e.observed_duration_ticks for e in events)
        feasible_bid=rootq.<limit;feasible_ask=rootq.> -limit
        own_bid=get(case,"dealer_resting_bid_quantity",nothing)
        own_ask=get(case,"dealer_resting_ask_quantity",nothing)
        bid_conflicts=decision(case,:bid_threshold_conflict,asset)
        ask_conflicts=decision(case,:ask_threshold_conflict,asset)
        margins_b=decision(case,:bid_marginal,asset);margins_a=decision(case,:ask_marginal,asset)
        push!(rows,(case=case_name,asset=asset,observations=length(q),inventory_limit=limit,
            mean_inventory=mean(q),final_inventory=last(q),mean_absolute_inventory=mean(abs,q),
            rms_inventory=sqrt(mean(abs2,q)),at_limit_fraction=mean(abs.(q).>=limit),
            near_limit_fraction_95=mean(abs.(q).>=0.95limit),limit_excursions=length(exact),
            mean_limit_consecutive_closes=average_length(exact),longest_limit_consecutive_closes=longest(exact),
            mean_observed_limit_duration_ticks=mean_duration(exact),longest_observed_limit_duration_ticks=longest_duration(exact),
            near_limit_excursions_95=length(near),mean_near_limit_consecutive_closes_95=average_length(near),
            longest_near_limit_consecutive_closes_95=longest(near),
            mean_observed_near_limit_duration_ticks_95=mean_duration(near),
            longest_observed_near_limit_duration_ticks_95=longest_duration(near),
            desired_two_sided_fraction=mean(both),public_two_sided_fraction=mean(public_both),
            desired_two_sided_given_interior_fraction=any(feasible_bid .& feasible_ask) ? mean(both[feasible_bid .& feasible_ask]) : NaN,
            public_bid_only_fraction=mean(isfinite.(bbo_bid) .& .!isfinite.(bbo_ask)),
            public_ask_only_fraction=mean(.!isfinite.(bbo_bid) .& isfinite.(bbo_ask)),
            public_neither_fraction=mean(.!isfinite.(bbo_bid) .& .!isfinite.(bbo_ask)),
            dealer_resting_two_sided_fraction=isnothing(own_bid) ? NaN : mean((own_bid[asset,:].>0) .& (own_ask[asset,:].>0)),
            dealer_resting_two_sided_given_interior_close_fraction=isnothing(own_bid) || !any(abs.(q).<limit) ? NaN :
                mean(((own_bid[asset,:].>0) .& (own_ask[asset,:].>0))[abs.(q).<limit]),
            missing_feasible_desired_bids=count(feasible_bid .& .!hasbid),
            missing_feasible_desired_asks=count(feasible_ask .& .!hasask),
            quotes_on_blocked_bid_side=count(.!feasible_bid .& hasbid),
            quotes_on_blocked_ask_side=count(.!feasible_ask .& hasask),
            mean_effective_reservation=finite_mean(reservation),
            mean_reservation_minus_reference=finite_mean(reservation_error),
            rms_reservation_minus_reference=finite_rms(reservation_error),
            mean_desired_spread=finite_mean(spread),median_desired_spread=finite_quantile(spread,0.5),
            p01_desired_spread=finite_quantile(spread,0.01),p99_desired_spread=finite_quantile(spread,0.99),
            minimum_desired_spread=isempty(spread) ? NaN : minimum(spread),
            maximum_desired_spread=isempty(spread) ? NaN : maximum(spread),
            mean_desired_spread_bps=finite_mean(10000 .* spread ./ reservation),
            desired_spread_below_maker_fee_fraction=isempty(spread) ? NaN : mean(spread.<maker_fee.*(bid[both].+ask[both])),
            mean_public_spread=case["asset_metrics"].average_spread[asset],
            public_midpoint_rmse=case["asset_metrics"].midpoint_rmse[asset],
            negative_selected_bid_marginals=count(hasbid .& (margins_b.<0)),
            negative_selected_ask_marginals=count(hasask .& (margins_a.<0)),
            bid_threshold_conflicts=any(isfinite,bid_conflicts) ? count(==(1.0),bid_conflicts) : NaN,
            ask_threshold_conflicts=any(isfinite,ask_conflicts) ? count(==(1.0),ask_conflicts) : NaN,
            quote_grid_boundary_fraction=mean(decision(case,:quote_grid_boundary,asset).==1.0),
            mean_quote_range_expansions=mean(decision(case,:quote_range_expansions,asset))))
    end
    return rows,excursions
end

# Saved Sharpe values use the established reporting definition and the same complete fill ledger.
function comparison_agent_rows(case,case_name)
    metrics=case["agent_metrics"]
    fees=Dict(id=>0.0 for id in metrics.ids)
    for fill in case["fills"]
        fees[fill.buyer]+=fill.buyer_fee;fees[fill.seller]+=fill.seller_fee
    end
    return [(case=case_name,agent=id,trades=metrics.trades[row],final_pnl=metrics.final_pnl[row],
        fees_paid=fees[id],final_pnl_before_fees=metrics.final_pnl[row]+fees[id],
        sharpe=metrics.sharpe[row],max_drawdown=metrics.max_drawdown[row],
        max_drawdown_percent=metrics.max_drawdown_percent[row]) for (row,id) in enumerate(metrics.ids)]
end

# Availability differs by policy; matched controls compare only timestamps observed in both runs.
function matched_quote_rows(previous,revised,references)
    rows=NamedTuple[]
    for asset in axes(references,1),concept in (:desired,:public)
        arrays=[concept===:desired ? (decision(case,:bid,asset),decision(case,:ask,asset)) :
            (vec(case["bid"][asset,:]),vec(case["ask"][asset,:])) for case in (previous,revised)]
        common=map(((ob,oa),(nb,na))->isfinite(ob)&&isfinite(oa)&&isfinite(nb)&&isfinite(na),
            zip(arrays[1]...),zip(arrays[2]...))
        for (index,label) in enumerate(("previous","mandatory"))
            bid,ask=arrays[index];mid=(bid[common].+ask[common])./2
            error=mid.-vec(references[asset,:])[common]
            push!(rows,(case=label,asset=asset,price_concept=concept,matched_observations=count(common),
                matched_fraction=mean(common),mean_midpoint_minus_reference=finite_mean(error),
                midpoint_rmse=finite_rms(error),mean_spread=finite_mean(ask[common].-bid[common])))
        end
    end
    return rows
end

# Zero initial inventory makes total marked participant P&L plus venue fees a useful reporting identity.
function exchange_comparison_row(case,label)
    fees=sum(f.buyer_fee+f.seller_fee for f in case["fills"];init=0.0)
    return (case=label,fills=length(case["fills"]),venue_fees=fees,
        participant_pnl=sum(case["agent_metrics"].final_pnl),
        pnl_plus_venue_fees=sum(case["agent_metrics"].final_pnl)+fees,
        cache_hits=case["cache_hits"],cache_misses=case["cache_misses"],
        initialization_seconds=case["initialization_seconds"],simulation_seconds=case["simulation_seconds"])
end

# Display compression preserves extrema and missing-price gaps; every metric above uses all observations.
function comparison_plot!(panel,values;label,color,style=:solid)
    times,selected=F.sample_plot_series(0:length(values)-1,values,8000)
    plot!(panel,times,selected;label,color,linestyle=style,linewidth=0.8)
end
function comparison_figures(root,previous,revised,references)
    default(left_margin=8Plots.mm,right_margin=4Plots.mm,top_margin=4Plots.mm,bottom_margin=5Plots.mm)
    n=size(references,1);inventory_panels=Any[];price_panels=Any[];public_panels=Any[]
    for asset in 1:n
        inventory=plot(title="Asset $asset inventory",xlabel="Public tick",ylabel="Units",legend=:bottomleft)
        for (case,label,color) in ((previous,"Previous",:steelblue),(revised,"Mandatory",:darkorange))
            comparison_plot!(inventory,vec(case["inventory"][asset,:]);label,color)
        end
        limit=revised["inventory_limits"][asset]
        hline!(inventory,[-limit,limit];label="Limit",color=:black,linestyle=:dash)
        hline!(inventory,[-0.95limit,0.95limit];label="95% of limit",color=:gray,linestyle=:dot)
        push!(inventory_panels,inventory)
        for concept in (:desired,:public)
            midpanel=plot(title="Asset $asset $(concept===:desired ? "desired reservation" : "public midpoint")",
                xlabel="Public tick",ylabel="Price",legend=:bottomleft)
            spreadpanel=plot(title="Asset $asset $(concept===:desired ? "desired" : "public") spread",
                xlabel="Public tick",ylabel="Price units (log scale)",yscale=:log10,legend=:topright)
            comparison_plot!(midpanel,vec(references[asset,:]);label="Reference",color=:black)
            for (case,label,color) in ((previous,"Previous",:steelblue),(revised,"Mandatory",:darkorange))
                bid=concept===:desired ? decision(case,:bid,asset) : vec(case["bid"][asset,:])
                ask=concept===:desired ? decision(case,:ask,asset) : vec(case["ask"][asset,:])
                comparison_plot!(midpanel,(bid.+ask)./2;label,color)
                comparison_plot!(spreadpanel,ask.-bid;label,color)
            end
            panels=concept===:desired ? price_panels : public_panels
            push!(panels,midpanel);push!(panels,spreadpanel)
        end
    end
    savefig(plot(inventory_panels...;layout=(cld(n,2),2),size=(1500,450cld(n,2))),joinpath(root,"figures","inventory_trajectories.png"))
    savefig(plot(price_panels...;layout=(n,2),size=(1600,350n)),joinpath(root,"figures","desired_quote_comparison.png"))
    savefig(plot(public_panels...;layout=(n,2),size=(1600,350n)),joinpath(root,"figures","executable_quote_comparison.png"))
    metrics=previous["agent_metrics"];ids=metrics.ids
    ids==revised["agent_metrics"].ids || error("agent ordering differs")
    panels=Any[];positions=collect(eachindex(ids))
    for (name,title) in ((:final_pnl,"Final marked P&L"),(:sharpe,"Sharpe per public tick"),(:trades,"Individual fills"))
        panel=bar(positions.-0.18,getproperty(metrics,name);bar_width=0.34,label="Previous",color=:steelblue,
            xticks=(positions,string.(ids)),title,xrotation=35,legend=:topright)
        bar!(panel,positions.+0.18,getproperty(revised["agent_metrics"],name);bar_width=0.34,
            label="Mandatory",color=:darkorange)
        push!(panels,panel)
    end
    savefig(plot(panels...;layout=(3,1),size=(1500,1500)),joinpath(root,"figures","agent_performance_comparison.png"))
end

function compare_mandatory_quotes(root,common_file)
    previous=deserialize(joinpath(root,"previous","data","comparison.bin"))
    revised=deserialize(joinpath(root,"revised","data","comparison.bin"))
    for key in ("config_hash","input_hash","periods","seed","inventory_limits")
        previous[key]==revised[key] || error("baseline mismatch: $key")
    end
    previous["cache_version"]<revised["cache_version"] || error("old action-space cache was not invalidated")
    ranks_file(case)=joinpath(root,case,"data","latency_ranks.csv")
    rank_hash=bytes2hex(sha256(read(ranks_file("previous"))))
    rank_hash==bytes2hex(sha256(read(ranks_file("revised")))) || error("latency assignments differ")
    bytes2hex(sha256(read(common_file)))==revised["input_hash"] || error("comparison reference/flow input file mismatch")
    common=deserialize(common_file);references=common.path.reference_prices
    mkpath(joinpath(root,"data"));mkpath(joinpath(root,"figures"))
    assets=NamedTuple[];excursions=NamedTuple[];agents=NamedTuple[]
    for (case,label) in ((previous,"previous"),(revised,"mandatory"))
        rows,events=comparison_asset_rows(case,label,references)
        append!(assets,rows);append!(excursions,events);append!(agents,comparison_agent_rows(case,label))
    end
    revised_assets=filter(row->row.case=="mandatory",assets)
    all(row->row.missing_feasible_desired_bids==row.missing_feasible_desired_asks==0,revised_assets) ||
        error("mandatory quote missing in a full-run decision")
    all(row->row.quotes_on_blocked_bid_side==row.quotes_on_blocked_ask_side==0,revised_assets) ||
        error("full-run quote violates the inventory boundary")
    if :feasible_bid_quantity in revised["decision_fields"]
        desired=TOML.parse(revised["config_text"])["dealer"]["quote_quantity"]
        for asset in axes(references,1)
            q=decision(revised,:inventory,asset);limit=revised["inventory_limits"][asset]
            decision(revised,:feasible_bid_quantity,asset)==min.(desired,limit.-q) || error("incorrect full-run bid target")
            decision(revised,:feasible_ask_quantity,asset)==min.(desired,limit.+q) || error("incorrect full-run ask target")
        end
    end
    comparison_csv(joinpath(root,"data","asset_comparison.csv"),assets)
    comparison_csv(joinpath(root,"data","inventory_excursions.csv"),excursions)
    comparison_csv(joinpath(root,"data","agent_comparison.csv"),agents)
    comparison_csv(joinpath(root,"data","matched_quote_comparison.csv"),matched_quote_rows(previous,revised,references))
    comparison_csv(joinpath(root,"data","exchange_comparison.csv"),
        [exchange_comparison_row(previous,"previous"),exchange_comparison_row(revised,"mandatory")])
    comparison_figures(root,previous,revised,references)
    open(joinpath(root,"comparison.md"),"w") do io
        println(io,"# Mandatory specialist quoting: paired baseline comparison\n")
        println(io,"Both runs use the same frozen baseline configuration: ",revised["periods"],
            " public intervals, decisions/closes at 0:T, seed ",revised["seed"],
            ", ",size(references,1)," specialists, inventory bound 200, desired quantity 10 per side, horizon 10, and random latency.")
        println(io,"\nThe user authorized reducing the comparison to one cointegrated pair and edited the baseline log-growth input to 0.03. The frozen config captures that current setup, retaining pair_a and all three common factors. Both policies are rerun on this identical setup; their only policy difference is the requested quoting revision. The earlier four-asset run at log_growth=0.0769 is retained separately and is not used as the control in these tables.")
        println(io,"\nConfig SHA256: `",revised["config_hash"],"`.\n\nCommon reference/flow input SHA256: `",revised["input_hash"],"`.")
        println(io,"\nContinuation implementation version: ",previous["cache_version"]," → ",revised["cache_version"],". Both processes initialize their caches afresh.")
        println(io,"\n## Inventory and executable availability\n")
        println(io,"All entries below are **previous → mandatory**. Near-limit means |q| ≥ 95% of the unchanged limit. Fractions and excursion lengths use every public close. An excursion is a same-side uninterrupted sequence of qualifying closes; its length counts closes. Exact elapsed spans and endpoint censoring are provided in the excursion CSV. Intratick departures/reentries are not inferred.")
        println(io,"\nObserved excursion duration runs from the first qualifying close to the first observed exit, or to T for a right-censored episode. Censored durations are lower bounds. One public tick is one minute in this configuration. The CSV includes both these durations and consecutive-close counts.")
        println(io,"\n| Asset | Mean absolute q | RMS q | At limit % | Near limit % | Longest observed at-limit duration (ticks) | Public two-sided % |")
        println(io,"|---|---:|---:|---:|---:|---:|---:|")
        n=size(references,1)
        for asset in 1:n
            old,new=assets[asset],assets[n+asset]
            pair(name;scale=1)=display_number(scale*getproperty(old,name))*" → "*display_number(scale*getproperty(new,name))
            println(io,"| ",asset," | ",pair(:mean_absolute_inventory)," | ",pair(:rms_inventory)," | ",
                pair(:at_limit_fraction;scale=100)," | ",pair(:near_limit_fraction_95;scale=100)," | ",
                old.longest_observed_limit_duration_ticks," → ",new.longest_observed_limit_duration_ticks," | ",pair(:public_two_sided_fraction;scale=100)," |")
        end
        println(io,"\n## Desired quotes and performance\n")
        println(io,"| Asset | Mean desired reservation − reference | Mean desired spread | Mean public spread | Desired two-sided % |")
        println(io,"|---|---:|---:|---:|---:|")
        for asset in 1:n
            old,new=assets[asset],assets[n+asset]
            pair(name;scale=1)=display_number(scale*getproperty(old,name))*" → "*display_number(scale*getproperty(new,name))
            println(io,"| ",asset," | ",pair(:mean_reservation_minus_reference)," | ",pair(:mean_desired_spread)," | ",
                pair(:mean_public_spread)," | ",pair(:desired_two_sided_fraction;scale=100)," |")
        end
        println(io,"\nReservation is (desired bid + desired ask)/2 and spread is ask − bid, evaluated only when both prices exist. These conditional means cover different ticks when availability differs. The matched-quote CSV compares the same two-sided timestamps. Reservation is an effective price summary, not a separate fitted state. Public BBOs include all actual resting liquidity; retained favorable orders can differ from the optimizer's desired prices. Missing sides remain gaps. The CSV also contains reservation RMSE, spread quantiles, negative margins, grid-boundary flags and threshold conflicts.")
        println(io,"\n| Agent | Individual fills | Final marked P&L | Sharpe |")
        println(io,"|---|---:|---:|---:|")
        number=length(previous["agent_metrics"].ids)
        for i in 1:number
            old,new=agents[i],agents[number+i]
            println(io,"| ",old.agent," | ",old.trades," → ",new.trades," | ",display_number(old.final_pnl)," → ",
                display_number(new.final_pnl)," | ",display_number(old.sharpe;digits=6)," → ",display_number(new.sharpe;digits=6)," |")
        end
        println(io,"\nP&L includes all recorded fees and open inventory marked to the same reference path. Sharpe is mean net P&L change per public close / sample standard deviation, risk-free rate zero, unannualized, using the established reporter. Zero-variance Sharpe is undefined (N/A). One fill counts once for each participating agent.")
        println(io,"\n## Observed economic and numerical problems\n")
        println(io,"The additional liquidity comes with material trading losses. Total venue fees rise from ",
            display_number(exchange_comparison_row(previous,"previous").venue_fees)," to ",
            display_number(exchange_comparison_row(revised,"mandatory").venue_fees),
            ". Per-agent fees and P&L before fees are included in the agent CSV; losses are not attributed entirely to fees.")
        matched=matched_quote_rows(previous,revised,references)
        for row in revised_assets
            old=only(r for r in assets if r.case=="previous" && r.asset==row.asset)
            matched_old=only(r for r in matched if r.case=="previous" && r.asset==row.asset && r.price_concept===:public)
            matched_new=only(r for r in matched if r.case=="mandatory" && r.asset==row.asset && r.price_concept===:public)
            println(io,"\n- Asset ",row.asset,": mean signed inventory ",display_number(row.mean_inventory),
                ", terminal inventory ",display_number(row.final_inventory),". Mean absolute inventory changes ",
                display_number(old.mean_absolute_inventory)," → ",display_number(row.mean_absolute_inventory),
                ". Large short inventories persist despite the shorter exact-limit excursions.")
            println(io,"- Asset ",row.asset,": desired reservation exceeds the reference by ",
                display_number(row.mean_reservation_minus_reference)," on average; public-midpoint RMSE is ",
                display_number(row.public_midpoint_rmse),". On the same ",matched_new.matched_observations,
                " two-sided timestamps, public RMSE changes ",display_number(matched_old.midpoint_rmse),
                " → ",display_number(matched_new.midpoint_rmse),". The pricing divergence remains after matching timestamps.")
            println(io,"- Asset ",row.asset,": median desired spread ",display_number(row.median_desired_spread),
                "; ",display_number(100row.desired_spread_below_maker_fee_fraction),
                "% of two-sided desired spreads are below the same-size maker buy/sell fee benchmark fm*(bid+ask). ",
                "That benchmark is a reporting calculation, not a paired execution guarantee or an added trading constraint.")
        end
        println(io,"\nExecution probabilities remain anchored to the public midpoint, and favorable GTC retention can preserve displaced prices. The reduced continuation assumes future public midpoint M≈hypothetical reference S; the actual persistent exchange exhibits a large, long-lived M−S gap. That observation exposes a limitation of the continuation approximation. The precise contributions of these mechanisms and the finite price grid to the drift require separate analysis. Zero endpoint flags do not establish convergence of the full ten-step solution. No forecast/filter change, holding penalty, capital adjustment, fee change or calibration change was applied to suppress these outcomes.")
        println(io,"\n## Validation and remaining limitations\n")
        println(io,"The revised full run has zero missing desired quotes on inventory-feasible sides and zero desired quotes on inventory-blocked sides. Continuation/root negative-value tests and direct multi-stage enumeration are separate from this realized-path check.")
        println(io,"\nThe previous/revised latency-rank CSVs have identical SHA256 hashes: `",rank_hash,
            "`. Full regression output is retained in [regression_tests.txt](regression_tests.txt), and the independent saved-control execution replay is recorded in [execution_replay.txt](execution_replay.txt). The replay checks the final external-queue refinement's noninterference on this baseline; separate one-sided-book tests exercise that refinement's active branch.")
        for row in revised_assets
            println(io,"\n- Asset ",row.asset,": bid/ask threshold conflicts ",row.bid_threshold_conflicts,"/",row.ask_threshold_conflicts,
                "; negative selected bid/ask margins ",row.negative_selected_bid_marginals,"/",row.negative_selected_ask_marginals,
                "; unresolved quote-grid endpoint fraction ",display_number(100row.quote_grid_boundary_fraction),"%.")
        end
        println(io,"\nMandatory desired liquidity is checked at the frozen decision cutoff. Fills and stale admissions later in the public tick can exhaust a side before the next cutoff. No unrequested intratick replanning/replenishment or guarantee of continuous executable availability was introduced.")
        println(io,"\nThe subjective static-queue approximation still excludes depletion/replenishment, informed adverse selection and complete persistent-order control. At the threshold fallback a compulsory quote may have insufficient estimated execution probability. Finite grids, negative expected incremental utilities, inventory persistence, and any wide/shifted quotes remain economic/numerical outcomes, not silently corrected by a holding penalty or a changed calibration.")
        println(io,"\nInitialization/simulation seconds: previous ",display_number(previous["initialization_seconds"]),"/",display_number(previous["simulation_seconds"]),
            "; mandatory ",display_number(revised["initialization_seconds"]),"/",display_number(revised["simulation_seconds"]),
            ". These include first-use compilation and diagnostic collection and are descriptive timings, not an isolated speed benchmark.")
        println(io,"\nFigures: [inventory](figures/inventory_trajectories.png), [desired quotes](figures/desired_quote_comparison.png), ",
            "[executable quotes](figures/executable_quote_comparison.png), [agent performance](figures/agent_performance_comparison.png). ",
            "Full standard outputs and cutoff-price CSVs are retained separately under `previous/` and `revised/`.")
    end
    println("Comparison written to ",joinpath(root,"comparison.md"))
end

if abspath(PROGRAM_FILE)==@__FILE__
    compare_mandatory_quotes(abspath(length(ARGS)>=1 ? ARGS[1] : joinpath(@__DIR__,"..","outputs","mandatory_quoting_comparison","one_pair")),
        abspath(length(ARGS)>=2 ? ARGS[2] : joinpath(@__DIR__,"..",".cache","mandatory_quoting","one_pair","common_inputs.bin")))
end
