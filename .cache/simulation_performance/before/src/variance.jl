# Reconstruct the project-specific GARCH–Itô extension from one tick's cumulative drivers.
function channel_variance(channel::VarianceChannel, anchor::Float64, u::Float64,
                          continuous::Float64, brownian::Float64, jump_variation::Float64)
    return (1 - u) * anchor + u * (channel.omega + channel.beta * anchor) +
        channel.alpha * continuous^2 + channel.eta * jump_variation + channel.zeta * brownian^2
end

# Evaluate the exponential coefficients without subtractive cancellation near alpha = 0.
function conditional_variance_coefficients(alpha::Float64)
    a = iszero(alpha) ? 1.0 : expm1(alpha) / alpha
    d = if alpha < 1e-3
        0.5 + alpha / 6 + alpha^2 / 24 + alpha^3 / 120 + alpha^4 / 720 + alpha^5 / 5040
    else
        (expm1(alpha) - alpha) / alpha^2
    end
    return (a = a, d = d)
end

# Condition on the current latent variance and the jump law, excluding all future simulator draws.
function conditional_integrated_variance(channel::VarianceChannel, variance::Float64,
                                         jump_variance_rate::Float64)
    coefficients = conditional_variance_coefficients(channel.alpha)
    c = coefficients.a + (channel.beta - 1) * coefficients.d
    return c * variance + coefficients.d * (channel.omega + channel.eta * jump_variance_rate + channel.zeta)
end

# The jump law determines this variance rate separately from its realized squared marks.
jump_variance_rate(spec::FundamentalSpec) =
    spec.jump_rate * spec.jump_scale^2 * (spec.jump_magnitude_mean + spec.jump_magnitude_mean^2)
