# Section 6 of the paper. All calculations use full histories after both simulations finish.
function paper_entries(rows, quotes, pair_index, h, limit)
    a = FinalProject.first_asset(pair_index)
    counts, attempts = zeros(Int,4), zeros(Int,4)
    requested, filled = zeros(4), zeros(4)
    widths = zeros(4,2)
    length(rows) == size(quotes,2) || error("Entry statistics require a decision record every tick")
    for (index, r) in enumerate(rows)
        r.time == index-1 || error("Nonconsecutive arbitrageur records")
        index == 1 && continue
        prev = rows[index-1]
        # Neither a missing observation nor a failed solve is a decision to wait.
        r.current_observation_valid && prev.current_observation_valid &&
            isfinite(r.public_spread) && isfinite(prev.public_spread) &&
            isfinite(r.spread_movement) && !r.skipped && !r.reducing_only && r.converged || continue
        iszero(r.inventory_1) && iszero(r.inventory_2) || continue
        z = abs(r.public_spread)
        bin = (1e4*z < 100 ? 0 : 2) + (z > abs(prev.public_spread) ? 1 : 2)
        counts[bin] += 1
        # At decision t, the pre-trade books are the closes of t-1 (Julia column t).
        for leg in 1:2
            book = quotes[a+leg-1,r.time]
            isfinite(FinalProject.valid_midpoint(book)) || error("Invalid pre-trade book at tick $(r.time)")
            widths[bin,leg] += book.ask-book.bid
        end
        (r.no_trade || (iszero(r.target_1) && iszero(r.target_2))) && continue
        attempts[bin] += 1
        m1, m2 = r.valuation_mark_1, r.valuation_mark_2
        capacity = min(limit*m1, limit*m2/h)
        capacity > 0 && isfinite(r.selected_alpha) || error("Invalid entry capacity or target")
        requested[bin] += 100*r.selected_alpha
        # Conditioning on attempts keeps zero fills and one-sided fills in the denominator.
        filled[bin] += 100*min(abs(m1*r.closing_inventory_1), abs(m2*r.closing_inventory_2)/h)/capacity
    end
    return [(deviation = i <= 2 ? "Below 100 bp" : "At least 100 bp",
             movement = isodd(i) ? "widening" : "closing", ticks = counts[i], attempts = attempts[i],
             entry_pct = paper_mean(100*attempts[i],counts[i]),
             target_pct = paper_mean(requested[i],attempts[i]),
             filled_pct = paper_mean(filled[i],attempts[i]),
             avg_spread_1 = paper_mean(widths[i,1],counts[i]),
             avg_spread_2 = paper_mean(widths[i,2],counts[i])) for i in 1:4]
end

paper_mean(total, n) = n == 0 ? NaN : total/n

# Keep a compact view of the inputs so the table logic can also be checked on synthetic books.
function paper_arm(run, prices)
    pnl = Dict(a.id => a.cash + sum(a.inventory .* view(prices,:,size(prices,2)))
               for a in run.accounts if a.id !== :venue)
    return (quotes=run.closing_quotes, inventory=run.dealer_inventory, pnl=pnl,
            assets=FinalProject.asset_performance_metrics(run.closing_quotes,prices))
end

function paper_comparison(config, prices, inactive, active, rows)
    pair_index = config.arbitrageur.pair_index
    a = FinalProject.first_asset(pair_index)
    h = config.pairs[pair_index].hedge_ratio
    n = size(prices,2)
    arms = (inactive,active)
    for arm in arms
        size(arm.quotes) == size(arm.inventory) == size(prices) || error("Unaligned market histories")
    end
    n == config.periods+1 || error("Incomplete paired history")
    limit = FinalProject.tick_count(config.flow.arbitrageur_limit,config.quantity_tick)*config.quantity_tick
    entries = paper_entries(rows,active.quotes,pair_index,h,limit)
    coverage = zeros(Int,2)
    common = 0
    sums = zeros(3,2)
    for t in axes(prices,2)
        mids = ntuple(j -> ntuple(i -> FinalProject.valid_midpoint(arms[j].quotes[a+i-1,t]),2),2)
        valid = ntuple(j -> all(isfinite,mids[j]),2)
        coverage .+= valid
        all(valid) || continue
        common += 1
        for j in 1:2
            e1 = 1e4*(log(mids[j][1])-log(prices[a,t]))
            e2 = 1e4*(log(mids[j][2])-log(prices[a+1,t]))
            sums[1,j] += e1^2
            sums[2,j] += e2^2
            sums[3,j] += (e1-h*e2)^2
        end
    end
    # Quote spreads and level RMSE use each asset's own valid closes, as in asset_performance.png.
    outcomes = NamedTuple[]
    function add(label, unit, x, y)
        push!(outcomes,(outcome=label,unit=unit,inactive=x,active=y,change=y-x))
    end
    for (i,label) in enumerate(("Asset $a mean squared error","Asset $(a+1) mean squared error",
                                "Spread mean squared error"))
        add(label,"squared bp",paper_mean(sums[i,1],common),paper_mean(sums[i,2],common))
    end
    add("Both books two-sided","% of closes",100*coverage[1]/n,100*coverage[2]/n)
    for i in a:a+1
        add("Asset $i average bid-ask spread","price units",
            inactive.assets.average_spread[i],active.assets.average_spread[i])
    end
    inventory(arm) = sum(abs,view(arm.inventory,a:a+1,:))/(2n)
    add("Mean absolute specialist position","units",inventory(inactive),inventory(active))
    add("Arbitrageur net profit","currency",inactive.pnl[:arbitrageur],active.pnl[:arbitrageur])
    agents = [(agent=id,inactive=inactive.pnl[id],active=active.pnl[id],change=active.pnl[id]-inactive.pnl[id])
              for id in sort!(collect(keys(active.pnl));by=string)]
    solves = filter(r -> !r.skipped, rows)
    peak(field) = isempty(solves) ? NaN : maximum(r->getproperty(r,field),solves)
    sample = (seed=config.seed, seed_count=1, pair_index=pair_index, asset_1=a, asset_2=a+1, closes=n, common_closes=common,
              inactive_two_sided=coverage[1],active_two_sided=coverage[2],
              inactive_valid_1=inactive.assets.valid_observations[a], active_valid_1=active.assets.valid_observations[a],
              inactive_valid_2=inactive.assets.valid_observations[a+1], active_valid_2=active.assets.valid_observations[a+1],
              eligible_ticks=sum(r.ticks for r in entries),entry_attempts=sum(r.attempts for r in entries),
              skipped=count(r->r.skipped,rows),solves=length(solves),
              solver_failures=count(r->!r.converged,solves), max_iterations=peak(:iterations),
              max_bellman_residual=peak(:bellman_residual), max_error_bound=peak(:fixed_point_error_bound),
              max_boundary_overshoot=peak(:boundary_overshoot))
    return (;entries,outcomes,agents,sample)
end
