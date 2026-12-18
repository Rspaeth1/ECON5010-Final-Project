> Historical verification of the superseded extended-log implementation. Current CARA/KL equations and results are in [cara_kl_verification.md](cara_kl_verification.md).

# Mandatory specialist quoting verification

The current mandatory-quoting request supersedes the optional-side controls in the original dynamic-specialist specification. The expected extended-log objective and numerical backward-induction method remain in place. This revision changes the permitted actions and the probability-threshold reconciliation needed to maintain those actions.

| Requirement | Implementation and verification |
|---|---|
| Remove no-quote actions everywhere | Required side maxima start at −∞ in `dealer_best_pair`. Both root and every hypothetical inventory/wealth/price/gap state call the same selector with inventory-derived required sides. Zero is used only for an inventory-blocked side. |
| Quote despite negative marginal utility | Negative and exactly zero marginal-value tests require actual price indices. A high-fee controlled fixture selects both negative margins; its two-stage no-current-fill continuation also includes compulsory costly future quoting. |
| Positive desired quantity, default ten | The unchanged config retains ten physical units. Targets are min(QD,L−q) and min(QD,L+q), separately. Dynamic configs with positive effective inventory capacity reject zero/subtick desired quantities. Actual accepted quantities are tested at −200, −199, 0, 199 and 200. |
| Correct boundaries | Every q from −3 through 3 is tested: no bid only at +L, no ask only at −L, otherwise both. The full-run comparison independently checks all recorded cutoff states. |
| Preserve side factorization and joint feasibility | Root/post-decision marginal arrays and C remain. The selector chooses independent maxima if noncrossed, otherwise the best strictly noncrossed pair. Updated one- and two-stage exhaustive controls contain no interior omission action. |
| Endogenous reservation/spread | Both desired prices remain optimized. No fixed spread, forced straddle, inventory-holding cost, terminal liquidation or AS fallback was added. |
| Preserve favorable GTC liquidity | Generic read-only retention calculations are shared by prediction and reconciliation. Eligible favorable quantities retain IDs/priority. Only deficits are added; excess is reduced/canceled by the existing rules. Full coverage produces no fresh submission. |
| Threshold must not remove a side | Failed candidate eligibility triggers nearby midpoint/touch/own-price ticks and existing range expansion. If no jointly qualified pair is found, the utility-maximizing feasible compulsory pair is retained, with side conflict diagnostics. An identical unavoidable-conflict GTC can keep its priority. Replacement submission is not suppressed by the threshold. |
| Keep cache values consistent | `DEALER_CONTINUATION_VERSION=3`. A version-2 injection test proves old values are removed and rebuilt; versioned shared keys prevent accidental reuse. Each comparison process also starts with fresh caches. |
| Preserve model scope | Dealer beliefs/filter, DGP, volatility model, time conversion, liquidity-demand law, latency, exchange infrastructure and simulation are byte-identical to the pre-change snapshot. The user subsequently reduced the baseline to pair_a and changed the log-growth input from .0769 to .03; both policies are rerun against that identical frozen configuration. Only specialist action selection/reconciliation, a shared read-only retention extraction, and positive-quantity config validation change runtime source. Hash evidence is exported in `source_audit.csv`. |
| Preserve exchange/strategy separation | All new probability/grid/fallback behavior is in dealer policy files. The shared helper only determines generic retained desired quantities and messages. No specialist condition was added to matching, admission, accounting, order storage, scheduling or runtime orchestration. |

The numerical error test still compares interpolated two-stage action values with exhaustive contingent actions. Its maximum errors at wealth/price resolutions 31×21, 61×41 and 121×81 are approximately 3.4323e−4, 1.6189e−4 and 8.3171e−5. This is a controlled refinement check, not a global convergence claim.

The main regression command is:

```powershell
julia --project=. test/runtests.jl
```

Final result: **108292 assertions passed**, including the current active one-pair config and fixed multi-pair regression fixtures. Separate one-sided external-book cases verify that the adaptive search moves ahead of a displaced same-side queue, retains the other side's threshold when feasible, and keeps a strictly noncrossed own pair.

