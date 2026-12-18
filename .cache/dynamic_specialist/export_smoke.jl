include("../../src/main/FinalProject.jl")
using .FinalProject, TOML, Random, Test
const F=FinalProject
const project_root=abspath(".")
include("../../scripts/write_outputs.jl")
source=TOML.parsefile("configs/baseline.toml");source["run"]["periods"]=8
source["dealer"]["model"]["diagnostic_interval"]=1
config=load_config(source)
old=load_config(".cache/dynamic_specialist/before/configs/baseline.toml")
current=load_config("configs/baseline.toml")
@test F.dgp_identity(old)==F.dgp_identity(current)
@test old.periods==current.periods && old.latency.mode==current.latency.mode && old.latency.group_order==current.latency.group_order && old.latency.asset_orders==current.latency.asset_orders
println("DGP identity and user run/latency settings preserved")
draws=draw_primitives(Xoshiro(config.seed),config;events=[F.MarketEvent(1,1.5,1,5,0.05)])
path=reference_path(config,draws)
run=simulate(config,path)
output=".cache/dynamic_specialist/export_verified"
config_text=sprint(io->TOML.print(io,source))
full_export_seconds=@elapsed write_outputs(output,config_text,config,path,run)
reporting_seconds=@elapsed begin
 F.agent_performance_metrics(run.fills,run.accounts,path.reference_prices;quantity_tick=config.quantity_tick)
 F.asset_performance_metrics(run.closing_quotes,path.reference_prices)
 F.informed_pnl_decomposition(run.fills,path.reference_prices)
end
table_seconds=@elapsed begin
 data=joinpath(output,"data")
 write_public_quotes(data,run)
 write_diagnostics(data,config,path,run)
 write_private_trading(data,run,4)
 write_policy_research(data,run,path)
 write_error_statistics(data,config,path,run)
end
plot_seconds=@elapsed write_figures(joinpath(output,"figures"),config,path,run)
println("Full initial export seconds=",full_export_seconds," reporting_seconds=",reporting_seconds," warm_table_seconds=",table_seconds," warm_eight_figures_seconds=",plot_seconds)
rows=F.informed_pnl_decomposition(run.fills,path.reference_prices)
account=only(a for a in run.accounts if a.id===:informed)
pnl=account.cash+sum(account.inventory.*path.reference_prices[:,end])
@test sum(row.net_pnl for row in rows;init=0.0)≈pnl atol=1e-8
orders=F.informed_order_diagnostics(run)
@test !isempty(orders) && !isempty(run.continuation.diagnostics.dealers)
@test isdir(joinpath(output,"data")) && isdir(joinpath(output,"figures"))
@test length(filter(f->endswith(f,".png"),readdir(joinpath(output,"figures"))))==8
@test F.dgp_identity(load_config(joinpath(output,"resolved_config.toml")))==F.dgp_identity(config)
println("Export passed: fills=",run.fill_count," informed_lot_rows=",length(rows)," submitted_informed=",length(orders)," PNL=",pnl)
