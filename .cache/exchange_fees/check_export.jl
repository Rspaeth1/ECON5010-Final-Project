using Test, TOML
root = joinpath(pwd(), ".cache", "exchange_fees", "output_validation")
settings = TOML.parsefile(joinpath(root, "config.toml"))
@assert settings["exchange"]["maker_fee_rate"] == 0.0005
@assert settings["exchange"]["taker_fee_rate"] == 0.001
@assert settings["book"]["price_tick"] == 0.01 && settings["book"]["quantity_tick"] == 1.0

# Compute expected fee cents with integer arithmetic, independently of the simulator's fee function.
count, fee_cents = 0, 0
open(joinpath(root, "fill_ledger.csv")) do io
    @assert split(readline(io), ',')[3] == "incoming_side"
    global count, fee_cents
    for line in eachline(io)
        fields = split(line, ',')
        side = parse(Int, fields[3])
        quantity = parse(Float64, fields[4])
        @assert isinteger(quantity)
        price_cents = abs(round(Int, parse(Float64, fields[5]) * 100))
        notional_cents = price_cents * Int(quantity)
        buyer_cents = div(notional_cents, side > 0 ? 1000 : 2000)
        seller_cents = div(notional_cents, side > 0 ? 2000 : 1000)
        @assert parse(Float64, fields[8]) == buyer_cents * 0.01
        @assert parse(Float64, fields[9]) == seller_cents * 0.01
        @assert fields[6] != fields[7]
        fee_cents += buyer_cents + seller_cents
        count += 1
    end
end
@test count == 180176
println("Checked every exported fill: ", count, "; total fees = ", fee_cents * 0.01)
println("Summary trace status: ", occursin("Full substep trace retained = false", read(joinpath(root, "summary.txt"), String)))
