# GR can save the figures without opening a window.
ENV["GKSwstype"] = "100"
using Plots
using .FinalProject: first_asset, hedge_ratio, time_index, aligned_tick_integrated_variance, asset_variance_rates,
    sample_plot_series, variance_contribution_series, reporting_rate, reporting_stddev,
    reporting_horizon_label, time_metadata, write_configuration_metadata, valid_midpoint, closing_spread_series, comparison_metrics
include(joinpath(@__DIR__,"write_performance_figures.jl"))
include(joinpath(@__DIR__,"write_cara_kl_outputs.jl"))

# Print numbers directly; only textual fields need CSV escaping and temporary strings.
function write_csv_field(io, value)
    if value isa Real
        print(io, value)
        return
    end
    field = string(value)
    if occursin(r"[,\r\n\"]", field)
        print(io, '\"', replace(field, "\"" => "\"\""), '\"')
    else
        print(io, field)
    end
    return
end

# Stream each row to its destination without allocating an intermediate row string.
function write_row(io, values...)
    for index in eachindex(values)
        index > 1 && write(io, ',')
        write_csv_field(io, values[index])
    end
    write(io, '\n')
    return
end

# Write the public closing prices, including dealer indications for empty book sides.
function write_public_quotes(outdir, run)
    open(joinpath(outdir, "public_quotes.csv"), "w") do io
        write_row(io, "time", "asset", "executable_bid", "executable_ask", "bid_quantity", "ask_quantity", "bid_available", "ask_available", "indicative_midpoint", "indication_boundary_adjusted")
        for observation in run.observations
            for (asset, quote_record) in enumerate(observation.quotes)
                column = observation.time + 1
                write_row(io, observation.time, asset, quote_record.bid, quote_record.ask, run.bid_quantities[asset,column],
                    run.ask_quantities[asset,column], isfinite(quote_record.bid), isfinite(quote_record.ask),
                    run.indicative_midpoints[asset,column], run.indication_boundary_adjusted[asset,column])
            end
        end
    end
end

# Write public reference states with log units and variance quantities named explicitly.
function write_diagnostics(outdir, config, path, run; write_substeps::Bool = config.output.write_substep_csv)
    quoted_spreads = [closing_spread_series(run, pair, index) for (index, pair) in enumerate(config.pairs)]
    open(joinpath(outdir, "reference_prices.csv"), "w") do io
        write_row(io, "time", "asset", "reference_price", "log_reference_price", "diffusion_log_variance_rate",
            "jump_log_variance_rate", "total_log_variance_rate", "price_diffusion_variance_rate",
            "diffusion_log_variance_rate_per_horizon", "jump_log_variance_rate_per_horizon",
            "total_log_variance_rate_per_horizon", "price_diffusion_variance_rate_per_horizon")
        for time in simulation_timestamps(path), asset in axes(path.reference_prices, 1)
            column = time_index(time)
            rates = asset_variance_rates(path, config, asset, time)
            write_row(io, time, asset, path.reference_prices[asset, column], path.asset_log_prices[asset, column],
                rates.diffusion_log_variance_rate, rates.jump_log_variance_rate,
                rates.total_log_variance_rate, rates.price_diffusion_variance_rate,
                reporting_rate(rates.diffusion_log_variance_rate, config), reporting_rate(rates.jump_log_variance_rate, config),
                reporting_rate(rates.total_log_variance_rate, config), reporting_rate(rates.price_diffusion_variance_rate, config))
        end
    end
    open(joinpath(outdir, "market_reference.csv"), "w") do io
        write_row(io, "time", "market_price", "market_log_price", "diffusion_variance_rate", "jump_variance_rate", "total_variance_rate",
            "conditional_diffusion_iv", "numerical_diffusion_iv", "realized_jump_variation", "net_jump_return",
            "diffusion_variance_rate_per_horizon", "jump_variance_rate_per_horizon", "total_variance_rate_per_horizon")
        for time in simulation_timestamps(path)
            column = time_index(time)
            iv = sum(factor.weight^2 * path.factor_integrated_variance[index, column]
                for (index, factor) in enumerate(config.fundamentals.factors))
            write_row(io, time, path.market_prices[column], path.market_log_prices[column],
                path.market_diffusion_variance[column], path.jump_variance_rate,
                path.market_diffusion_variance[column] + path.jump_variance_rate, path.market_conditional_iv[column],
                iv, path.jump_variation[column], path.market_jump_returns[column],
                reporting_rate(path.market_diffusion_variance[column], config), reporting_rate(path.jump_variance_rate, config),
                reporting_rate(path.market_diffusion_variance[column] + path.jump_variance_rate, config))
        end
    end
    open(joinpath(outdir, "factor_variance.csv"), "w") do io
        write_row(io, "time", "factor", "factor_level", "instantaneous_variance", "conditional_integrated_variance",
            "numerical_integrated_variance", "continuous_innovation", "variance_brownian", "instantaneous_variance_per_horizon")
        for time in simulation_timestamps(path), (factor, spec) in enumerate(config.fundamentals.factors)
            column = time_index(time)
            write_row(io, time, spec.id, path.factor_levels[factor, column], path.factor_variances[factor, column],
                path.factor_conditional_iv[factor, column], path.factor_integrated_variance[factor, column],
                path.continuous_innovations[factor, column], path.variance_brownian[factor, column],
                reporting_rate(path.factor_variances[factor, column], config))
        end
    end
    open(joinpath(outdir, "pair_spreads.csv"), "w") do io
        write_row(io, "time", "pair", "hedge_ratio", "reference_log_spread", "spread_target", "gap", "indicative_log_spread",
            "diffusion_log_variance_rate", "diffusion_log_variance_rate_per_horizon")
        for time in simulation_timestamps(path), (pair, spec) in enumerate(config.pairs)
            column = time_index(time)
            write_row(io, time, spec.id, spec.hedge_ratio, path.spreads[pair, column],
                path.spread_targets[pair, column], path.gaps[pair, column], quoted_spreads[pair][column],
                path.spread_diffusion_variance[pair, column], reporting_rate(path.spread_diffusion_variance[pair, column], config))
        end
    end
    open(joinpath(outdir, "dealer_inventory.csv"), "w") do io
        write_row(io, "time", "asset", "dealer_inventory")
        for time in simulation_timestamps(path), asset in eachindex(config.dealers)
            write_row(io, time, asset, run.dealer_inventory[asset, time_index(time)])
        end
    end
    write_event_diagnostics(outdir, config, path)
    write_substeps && write_substep_diagnostics(outdir, config, path)
