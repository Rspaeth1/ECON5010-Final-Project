# Forecasting and dynamic programming

The current baseline records executable quotes, read-only indicative closes, and specialist inventories under frozen liquidity/informed plans. The arbitrageur has a configurable default capacity of 200 units per asset but its policy remains inactive. Its objective and forecasting/DP rules remain later work; its current permitted observation interface is defined in [agents.md](agents.md).

## Forecasting and inference

Start with one pair and a target order size for each leg. Use information available when an order is submitted to forecast the net gain at several holding horizons measured in simulation steps. Measure the gain using entry and exit fills and fees, accounting for any inventory left open on either leg. Report the expected gain, its uncertainty, and the probability that the position can be closed profitably by each horizon. Use simulator truth afterward to check whether the forecasts distinguish a temporary inventory disturbance from a change in the reference spread target.

Work out what the policy can infer from the public data before choosing a filter. The quote midpoint mixes the reference price with an inventory adjustment, and the reference spread moves toward a center that can shift after a spread jump. If every signed fill is public and dealer starting inventories are known, cumulating customer flow recovers dealer inventories. If the public record leaves those quantities ambiguous, the policy may need a joint belief over dealer inventories, the current reference spread, and its center. Check whether histories with similar inferred centers imply different execution prices or convergence forecasts before using the center alone as the state. Review the public information and belief specification before coding the filter or choosing a forecast model.

## Dynamic programming

Begin by reviewing the economic objective, including how it values risk and any inventory still open at the terminal date. A first finite-horizon Bellman problem could use one pair, the arbitrageur's holdings in each asset, and a grid for the forecast state or beliefs. Compare feasible order sizes on each leg, including holding positions fixed. Use the ordinary order and fill rules to value trades and terminal exits. The continuation value should account for how trade choices affect dealer inventories, future quotes, and what the arbitrageur learns.

Use `solve_growth_model` in `HW3/hw3.jl` as the reference for enumerating feasible choices on a grid, calculating conditional continuation values, and storing the value and policy separately. The October 15 lecture's `Backward_Induct` and `Bellman` functions show how to start from a terminal condition and solve backward in time. The corresponding `Simulate` function runs a saved policy forward on shock paths. For these examples, see ECON5010's `10.15 lecture.jl` and `10.15 execute.jl`.

## Evaluation

Once the policy is ready, lock the forecast and policy before testing on held-out paths. Compare it with the baseline using the same primitives within each comparison. Compare P&L after fees, residual holdings at the terminal timestamp, time spent in positions, midpoint errors relative to reference prices, and the distribution of specialist inventories. Check whether the runs where the arbitrageur earns money also have smaller pricing errors or a different distribution of specialist inventory risk.