The paired baseline uses the exact pre-change source snapshot in `.cache/mandatory_quoting/before`, the user's updated one-pair baseline (43200 intervals, seed 5010, log-growth input .03), and one serialized common reference/flow input. The config is frozen in `.cache/mandatory_quoting/one_pair/baseline.toml` and supplied explicitly to both versions. The driver records every cutoff's desired prices/inventory/quantities and every close's specialist resting quantities without exposing researcher data to strategies. Both standard output sets remain separate. Run identities contain configuration/input SHA256 hashes and continuation versions. The earlier four-asset control remains separate; it is not compared against the new two-asset run.

```powershell
julia --project=. scripts/run_mandatory_quote_case.jl .cache/mandatory_quoting/before outputs/mandatory_quoting_comparison/one_pair/previous .cache/mandatory_quoting/one_pair/common_inputs.bin --config .cache/mandatory_quoting/one_pair/baseline.toml
julia --project=. scripts/run_mandatory_quote_case.jl . outputs/mandatory_quoting_comparison/one_pair/revised .cache/mandatory_quoting/one_pair/common_inputs.bin --config .cache/mandatory_quoting/one_pair/baseline.toml
julia --project=. scripts/compare_mandatory_quotes.jl outputs/mandatory_quoting_comparison/one_pair .cache/mandatory_quoting/one_pair/common_inputs.bin
julia --project=. scripts/check_mandatory_quote_replay.jl
```

The [comparison report](../outputs/mandatory_quoting_comparison/one_pair/comparison.md) includes inventory trajectories; mean absolute/RMS inventory; exact/95%-of-limit occupancy; continuous-close excursion counts, durations and censoring; public and desired two-sided availability; desired reservation/spread and executable-price histories; execution counts; reference-marked net P&L; and the established unannualized, zero-risk-free-rate Sharpe. All observations enter the statistics. Only plotted series are compressed for display. Quote averages use available two-sided timestamps, with an additional same-timestamp comparison to separate price changes from coverage changes.

Short equation, ownership and exchange tests retain their original multi-pair coverage through the fixed `test/fixtures/market.toml`. They no longer assume that the user's editable baseline contains two pairs. Separate active-config tests still load the current one-pair baseline and verify its units/serialization.

Both full **43200-interval** runs are complete. The optional-quote control took 441.020 seconds of simulation and the mandatory version 2501.607 seconds, with 510 versus 85027 fills. Their input/config hashes match and their latency-rank CSV hashes are identical. Version-3 continuation values were freshly built. A separate full execution replay reproduces all 43201 closes, 85027 fills (including IDs/ranks/fees) and terminal accounts exactly. All 86402 specialist cutoffs contain no external resting orders: the final external-queue search refinement therefore leaves these baseline controls unchanged; its active branch is tested separately. This replay reuses recorded numerical controls/publications while running beliefs, reconciliation, other agents and the exchange normally; it is distinct from the completed Bellman optimization run.

The requested quoting invariants hold at every recorded cutoff, including the exact ten-unit targets capped by inventory. Actual two-sided closing availability increases from .910%/1.495% to 94.586%/93.563%. Exact-limit occupancy falls from 84.341%/59.232% to 3.664%/4.359%, and the longest observed exact-limit episodes fall from 25195/25588 minutes to 12/27 minutes. Mean absolute inventory improves on asset 1 but worsens on asset 2; short inventory concentration remains.

The run exposes severe economic problems that were left visible: desired reservations average roughly 55 currency units above the reference, median desired spreads are two cents and fall below the maker roundtrip fee benchmark on over 99% of two-sided decisions, and dealer final P&Ls are −32837.080 and −31140.071. Total venue fees rise from 126.675 to 46698.869; both dealers also lose before fees. The report includes same-timestamp price comparisons, fee breakdowns and the full inventory trajectories. No additional holding penalty or change to the objective, risk capital, horizon, filter, demand, DGP equations, latency, inventory limits or numerical solution method was made to remove these outcomes.

Mandatory quoting is a frozen desired-liquidity policy. Exhaustion by later fills and stale live admission can still leave an actual book side empty until the next authorized decision. No intra-tick strategy callback or exchange replenishment rule was introduced. Finite-grid endpoint optima, unavoidable fill-probability conflicts, shifted/wide prices and persistent inventory are recorded rather than eliminated through unrequested model changes.