end

# Persist the shared event metadata and each pair's exact pre/post retention accounting.
function write_event_diagnostics(outdir, config, path)
    open(joinpath(outdir, "market_events.csv"), "w") do io
        write_row(io, "event_id", "event_time", "sign", "poisson_magnitude", "signed_log_mark", "squared_mark")
        for event in path.events
            write_row(io, event.id, event.time, event.sign, event.magnitude, event.mark, event.mark^2)
        end
    end
    open(joinpath(outdir, "retention_events.csv"), "w") do io
        write_row(io, "event_id", "event_time", "pair", "retained", "spread_before", "spread_after",
            "target_before", "target_after", "gap_before", "gap_after", "asset_1_log_before", "asset_1_log_after",
            "asset_2_log_before", "asset_2_log_after")
        for (event_index, record) in enumerate(path.event_records), (pair, spec) in enumerate(config.pairs)
            write_row(io, record.event.id, record.event.time, spec.id, path.retention_marks[pair, event_index],
                record.spread_before[pair], record.spread_after[pair], record.target_before[pair],
                record.target_after[pair], record.gap_before[pair], record.gap_after[pair],
                record.asset_logs_before[first_asset(pair)], record.asset_logs_after[first_asset(pair)],
                record.asset_logs_before[first_asset(pair) + 1], record.asset_logs_after[first_asset(pair) + 1])
        end
    end
end

