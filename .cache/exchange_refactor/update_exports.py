from pathlib import Path
p=Path('scripts/write_outputs.jl');s=p.read_text(encoding='utf-8-sig')
s=s.replace('reporting_horizon_label, time_metadata, write_configuration_metadata','reporting_horizon_label, time_metadata, write_configuration_metadata, valid_midpoint, closing_spread_series, comparison_metrics')
s=s.replace('midpoint(quote_record) = (quote_record.bid + quote_record.ask) / 2','midpoint(quote_record) = valid_midpoint(quote_record)')
s=s.replace('write_row(io, "time", "asset", "bid", "ask")','write_row(io, "time", "asset", "executable_bid", "executable_ask", "bid_quantity", "ask_quantity", "bid_available", "ask_available", "indicative_midpoint", "indication_boundary_adjusted")')
s=s.replace('write_row(io, observation.time, asset, quote_record.bid, quote_record.ask)','''column = observation.time + 1
                write_row(io, observation.time, asset, quote_record.bid, quote_record.ask, run.bid_quantities[asset,column],
                    run.ask_quantities[asset,column], isfinite(quote_record.bid), isfinite(quote_record.ask),
                    run.indicative_midpoints[asset,column], run.indication_boundary_adjusted[asset,column])''')
a=s.index('function closing_spread(run, parameters, pair)')
b=s.index('\n# Record the seed',a)
s=s[:a]+'''function closing_spread(run, parameters, pair)
    return closing_spread_series(run, parameters, pair)
end

# Indicative and executable errors remain distinct, with one finite-observation convention.
function write_error_statistics(outdir, config, path, run)
    metrics = comparison_metrics(config, path, run)
    open(joinpath(outdir, "price_and_inventory_diagnostics.csv"), "w") do io
        write_row(io, "asset", "indicative_midpoint_rmse", "executable_midpoint_rmse", "mean_inventory", "max_abs_inventory", "mean_abs_inventory_change", "at_effective_limit_periods", "effective_limit")
        for (asset, dealer) in enumerate(config.dealers)
            inventory = run.dealer_inventory[asset,:]
            changes = abs.(diff(inventory))
            effective_limit = FinalProject.tick_count(dealer.limit, config.quantity_tick) * config.quantity_tick
            write_row(io, asset, metrics.price_by_asset[asset], metrics.executable_by_asset[asset],
                sum(inventory)/length(inventory), maximum(abs,inventory), isempty(changes) ? "" : sum(changes)/length(changes),
                count(q -> abs(q) == effective_limit,inventory), effective_limit)
        end
    end
    open(joinpath(outdir,"spread_diagnostics.csv"),"w") do io
        write_row(io,"pair","indicative_log_spread_rmse")
        for index in eachindex(config.pairs)
            write_row(io,index,metrics.spread_by_pair[index])
        end
    end
end
'''+s[b:]
s=s.replace('println(io, "Fees use absolute fill notional, rounded down to the book price tick.")','println(io, "Fees use full-precision proportional notional; maker/taker roles are assigned per fill.")')
s=s.replace('println(io, "\\nBaseline market without arbitrageur activity")','''println(io, "\\nImplemented participants and fixed planned-message totals")
        for policy in run.policies
            println(io, policy.id, " = ", policy.policy, "; messages = ", policy.messages)
        end
        println(io, "Trading-flow root seed = ", run.continuation.flow.root_seed)
        println(io, "Trading-flow controlled input = ", run.continuation.flow.controlled)
        println(io, "Terminal live orders/requests = ", length(run.terminal_orders))
        println(io, "Metrics use indicative closes; executable BBO missingness is exported separately.")''')
s=s.replace('println(io, "Total fills = ", length(run.fills))','println(io, "Total fills = ", run.fill_count)')
s=s.replace('println(io, "\\nThe diagnostics compare closing midpoints and spreads to simulated reference values.")','println(io, "\\nThe diagnostics compare indicated midpoints/spreads to references; executable comparisons omit missing BBOs.")')
s=s.replace('        plot!(price_panel, sample_plot_series(times, [quote_record.ask for quote_record in quotes], budget)...; label = "Ask", color = :darkorange)','''        plot!(price_panel, sample_plot_series(times, [quote_record.ask for quote_record in quotes], budget)...; label = "Executable ask", color = :darkorange)
        plot!(price_panel, sample_plot_series(times, view(run.indicative_midpoints,asset,:), budget)...; label = "Indicative close", color = :green, linestyle = :dash)''')
