from pathlib import Path
for name in ('baseline.toml','single_pair.toml','retention.toml'):
 p=Path('configs')/name
 s=p.read_text(encoding='utf-8-sig')
 s='\n'.join(line for line in s.split('\n') if not line.startswith(('depth =','liquidity_price_distribution =','liquidity_price_weights =','informed_size =')))
 s=s.replace('limit = 24','limit = 200')
 s=s.replace('liquidity_limit = 48','liquidity_limit = "unlimited"')
 # The retention/single-pair examples use the same ordinary policy defaults.
 import re
 s=re.sub(r'^informed_limit = .*$', 'informed_limit = 200', s, flags=re.M)
 s=re.sub(r'(?m)^limit = .*$', 'limit = 200', s)
 s=s.replace('[dealer]\n','[dealer]\nquote_quantity = 10.0\n')
 s=s.replace('[flow]\n','[flow]\narbitrageur_limit = 200.0\ninformed_enabled = true\n')
 p.write_text(s,encoding='utf-8')
p=Path('src/price_series_generation/reference_prices.jl');s=p.read_text(encoding='utf-8-sig').replace('return ReferenceTrace(times, zeros(points)', 'return ReferenceTrace(copy(times), zeros(points)')
p.write_text(s,encoding='utf-8')
p=Path('src/main/reporting.jl');s=p.read_text(encoding='utf-8-sig')
a=s.index('# Use the same timestamp axis')
b=s.index('# Compare the realized integral',a)
s='''# Closing reports distinguish executable liquidity from a read-only policy indication.
struct PublicObservation{Q<:AbstractVector{Quote},I<:AbstractVector{Float64}}
    time::Int
    quotes::Q
    indicative_midpoints::I
end

# History references the same matrices as SimulationResult rather than duplicating quote vectors.
struct ObservationHistory <: AbstractVector{PublicObservation}
    quotes::Matrix{Quote}
    indications::Matrix{Float64}
end
Base.IndexStyle(::Type{ObservationHistory}) = IndexLinear()
Base.size(history::ObservationHistory) = (size(history.quotes, 2),)
Base.getindex(history::ObservationHistory, index::Int) = PublicObservation(index - 1, view(history.quotes, :, index), view(history.indications, :, index))

# Missing or nonpositive executable observations are excluded consistently from both reporting paths.
valid_midpoint(quote::Quote) = isfinite(quote.bid) && isfinite(quote.ask) && 0 < quote.bid <= quote.ask ? quote.bid / 2 + quote.ask / 2 : NaN
function valid_log_spread(first::Float64, second::Float64, hedge::Float64)
    return isfinite(first) && isfinite(second) && first > 0 && second > 0 ? log(first) - hedge * log(second) : NaN
end
function valid_rmse(errors)
    total, count = 0.0, 0
    for value in errors
        isfinite(value) || continue
        total += value^2
        count += 1
    end
    return count == 0 ? NaN : sqrt(total / count)
end

'''+s[b:]
a=s.index('# Use the live prices where available')
b=s.index('# Reduce display work',a)
s=s[:a]+s[b:]
p.write_text(s,encoding='utf-8')