# Record substep variance contributions and pair identities on the actual common mesh.
function write_substep_diagnostics(outdir, config, path)
    trace = path.trace
    isnothing(trace) && throw(ArgumentError("substep CSVs require reference_path(config, draws; retain_trace = true)"))
    open(joinpath(outdir, "variance_substeps.csv"), "w") do io
        write_row(io, "time", "factor", "variance", "baseline", "alpha_C_squared", "eta_Q", "zeta_B_squared", "C", "B", "Q",
            "variance_per_horizon", "baseline_per_horizon", "alpha_C_squared_per_horizon", "eta_Q_per_horizon", "zeta_B_squared_per_horizon")
        for point in eachindex(trace.times), (factor, spec) in enumerate(config.fundamentals.factors)
            write_row(io, trace.times[point], spec.id, trace.factor_variances[factor, point],
                trace.variance_baseline[factor, point], trace.continuous_feedback[factor, point],
                trace.jump_feedback[factor, point], trace.brownian_feedback[factor, point],
                trace.continuous_innovations[factor, point], trace.variance_brownian[factor, point], trace.jump_variation[point],
                reporting_rate(trace.factor_variances[factor, point], config), reporting_rate(trace.variance_baseline[factor, point], config),
                reporting_rate(trace.continuous_feedback[factor, point], config), reporting_rate(trace.jump_feedback[factor, point], config),
                reporting_rate(trace.brownian_feedback[factor, point], config))
        end
    end
    open(joinpath(outdir, "pair_substeps.csv"), "w") do io
        write_row(io, "time", "pair", "market_log_price", "asset_1_log_price", "asset_2_log_price", "target", "gap")
        for point in eachindex(trace.times), (pair, spec) in enumerate(config.pairs)
            asset = first_asset(pair)
            write_row(io, trace.times[point], spec.id, trace.market_log_prices[point],
                trace.asset_log_prices[asset, point], trace.asset_log_prices[asset + 1, point],
                trace.spread_targets[pair, point], trace.gaps[pair, point])
        end
    end
end

# Save the rank assignments, fill ledger, and final balances for checking trades and fees.
function write_private_trading(outdir, run, n_assets)
    open(joinpath(outdir, "latency_ranks.csv"), "w") do io
        write_row(io, "time", "asset", "rank", "agent", "group")
        history = run.latency_history
        for time in simulation_timestamps(run), (asset,participants) in enumerate(history.roster)
            column = history.fixed ? 1 : time + 1
            for (row,participant) in enumerate(participants)
                write_row(io,time,asset,history.ranks[asset][row,column],first(participant),last(participant))
            end
        end
    end

    open(joinpath(outdir, "fill_ledger.csv"), "w") do io
        write_row(io, "time", "asset", "incoming_side", "quantity", "price", "buyer", "seller",
            "buyer_fee", "seller_fee", "buyer_inventory_before", "buyer_inventory_after",
            "seller_inventory_before", "seller_inventory_after", "execution_rank", "taker_order_id", "maker_order_id")
        for fill in run.fills
            write_row(io, fill.time, fill.asset, fill.side, fill.quantity, fill.price,
                fill.buyer, fill.seller, fill.buyer_fee, fill.seller_fee, fill.buyer_before,
                fill.buyer_after, fill.seller_before, fill.seller_after, fill.rank, fill.taker_order_id, fill.maker_order_id)
        end
    end

    # Use one column per asset so we can compare customer holdings with dealer holdings.
    open(joinpath(outdir, "accounts_terminal.csv"), "w") do io
        write_row(io, "account", "cash", ("asset_$asset" for asset in 1:n_assets)...)
        for account in run.accounts
            write_row(io, account.id, account.cash, account.inventory...)
        end
    end
    open(joinpath(outdir,"orders_terminal.csv"),"w") do io
        write_row(io,"order_id","owner","asset","side","kind","price","remaining_ticks","arrival_tick","rank","sequence","resting_priority","expiry","lifetime")
        for order in run.terminal_orders
            write_row(io,order.id,order.owner,order.asset,order.side,order.kind,isnothing(order.price) ? "" : order.price,
                order.remaining_ticks,order.arrival_tick,order.rank,order.sequence,order.resting_priority,order.expiry,order.lifetime)
        end
    end
    open(joinpath(outdir,"account_constraints_terminal.csv"),"w") do io
        write_row(io,"account","limit",("buy_commitment_$asset" for asset in 1:n_assets)...,("sell_commitment_$asset" for asset in 1:n_assets)...)
        for account in run.accounts
            write_row(io,account.id,isnothing(account.limit) ? "unlimited" : account.limit,account.outstanding_buys...,account.outstanding_sells...)
        end
    end
end

