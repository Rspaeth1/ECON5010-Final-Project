# Horizontal panels keep every account visible; missing metrics are explicitly labeled, never zero-filled.
function metric_bar_panel(labels, values, title, units; notes = fill("",length(labels)), digits::Int = 4)
    positions = collect(eachindex(labels))
    finite = findall(isfinite,values)
    magnitude = maximum(abs,values[finite];init=0.0)
    padding = magnitude > 0 ? magnitude : 1.0
    lower = min(0.0,minimum(values[finite];init=0.0)) - 0.40padding
    upper = max(0.0,maximum(values[finite];init=0.0)) + 0.45padding
    panel = plot(; title, xlabel=units, yticks=(positions,labels), yflip=true,
        ylims=(0.4,length(labels)+0.6), xlims=(lower,upper), legend=false, tickfontsize=9, titlefontsize=12)
    if !isempty(finite)
        bar!(panel,positions[finite],values[finite];orientation=:horizontal,
            color=[value < 0 ? :firebrick : :steelblue for value in values[finite]],linealpha=0)
    end
    vline!(panel,[0.0];color=:gray,linewidth=0.5)
    for row in positions
        value = values[row]
        label = !isfinite(value) ? "N/A" : value isa Integer ? string(value) : string(round(value;digits))
        isempty(notes[row]) || (label *= " " * notes[row])
        x = isfinite(value) ? value : 0.0
        negative = isfinite(value) && value < 0
        annotate!(panel,x + (negative ? -0.02 : 0.02)*padding,row,text(label,8,negative ? :right : :left))
    end
    return panel
end

# Inventory panels retain the asset dimension so opposing holdings cannot disappear by netting.
function inventory_metric_panel(labels, values, title, units)
    n, assets = size(values)
    finite = filter(isfinite,vec(values))
    extent = max(maximum(abs,finite;init=0.0),1.0)
    panel = heatmap(1:assets,1:n,values;yticks=(collect(1:n),labels),xticks=(1:assets,["Asset $i" for i in 1:assets]),
        yflip=true,title,color=cgrad([:firebrick,:white,:steelblue]),clims=(-extent,extent),
        colorbar_title=units,tickfontsize=9,titlefontsize=12)
    for row in 1:n, asset in 1:assets
        value = values[row,asset]
        label = isfinite(value) ? string(round(value;sigdigits=3)) : "N/A"
        annotate!(panel,asset,row,text(label,8,:black))
    end
    return panel
end

# Each requested metric group produces exactly one additional PNG; no economic state is changed.
function write_performance_figures(outdir, reference_prices, quotes, accounts, fills; quantity_tick::Float64 = 1.0)
    mkpath(outdir)
    agents = FinalProject.agent_performance_metrics(fills,accounts,reference_prices;quantity_tick)
    assets = FinalProject.asset_performance_metrics(quotes,reference_prices)
    labels = string.(agents.ids)
    drawdown_notes = ["(abs " * string(round(value;digits=2)) * ")" for value in agents.max_drawdown]
    agent_panels = [
        metric_bar_panel(labels,agents.sharpe,"Sharpe: mean / std of tick P&L changes","Per tick; risk-free rate = 0";digits=5),
        metric_bar_panel(labels,agents.max_drawdown_percent,"Max drawdown from positive cumulative P&L peaks","Percent; absolute drawdown in parentheses";notes=drawdown_notes,digits=2),
        metric_bar_panel(labels,agents.final_pnl,"Final P&L, including fees and open positions","Currency; reference midpoint marks";digits=2),
        inventory_metric_panel(labels,agents.final_inventory,"Final signed inventory","Units"),
        inventory_metric_panel(labels,agents.average_inventory_ratio,"Average signed holdings / inventory limit","Fraction"),
        metric_bar_panel(labels,agents.trades,"Number of trades","Individual fills; maker and taker participation")]
    agent_figure = plot(agent_panels...;layout=(3,2),size=(1900,1500),
        plot_title="Agent performance | N/A: undefined Sharpe/drawdown or unlimited/zero inventory limit",
        plot_titlefontsize=12,left_margin=8 * Plots.mm,right_margin=12 * Plots.mm,
        top_margin=5 * Plots.mm,bottom_margin=7 * Plots.mm)
    savefig(agent_figure,joinpath(outdir,"agent_performance.png"))
    asset_labels = ["Asset $i" for i in eachindex(assets.average_spread)]
    observations = ["(n=$(count)/$(assets.observations))" for count in assets.valid_observations]
    rmse_observations = ["(n=$(count)/$(assets.observations))" for count in assets.rmse_observations]
    asset_panels = [
        metric_bar_panel(asset_labels,assets.average_spread,"Average executable bid-ask spread","Price units; valid two-sided BBO closes";notes=observations),
        metric_bar_panel(asset_labels,assets.midpoint_rmse,"Public BBO midpoint vs reference midpoint RMSE","Price units; missing BBOs excluded";notes=rmse_observations)]
    asset_figure = plot(asset_panels...;layout=(1,2),size=(1700,650),
        left_margin=8 * Plots.mm,right_margin=12 * Plots.mm,top_margin=7 * Plots.mm,bottom_margin=7 * Plots.mm)
    savefig(asset_figure,joinpath(outdir,"asset_performance.png"))
    return (agents=agents,assets=assets)
end
