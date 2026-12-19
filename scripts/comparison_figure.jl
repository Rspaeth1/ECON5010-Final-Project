# Each arm uses its own valid public closes. The two panels have independent zero-based scales.
function write_comparison_figure(outdir, inactive, active)
    n = length(inactive.average_spread)
    for arm in (inactive, active), field in (:average_spread, :midpoint_rmse, :valid_observations, :rmse_observations)
        length(getproperty(arm, field)) == n || throw(DimensionMismatch("asset counts must match"))
    end
    colors = ("#284D70", "#C66821")
    arms = (inactive, active)
    number(v) = !isfinite(v) ? "N/A" : iszero(v) ? "0" : string(round(v; sigdigits=5))

    function panel(title, field, counts)
        values = map(arm -> getproperty(arm, field), arms)
        peak = maximum((v for series in values for v in series if isfinite(v)); init=0.0)
        scale = peak > 0 ? round(peak, RoundUp; sigdigits=2) : 1.0
        isfinite(scale) && scale >= peak || (scale = peak)
        bottom = 0.8 + 1.2 * max(1, n)
        p = plot(; title, titlelocation=:left, titlefontsize=15, titlefontcolor=:midnightblue,
            xlims=(0, 100), ylims=(0, bottom + 0.56), yflip=true, legend=false,
            framestyle=:none, grid=false, ticks=false, background_color=:white)
        label(x, y, s, align=:left; color=:black, size=10) =
            annotate!(p, x, y, text(s, size, align, color))
        line(x, y; color="#D5DEE6", width=0.7) =
            plot!(p, x, y; color, linewidth=width, label=false)

        # Align values and coverage in fixed columns, even when a bar is very short or absent.
        for (j, name) in enumerate(("Without arbitrageur", "With arbitrageur"))
            x = j == 1 ? 1.6 : 31.0
            scatter!(p, [x], [0.39]; marker=:rect, markersize=5, markerstrokewidth=0,
                markercolor=colors[j], label=false)
            label(x + 2.1, 0.39, name)
        end
        label(74.0, 0.39, "Price units", :right; color=:dimgray)
        label(99.0, 0.39, "Valid / total", :right; color=:dimgray)
        left, width = 13.0, 42.0
        for i in 0:n
            y = 0.8 + 1.2i
            line([0, 100], [y, y])
        end
        if n == 0
            label(50.0, 1.4, "No assets", :center; color=:dimgray)
        elseif peak > 0
            for fraction in (0.0, 0.5, 1.0)
                x = left + width * fraction
                line([x, x], [0.8, bottom]; color="#E2E8EE")
                label(x, bottom + 0.27, number(scale * fraction), :center; color=:dimgray, size=9)
            end
        end
        for i in 1:n
            center = 1.4 + 1.2 * (i - 1)
            label(0.5, center, "Asset $i")
            for j in eachindex(arms)
                y = center + (j == 1 ? -0.206 : 0.206)
                v = values[j][i]
                if isfinite(v) && v > 0
                    right = left + width * (v / scale)
                    bar = Plots.Shape([left, right, right, left], y .+ [-0.147, -0.147, 0.147, 0.147])
                    plot!(p, bar; fillcolor=colors[j], linealpha=0, label=false)
                end
                used = getproperty(arms[j], counts)[i]
                label(74.0, y, number(v), :right)
                label(99.0, y, "$used / $(arms[j].observations)", :right; color=:dimgray)
            end
        end
        return p
    end

    fig = plot(panel("A   Mean bid-ask spread", :average_spread, :valid_observations),
        panel("B   Midpoint RMSE vs. reference", :midpoint_rmse, :rmse_observations);
        layout=(1, 2), size=(1440, 166 + 88 * max(n, 1)), dpi=200,
        left_margin=6 * Plots.mm, right_margin=6 * Plots.mm,
        top_margin=5 * Plots.mm, bottom_margin=3 * Plots.mm)
    mkpath(outdir)
    savefig(fig, joinpath(outdir, "asset_performance.png"))
    savefig(fig, joinpath(outdir, "asset_performance.pdf"))
    return fig
end