# Bounded policy diagnostics and FIFO P&L attribution are inspection outputs, never trading inputs.
function write_policy_research(outdir,run,path)
    records=run.continuation.diagnostics
    orders=FinalProject.informed_order_diagnostics(run)
    by_id=Dict(row.order_id=>row for row in orders if row.order_id>0)
    lots=[merge(row,(entry_event_id=haskey(by_id,row.entry_order_id) ? by_id[row.entry_order_id].event_id : 0,
        entry_event_time=haskey(by_id,row.entry_order_id) ? by_id[row.entry_order_id].event_time : NaN,
        entry_signal_price=haskey(by_id,row.entry_order_id) ? by_id[row.entry_order_id].signal_price : NaN))
        for row in FinalProject.informed_pnl_decomposition(run.fills,path.reference_prices)]
    for (filename,rows) in (("dealer_decisions.csv",records.dealers),("dealer_order_retention.csv",records.dealer_orders),
                          ("informed_decisions.csv",records.informed),("informed_orders.csv",orders),
                          ("informed_pnl_decomposition.csv",lots),("arbitrageur_decisions.csv",records.arbitrageur),
                          ("liquidity_valuations.csv",records.liquidity),("agent_closing_states.csv",records.closing))
        open(joinpath(outdir,filename),"w") do io
            isempty(rows) && return
            names=keys(first(rows))
            write_row(io,string.(names)...)
            for row in rows
                write_row(io,(getproperty(row,name) for name in names)...)
            end
        end
    end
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

# Record the seed, Julia version, and totals used to identify this run.
function write_summary(outdir, config, path, run)
    open(joinpath(outdir, "summary.txt"), "w") do io
        println(io, "ECON 5010 market simulation\n")
        println(io, "Julia ", VERSION, "\nRandom seed ", config.seed)
        println(io, "The complete experiment configuration is in config.toml.")
        println(io, "Model = project-specific jump-aware GARCH-Ito extension")
        println(io, "RNG = named FNV-1a-64 seeds, Xoshiro, independent Brownian streams")
        println(io, "Primitive root seed = ", path.primitive_seed)
        println(io, "Maximum numerical substep = ", config.fundamentals.max_substep, " tick")
        println(io, "Public times = 0 through ", config.periods, ", one tick per decision")
        units = time_metadata(config)
        println(io, "Source parameter horizon = ", config.time.parameter_horizon_ticks, " ticks")
        println(io, "Reporting horizon = ", reporting_horizon_label(config))
        println(io, "Actual regular mesh spacing = ", units["regular_substep_ticks"], " ticks; events may split it further.")
        if units["physical_tick_specified"]
            println(io, "Public tick duration = ", units["tick_duration_seconds"], " seconds")
            println(io, "Elapsed duration = ", units["elapsed_ticks"], " ticks = ", units["elapsed_seconds"], " seconds")
            println(io, "Actual regular mesh spacing = ", units["regular_substep_seconds"], " seconds")
        end
        println(io, "Resolved per-tick parameters and inferred v0 are in resolved_config.toml; units are in unit_metadata.toml.")
        println(io, units["convention"])
        println(io, "Plots version = ", Base.pkgversion(Plots))
        println(io, "Maker fee rate = ", config.exchange_fees.maker_rate)
        println(io, "Taker fee rate = ", config.exchange_fees.taker_rate)
        println(io, "Fees use full-precision proportional notional; maker/taker roles are assigned per fill.")
        println(io, "Full substep CSV export = ", config.output.write_substep_csv)
        println(io, "Full substep trace retained = ", !isnothing(path.trace))
        println(io, "Display point budget per line = ", config.output.plot_max_points)
        if !config.output.write_substep_csv
            for filename in ("variance_substeps.csv", "pair_substeps.csv")
                relative_path = joinpath("data", filename)
                isfile(joinpath(outdir, relative_path)) && println(io, relative_path, " was not updated; it is from an earlier run.")
            end
        end
        println(io, "Nonzero market events = ", count(event -> !iszero(event.mark), path.events))
        println(io, "Retained nonzero pair events = ", sum(count(identity, view(path.retention_marks, :, index))
            for (index, event) in enumerate(path.events) if !iszero(event.mark); init = 0))
        println(io, "\nImplemented participants and fixed planned-message totals")
        for policy in run.policies
            println(io, policy.id, " = ", policy.policy, "; messages = ", policy.messages)
        end
        println(io, "Trading-flow root seed = ", run.continuation.flow.root_seed)
        println(io, "Trading-flow controlled input = ", run.continuation.flow.controlled)
        println(io, "Latency mode = ", config.latency.mode)
        println(io, "Latency RNG seed = ", something(config.latency.seed,run.continuation.flow.latency_seed))
        println(io, "Random mode redraws a uniform per-asset permutation at the beginning of each public tick; explicit asset overrides remain fixed.")
        println(io, "Actual per-tick ranks are recorded in data/latency_ranks.csv.")
        println(io, "Terminal live orders/requests = ", length(run.terminal_orders))
        println(io, "Metrics use indicative closes; executable BBO missingness is exported separately.")
        println(io, "Total fills = ", run.fill_count)
        println(io, "Venue fees at the last close = ", round(last(run.venue_cash); digits = 6))
        println(io, "\nThe diagnostics compare indicated midpoints/spreads to references; executable comparisons omit missing BBOs.")
        println(io, "Inventory variation and capacity hits can be read alongside these errors.")
    end
