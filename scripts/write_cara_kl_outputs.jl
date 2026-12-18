# These figures and tables evaluate completed runs; latent marks never enter a policy.
function write_research_rows(file,rows)
    open(file,"w") do io
        isempty(rows) && return
        names=keys(first(rows));write_row(io,string.(names)...)
        for row in rows
            write_row(io,(getproperty(row,name) for name in names)...)
        end
    end
end
function write_cara_kl_outputs(data_dir,figure_dir,config,path,run)
    summary=FinalProject.research_performance(run,path,config)
    for name in keys(summary)
        write_research_rows(joinpath(data_dir,"research_$(name).csv"),getproperty(summary,name))
    end
    arb=FinalProject.arbitrageur_realizations(run);dealers=FinalProject.dealer_realizations(run)
    write_research_rows(joinpath(data_dir,"arbitrageur_realizations.csv"),arb)
    write_research_rows(joinpath(data_dir,"dealer_realizations.csv"),dealers)
    discovery=NamedTuple[];spreads=NamedTuple[]
    for column in axes(run.closing_quotes,2),asset in axes(run.closing_quotes,1)
        midpoint=FinalProject.valid_midpoint(run.closing_quotes[asset,column])
        latent=path.reference_prices[asset,column]
        push!(discovery,(time=column-1,asset=asset,public_midpoint=midpoint,latent_price=latent,
            public_log_price=log(midpoint),latent_log_price=log(latent),log_price_error=log(midpoint)-log(latent)))
    end
    for (i,pair) in enumerate(config.pairs),column in axes(run.closing_quotes,2)
        a=2i-1
        spread=FinalProject.valid_log_spread(FinalProject.valid_midpoint(run.closing_quotes[a,column]),
            FinalProject.valid_midpoint(run.closing_quotes[a+1,column]),pair.hedge_ratio)
        push!(spreads,(time=column-1,pair=pair.id,public_spread=spread,latent_spread=path.spreads[i,column],
            spread_error=spread-path.spreads[i,column]))
    end
    write_research_rows(joinpath(data_dir,"market_price_discovery.csv"),discovery)
    write_research_rows(joinpath(data_dir,"market_spread_discovery.csv"),spreads)
    if !isempty(arb)
        t=[r.time for r in arb]
        inventory=plot(t,[r.closing_inventory_1 for r in arb];label="Actual leg 1",title="Arbitrageur inventory",xlabel="Tick")
        plot!(inventory,t,[r.closing_inventory_2 for r in arb];label="Actual leg 2")
        plot!(inventory,t,[r.target_1 for r in arb];label="Target leg 1",linestyle=:dash)
        plot!(inventory,t,[r.target_2 for r in arb];label="Target leg 2",linestyle=:dash)
        exposure=plot(t,[r.closing_residual_exposure for r in arb];label="Residual monetary exposure",title="Hedge execution",xlabel="Tick")
        belief=plot(t,[r.theta_1 for r in arb];label="theta 1",title="Causal KL estimates",xlabel="Tick")
        plot!(belief,t,[r.theta_2 for r in arb];label="theta 2")
        residual=plot(t,[r.fixed_point_error_bound for r in arb];label="Residual / (1-beta)",title="Numerical error bound",xlabel="Tick")
        savefig(plot(inventory,exposure,belief,residual;layout=(2,2),size=(1500,1000)),joinpath(figure_dir,"arbitrageur_diagnostics.png"))
    end
    if !isempty(dealers)
        panels=Any[]
        for asset in eachindex(config.dealers)
            rows=filter(r->r.asset==asset,dealers);isempty(rows)&&continue
            panel=plot([r.time for r in rows],[r.predicted_model_inventory_change for r in rows];label="Predicted model delta",title="Asset $asset",xlabel="Tick")
            plot!(panel,[r.time for r in rows],[r.actual_inventory_change for r in rows];label="Actual delta")
            push!(panels,panel)
        end
        isempty(panels)||savefig(plot(panels...;layout=(length(panels),1),size=(1200,400length(panels))),joinpath(figure_dir,"specialist_execution_diagnostics.png"))
    end
    return nothing
end
