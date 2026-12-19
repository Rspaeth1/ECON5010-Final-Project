# Paired markets, seed 5010

## Table 1. Entry decisions and execution by pre-trade spread

| Absolute deviation | Ticks | Entry (%) | Target (%) | Filled (%) | Avg. spread 1 | Avg. spread 2 |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| Below 100 bp, widening | 309 | 0.00 | -- | -- | 2.2521 | 2.2261 |
| Below 100 bp, closing | 369 | 0.00 | -- | -- | 2.2440 | 2.2304 |
| At least 100 bp, widening | 117 | 0.85 | 10.36 | 8.80 | 2.1374 | 2.1924 |
| At least 100 bp, closing | 62 | 0.00 | -- | -- | 2.1587 | 2.2366 |

Active run, seed 5010. Flat positions with consecutive valid observations and a completed decision. Closing includes ties. Entry is the share of nonzero targets (1 of 857). Target and filled average percentages of hedge capacity over attempts, counting one-sided fills as zero. Dashes indicate undefined means. Spreads are mean pre-trade ask minus bid in price units.

## Table 2. Pricing accuracy, specialist inventory, and trader profit

| Outcome | Inactive | Active | Change |
| :--- | ---: | ---: | ---: |
| Asset 1 mean squared error (squared bp) | 1090.05 | 1076.83 | -13.23 |
| Asset 2 mean squared error (squared bp) | 783.47 | 784.67 | 1.20 |
| Spread mean squared error (squared bp) | 960.12 | 939.30 | -20.82 |
| Both books two-sided (% of closes) | 99.44 | 99.51 | 0.07 |
| Asset 1 average bid-ask spread (price units) | 2.24671 | 2.24914 | 0.00243 |
| Asset 2 average bid-ask spread (price units) | 2.25547 | 2.26341 | 0.00794 |
| Mean absolute specialist position (units) | 26.11 | 21.83 | -4.28 |
| Arbitrageur net profit (currency) | 0.00 | -42.57 | -42.57 |

Active minus inactive, one seed (5010). Errors use 1432 common two-sided closes out of 1441. Coverage and absolute positions use all closes. Spreads use each asset's two-sided closes. Profit includes fees and terminal holdings marked at fundamentals. 0 failed solves and 10 skipped decisions.

