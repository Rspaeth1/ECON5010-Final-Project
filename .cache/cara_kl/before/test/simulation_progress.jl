@testset "Simulation ETA follows every timing sample and throttles terminal output" begin
    io=IOBuffer()
    progress=F.SimulationProgress(4;alpha=0.25,report_interval=10.0)
    @test F.update_simulation_progress!(progress,8.0;io)==24.0
    @test F.update_simulation_progress!(progress,4.0;io)==14.0
    @test progress.ema_seconds==7.0
    @test F.update_simulation_progress!(progress,12.0;io)==8.25
    @test F.update_simulation_progress!(progress,10.0;io)==0.0
    output=String(take!(io))
    @test occursin("1/4 steps",output) && occursin("3/4 steps",output) && occursin("4/4 steps",output)
    @test !occursin("2/4 steps",output)
    @test occursin("100.0%",output) && occursin("ETA: 0s",output)
    resumed=F.SimulationProgress(4;completed_steps=2)
    @test F.update_simulation_progress!(resumed,8.0;io)==8.0
    @test resumed.completed_steps==3
    @test F.simulation_duration_label(0.0)=="0s"
    @test F.simulation_duration_label(0.01)=="1s"
    @test F.simulation_duration_label(59.1)=="1m 00s"
    @test F.simulation_duration_label(3661.0)=="1h 01m 01s"
    @test_throws ArgumentError F.SimulationProgress(2;completed_steps=3)
    @test_throws ArgumentError F.SimulationProgress(2;alpha=0.0)
    @test_throws ArgumentError F.SimulationProgress(2;report_interval=-1.0)
    @test_throws ArgumentError F.update_simulation_progress!(resumed,NaN;io)
    @test resumed.completed_steps==3
    @test_throws ArgumentError F.update_simulation_progress!(progress,1.0;io)
end

@testset "Progress preserves results and counts tick zero and resumed work correctly" begin
    config=dgp_fixture(periods=2)
    path=reference_path(config,draw_primitives(Xoshiro(config.seed),config))
    flow=draw_trading_inputs(config)
    quiet=simulate(config,path,flow)
    io=IOBuffer()
    reported=simulate(config,path,flow;progress=true,progress_io=io,progress_interval=0.0,collection=:full)
    @test isequal(unit_snapshot(reported),unit_snapshot(quiet))
    output=String(take!(io))
    @test occursin("0/3 steps | ETA: estimating...",output)
    @test occursin("1/3 steps",output) && occursin("3/3 steps (100.0%)",output)
    partial=prepare_run(config,path,flow;collection=:light)
    step!(partial)
    resumed=simulate(partial;progress=true,progress_io=io,progress_interval=0.0)
    @test unit_snapshot(resumed.accounts)==unit_snapshot(quiet.accounts)
    @test resumed.fill_count==quiet.fill_count && resumed.terminal_orders==quiet.terminal_orders
    @test occursin("1/3 steps | ETA: estimating...",String(take!(io)))
    completed=simulate(partial;progress=true,progress_io=io)
    @test unit_snapshot(completed.accounts)==unit_snapshot(resumed.accounts)
    @test occursin("3/3 steps | ETA: 0s (complete)",String(take!(io)))
    single=dgp_fixture(periods=0)
    single_path=reference_path(single,draw_primitives(Xoshiro(single.seed),single))
    simulate(single,single_path;progress=true,progress_io=io)
    @test occursin("1/1 steps (100.0%)",String(take!(io)))
end
