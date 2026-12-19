using Printf

# Machine-readable files keep full precision. Only the presentation tables are rounded.
function write_paper_tables(outdir, results)
    dir = mkpath(joinpath(outdir,"tables"))
    s = results.sample
    write_research_rows(joinpath(dir,"table_1.csv"),results.entries)
    write_research_rows(joinpath(dir,"table_2.csv"),results.outcomes)
    write_research_rows(joinpath(dir,"sample.csv"),[s])
    write_research_rows(joinpath(dir,"agent_pnl.csv"),results.agents)

    fmt(x,d=2) = !isfinite(x) ? "--" : @sprintf("%.*f",d,x)
    first_table = (
        title="Entry decisions and execution by pre-trade spread",
        headers=["Absolute deviation","Ticks","Entry (%)","Target (%)","Filled (%)",
                 "Avg. spread $(s.asset_1)","Avg. spread $(s.asset_2)"],
        rows=[["$(r.deviation), $(r.movement)",string(r.ticks),fmt(r.entry_pct),
               fmt(r.target_pct),fmt(r.filled_pct),fmt(r.avg_spread_1,4),fmt(r.avg_spread_2,4)]
              for r in results.entries],
        note="Active run, seed $(s.seed). Flat positions with consecutive valid observations and a completed decision. Closing includes ties. Entry is the share of nonzero targets ($(s.entry_attempts) of $(s.eligible_ticks)). Target and filled average percentages of hedge capacity over attempts, counting one-sided fills as zero. Dashes indicate undefined means. Spreads are mean pre-trade ask minus bid in price units.")
    second_table = (
        title="Pricing accuracy, specialist inventory, and trader profit",
        headers=["Outcome","Inactive","Active","Change"],
        rows=[begin
                  digits = r.unit == "price units" ? 5 : 2
                  ["$(r.outcome) ($(r.unit))",fmt(r.inactive,digits),fmt(r.active,digits),fmt(r.change,digits)]
              end for r in results.outcomes],
        note="Active minus inactive, one seed ($(s.seed)). Errors use $(s.common_closes) common two-sided closes out of $(s.closes). Coverage and absolute positions use all closes. Spreads use each asset's two-sided closes. Profit includes fees and terminal holdings marked at fundamentals. $(s.solver_failures) failed solves and $(s.skipped) skipped decisions.")
    tex(x) = replace(x, "%" => raw"\%")
    open(joinpath(dir,"paper_tables.md"),"w") do md
        println(md,"# Paired markets, seed $(s.seed)\n")
        for (i,tbl) in enumerate((first_table,second_table))
            println(md,"## Table $i. $(tbl.title)\n")
            println(md,"| ",join(tbl.headers," | ")," |")
            println(md,"| :--- |",repeat(" ---: |",length(tbl.headers)-1))
            for row in tbl.rows
                println(md,"| ",join(row," | ")," |")
            end
            println(md,"\n",tbl.note,"\n")
            # Each fragment directly replaces its matching minipage in the 12-page draft.
            open(joinpath(dir,"table_$i.tex"),"w") do io
                println(io,raw"\par\noindent\begin{minipage}{\linewidth}")
                println(io,raw"\refstepcounter{table}\textbf{Table \thetable\quad ",tbl.title,raw"}\par\smallskip")
                println(io,i == 1 ? raw"\scriptsize\setlength{\tabcolsep}{2pt}" : raw"\small\setlength{\tabcolsep}{4pt}")
                println(io,raw"\renewcommand{\arraystretch}{1.1}")
                println(io,raw"\begin{tabularx}{\linewidth}{@{}X",repeat("r",length(tbl.headers)-1),raw"@{}}\toprule")
                println(io,join([raw"\textbf{"*tex(label)*"}" for label in tbl.headers]," & ")," \\\\ ",raw"\midrule")
                for row in tbl.rows
                    println(io,join(tex.(row)," & ")," \\\\")
                end
                println(io,raw"\bottomrule\end{tabularx}\par")
                println(io,raw"{\footnotesize\textit{Notes.} ",tex(tbl.note),raw"\par}")
                println(io,raw"\end{minipage}\par")
            end
        end
    end
    return dir
end