end

# Stack the plots into a figure with room for each panel's axes.
function save_panels(outdir, filename, panels)
    columns = min(2, length(panels))  # Use at most two panels across.
    rows = cld(length(panels), columns)  # Round up to make room for a partial last row.
    # Scale the image dimensions with the layout so individual panels stay readable.
    figure = plot(panels...; layout = (rows, columns), size = (650 * columns, 330 * rows),
        left_margin = 7 * Plots.mm, right_margin = 4 * Plots.mm,
        top_margin = 3 * Plots.mm, bottom_margin = 3 * Plots.mm)
    savefig(figure, joinpath(outdir, filename))
end

# Plot reference levels, log spreads and targets, variance diagnostics, and existing dealer holdings.
function write_figures(outdir, config, path, run)
    times = collect(simulation_timestamps(path))  # Use the market clock for every plot.
    budget = config.output.plot_max_points  # Only display density changes; calculations use all points.
    price_panels = Plots.Plot[]  # One reference-price and quote panel per asset
    spread_panels = Plots.Plot[]  # One spread panel per pair, followed by market volatility
    inventory_panels = Plots.Plot[]  # One inventory panel per specialist

    for asset in eachindex(config.dealers)
        quotes = run.closing_quotes[asset, :]  # Reported bid and ask at each close
        # Start with the reference path, then add the reported closing quotes.
        price_panel = plot(sample_plot_series(times, view(path.reference_prices, asset, :), budget)...; label = "Reference",
            color = :black, linewidth = 2, title = "Asset $asset", ylabel = "Price", xlabel = "Tick")
        plot!(price_panel, sample_plot_series(times, [quote_record.bid for quote_record in quotes], budget)...; label = "Executable bid", color = :steelblue)
        plot!(price_panel, sample_plot_series(times, [quote_record.ask for quote_record in quotes], budget)...; label = "Executable ask", color = :darkorange)
        plot!(price_panel, sample_plot_series(times, view(run.indicative_midpoints,asset,:), budget)...; label = "Indicative close", color = :green, linestyle = :dash)
        push!(price_panels, price_panel)

        # Plot signed dealer holdings with lines at the two inventory bounds.
        inventory_panel = plot(sample_plot_series(times, view(run.dealer_inventory, asset, :), budget)...; title = "Dealer $asset",
            xlabel = "Tick", ylabel = "Asset units", color = :steelblue, legend = false)
        # Plot the effective bound when the configured inventory limit lies between quantity ticks.
        limit = FinalProject.tick_count(config.dealers[asset].limit, config.quantity_tick) * config.quantity_tick
        hline!(inventory_panel, [-limit, limit]; color = :gray, linestyle = :dash)
        push!(inventory_panels, inventory_panel)
    end

    for (pair, parameters) in enumerate(config.pairs)
        # Add the quoted spread to the reference spread in the same units.
        spread_panel = plot(sample_plot_series(times, view(path.spreads, pair, :), budget)...; label = "Reference spread",
            color = :black, linewidth = 2, title = "Pair $pair", xlabel = "Tick", ylabel = "Log spread")
        plot!(spread_panel, sample_plot_series(times, closing_spread_series(run, parameters, pair), budget)...;
            label = "Indicative closing spread", color = :darkorange)
        target = view(path.spread_targets, pair, :)  # Equilibrium level used at each date
        plot!(spread_panel, sample_plot_series(times, target, budget)...; label = "Active target", color = :green, linestyle = :dash, seriestype = :steppost)
        retained = [record for (index, record) in enumerate(path.event_records)
            if path.retention_marks[pair, index] && !iszero(record.event.mark)]
        if !isempty(retained)
            scatter!(spread_panel, [record.event.time for record in retained],
                [record.target_after[pair] for record in retained]; label = "Retained shifts", markersize = 3)
        end
        push!(spread_panels, spread_panel)
    end

    # Show the volatility used for ordinary market innovations alongside the spread panels.
    horizon_label = reporting_horizon_label(config)
    # Separate the quantity and horizon so long physical labels fit a stacked panel.
    rate_label = "Log variance per\n" * horizon_label
    push!(spread_panels, plot(sample_plot_series(times, reporting_stddev(sqrt.(path.market_diffusion_variance), config), budget)...; color = :black,
        title = "Market diffusion standard deviation", xlabel = "Tick", ylabel = "Log std per sqrt(\n" * horizon_label * ")", legend = false))

    market_panel = plot(sample_plot_series(times, path.market_prices, budget)...; label = "Nontraded market", xlabel = "Tick", ylabel = "Reference price")
    nonzero_events = [record for record in path.event_records if !iszero(record.event.mark)]
    if !isempty(nonzero_events)
        scatter!(market_panel, [record.event.time for record in nonzero_events],
            [exp(record.market_after) for record in nonzero_events]; label = "Market jumps", markersize = 3)
    end
    save_panels(outdir, "market_reference.png", [market_panel])
    variance_panels = [plot(sample_plot_series(times, reporting_rate(view(path.factor_variances, factor, :), config), budget)...; label = "Instantaneous variance",
        title = spec.id, xlabel = "Tick", ylabel = rate_label)
        for (factor, spec) in enumerate(config.fundamentals.factors)]
    push!(variance_panels, plot(sample_plot_series(times, reporting_rate(path.market_diffusion_variance, config), budget)...; label = "Market diffusion variance", xlabel = "Tick", ylabel = rate_label))
    comparison = aligned_tick_integrated_variance(path, 1)
    push!(variance_panels, plot(sample_plot_series(comparison.ending_times, comparison.numerical, budget)...;
        label = "Numerical tick IV", xlabel = "Ending tick", ylabel = "Tick integrated log variance"))
    plot!(last(variance_panels), sample_plot_series(comparison.ending_times, comparison.conditional, budget)...;
        label = "Conditional IV at prior tick")
    save_panels(outdir, "factor_variances.png", variance_panels)
    components = variance_contribution_series(path, config, 1)
    contributions = plot(sample_plot_series(components.times, reporting_rate(components.baseline, config), budget)...; label = "Interpolation baseline", xlabel = "Tick", ylabel = rate_label)
    plot!(contributions, sample_plot_series(components.times, reporting_rate(components.continuous, config), budget)...; label = "alpha C squared")
    plot!(contributions, sample_plot_series(components.times, reporting_rate(components.jump, config), budget)...; label = "eta Q")
    plot!(contributions, sample_plot_series(components.times, reporting_rate(components.brownian, config), budget)...; label = "zeta B squared")
    save_panels(outdir, "variance_contributions.png", [contributions])
    for (pair, spec) in enumerate(config.pairs)
        push!(spread_panels, plot(sample_plot_series(times, view(path.gaps, pair, :), budget)...; title = spec.id * " gap", label = "Error-correction gap", xlabel = "Tick"))
    end
    save_panels(outdir, "market_prices.png", price_panels)
    save_panels(outdir, "spreads_and_targets.png", spread_panels)
    save_panels(outdir, "dealer_inventories.png", inventory_panels)
    write_performance_figures(outdir,path.reference_prices,run.closing_quotes,run.accounts,run.fills;
        quantity_tick=config.quantity_tick)
end

# Keep tables and figures in their own folders and preserve run metadata in the parent.
function write_outputs(outdir, config_text, config, path, run)
    isempty(run.observations) && throw(ArgumentError("research exports require collection=:full"))
    mkpath(outdir)
    data_dir = mkpath(joinpath(outdir, "data"))
    figure_dir = mkpath(joinpath(outdir, "figures"))
    write(joinpath(outdir, "config.toml"), config_text)
    write_configuration_metadata(outdir, FinalProject.TOML.parse(config_text), config)
    FinalProject.write_flow_metadata(outdir,run.continuation.flow)
    FinalProject.write_reference_metadata(outdir,path)
    write_public_quotes(data_dir, run)
    write_diagnostics(data_dir, config, path, run)
    write_private_trading(data_dir, run, length(config.dealers))
    write_policy_research(data_dir,run,path)
    write_error_statistics(data_dir, config, path, run)
    write_summary(outdir, config, path, run)
    for filename in ("Project.toml", "Manifest.toml")
        cp(joinpath(project_root, filename), joinpath(outdir, filename); force = true)
    end
    write_figures(figure_dir, config, path, run)
    write_cara_kl_outputs(data_dir,figure_dir,config,path,run)
    return nothing
end
