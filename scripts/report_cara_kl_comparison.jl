# Compare completed cases only. No simulation, estimator or strategy is advanced by this report.
using TOML,Serialization,Statistics
include(joinpath(@__DIR__,"../src/main/FinalProject.jl"))
using .FinalProject
const F=FinalProject
const project_root=abspath(joinpath(@__DIR__,".."))
include(joinpath(@__DIR__,"write_outputs.jl"))
function report_cara_kl_comparison(root=joinpath(project_root,"outputs/cara_kl_verification"))
    cases=("previous","cara_only","fee_spread","revised_liquidity","complete_verified")
    data=[deserialize(joinpath(root,c,"data/comparison.bin")) for c in cases]
    identities=[TOML.parsefile(joinpath(root,c,"run_identity.toml")) for c in cases]
    all(i->i["latent_path_sha256"]==identities[1]["latent_path_sha256"],identities)||error("latent paths differ")
    all(i->i["arrival_direction_size_sha256"]==identities[1]["arrival_direction_size_sha256"],identities)||error("exogenous flow differs")
    data_dir=mkpath(joinpath(root,"data"));figure_dir=mkpath(joinpath(root,"figures"))
    rows=NamedTuple[];pnl=NamedTuple[]
    for (c,d,identity) in zip(cases,data,identities)
        for (asset,inventory) in enumerate(eachrow(d.inventory))
            valid=[t for t in axes(d.bid,2) if isfinite(d.bid[asset,t])&&isfinite(d.ask[asset,t])]
            mid=(d.bid[asset,:]+d.ask[asset,:])./2
            limit=200.0;near=abs.(inventory).>=.9limit;at=abs.(inventory).>=limit
            decisions=filter(r->r.asset==asset,d.decisions)
            push!(rows,(case=c,asset=asset,mean_abs_inventory=mean(abs.(inventory)),rms_inventory=sqrt(mean(inventory.^2)),
                fraction_at_limit=mean(at),fraction_near_limit=mean(near),longest_limit_excursion=F.longest_true_run(at),
                longest_near_limit_excursion=F.longest_true_run(near),two_sided_coverage=length(valid)/length(mid),
                mean_spread=F.finite_mean(d.ask[asset,:]-d.bid[asset,:]),
                mean_fee_adjusted_spread=F.finite_mean(0.9995 .* d.ask[asset,:]-1.0005 .* d.bid[asset,:]),
                quote_center_bias=F.finite_mean(mid-d.reference[asset,:]),
                log_price_mse=F.finite_mean((log.(mid)-log.(d.reference[asset,:])).^2),
                mean_effective_reservation_price=F.finite_mean((r.bid+r.ask)/2 for r in decisions),
                fills=count(f->f.asset==asset,d.fills),initialization_seconds=identity["initialization_seconds"],
                simulation_seconds=identity["simulation_seconds"],simulation_allocated_bytes=identity["simulation_allocated_bytes"],
                retained_runtime_bytes=identity["retained_runtime_bytes"]))
        end
        append!(pnl,[merge((case=c,),r) for r in d.agents])
    end
    write_research_rows(joinpath(data_dir,"case_asset_comparison.csv"),rows)
    write_research_rows(joinpath(data_dir,"case_agent_comparison.csv"),pnl)
    panels=Any[]
    for asset in axes(first(data).inventory,1)
        p=plot(;title="Asset $asset inventory",xlabel="Tick",ylabel="Physical units")
        for (c,d) in zip(cases,data)
            plot!(p,0:size(d.inventory,2)-1,d.inventory[asset,:];label=c)
        end
        push!(panels,p)
    end
    savefig(plot(panels...;layout=(length(panels),1),size=(1300,900)),joinpath(figure_dir,"controlled_inventory_comparison.png"))
    record=deserialize(joinpath(root,"complete_verified/data/completed_run.bin"))
    write_outputs(joinpath(root,"complete_verified"),sprint(io->TOML.print(io,record.settings)),record.config,record.path,record.run)
    println("Matched latent path and exogenous flow verified. Completed cases=",cases)
    println("Revised/no-arbitrageur versus complete BBO identical=",isequal(data[4].bid,data[5].bid)&&isequal(data[4].ask,data[5].ask))
    return rows
end
report_cara_kl_comparison(isempty(ARGS) ? joinpath(project_root,"outputs/cara_kl_verification") : ARGS[1])