s=s.replace('label = "Bid", color', 'label = "Executable bid", color')
s=s.replace('label = "Closing midpoint spread", color', 'label = "Indicative closing spread", color')
s=s.replace('"quoted_log_spread",','"indicative_log_spread",')
# Terminal outstanding instructions are exported without canceling or forcing an execution.
a=s.index('\nend\n\n# Compute the quoted log-price spread',s.index('function write_private_trading'))
s=s[:a]+'''
    open(joinpath(outdir,"orders_terminal.csv"),"w") do io
        write_row(io,"order_id","owner","asset","side","kind","price","remaining_ticks","arrival_tick","rank","sequence","expiry")
        for order in run.terminal_orders
            write_row(io,order.id,order.owner,order.asset,order.side,order.kind,isnothing(order.price) ? "" : order.price,
                order.remaining_ticks,order.arrival_tick,order.rank,order.sequence,order.expiry)
        end
    end
    open(joinpath(outdir,"account_constraints_terminal.csv"),"w") do io
        write_row(io,"account","limit",("buy_commitment_$asset" for asset in 1:n_assets)...,("sell_commitment_$asset" for asset in 1:n_assets)...)
        for account in run.accounts
            write_row(io,account.id,isnothing(account.limit) ? "unlimited" : account.limit,account.outstanding_buys...,account.outstanding_sells...)
        end
    end'''+s[a:]
p.write_text(s,encoding='utf-8')
p=Path('scripts/run_sensitivity.jl');s=p.read_text(encoding='utf-8-sig')
a=s.index('function sweep_diagnostics(');b=s.index('\n# Run the full grid',a)
s=s[:a]+'''function sweep_diagnostics(config, path, result)
    metrics = FinalProject.comparison_metrics(config,path,result)
    return metrics.price_rmse, metrics.spread_rmse, metrics.reference_spread_sd
end
'''+s[b:]
s=s.replace('"midpoint_rmse", "log_spread_rmse", "reference_spread_sd"','"indicative_midpoint_rmse", "indicative_log_spread_rmse", "reference_spread_sd", "reference_cache_reused"')
s=s.replace('            draws = draw_primitives(Xoshiro(config.seed), config)  # Same seed across cases unless varied.\n            path = reference_path(config, draws)\n            result = simulate(config, path, draws)', '''            reference = prepare_reference_data(config)  # Effective-DGP identity reuses compatible agent/exchange cases.
            path = reference.dataset.path
            flow = draw_trading_inputs(config)
            result = simulate(config,path,flow)''')
s=s.replace('price_rmse, spread_rmse, reference_sd)','price_rmse, spread_rmse, reference_sd, reference.reused)')
p.write_text(s,encoding='utf-8')
p=Path('final_project.jl');s=p.read_text(encoding='utf-8-sig')
a=s.index('# The run has one set of primitive draws')
b=s.index('println("Running agents and exchange...")',a)
s=s[:a]+'''# Reference data are cached separately from run outputs; fine generation buffers stay inside preparation.
println("Preparing reference data...")
flush(stdout)
path_seconds = @elapsed reference = prepare_reference_data(config; retain_trace = config.output.write_substep_csv)
path = reference.dataset.path
println(reference.reused ? "Reused compatible reference data in " : "Generated reference data in ", round(path_seconds;digits=3), " seconds.")
println("Preparing trading-flow inputs...")
flush(stdout)
flow_seconds = @elapsed flow = draw_trading_inputs(config)
println("Prepared compact flow inputs in ", round(flow_seconds;digits=3), " seconds.")
'''+s[b:]
s=s.replace('simulate(config, path, draws)', 'simulate(config, path, flow)')
p.write_text(s,encoding='utf-8')
