# cvar_risk.jl — weather scenarios and the CVaR risk measure
#
# Implements the risk part of the LASCOPF objective in the manuscript:
#   (6a)–(6e)  scenario costs, expected cost, tail excess
#   (7a)       (1 − β)·E[C] + β·(Ψ + (1/α)·E[V])
#   (10b–c), (11b–c)  the per-coarse-grain version with an allocated share of Ψ
#
# Conventions (read before changing anything in this file)
# ─────────────────────────────────────────────────────────
#   C^sc   cost in weather scenario sc, $/h.  Larger is worse.
#   α      TAIL PROBABILITY MASS, 0 < α ≤ 1.  α = 0.05 means "the worst 5 % of
#          scenarios".  With the 1/α factor of (7a), a SMALLER α gives a thinner,
#          stricter tail, and α = 1 makes CVaR equal to the expectation.
#   β      weight on CVaR against the expectation, 0 ≤ β ≤ 1.  β = 0 is risk-neutral.
#   Ψ      the VaR level.  Rockafellar–Uryasev:
#              CVaR_α(C) = min over Ψ of  Ψ + (1/α)·E[(C − Ψ)⁺],
#          and the minimum is attained at Ψ = VaR_α(C).
#   V^sc   tail excess, V^sc ≥ C^sc − Ψ and V^sc ≥ 0.
#
# Two corrections relative to the manuscript text:
#   • (6d), (10b) and (11b) write V ≥ Ψ − C.  That bounds the LOW-cost side of the
#     distribution, so here the constraint is V ≥ C − Ψ.
#   • (10a) and (11a) write C_g(V); V is already in $/h, so the term is Σ pr^sc·V^sc.

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Weather scenarios
# ─────────────────────────────────────────────────────────────────────────────

"""
    WeatherScenarioSet

The weather-scenario set 𝒮𝒞 with probabilities `prob` (pr^sc). Each scenario scales the
load and the variable-renewable availability in every interval of the look-ahead
horizon: `load_scale[sc, t]` and `vre_scale[sc, t]`, with `t = 1` the forthcoming
interval.
"""
struct WeatherScenarioSet
    names::Vector{String}
    prob::Vector{Float64}
    load_scale::Matrix{Float64}
    vre_scale::Matrix{Float64}
end

function _expand_scale(x, S::Int, T::Int, what::String)
    if x isa Real
        return fill(Float64(x), S, T)
    elseif x isa AbstractVector
        length(x) == S || throw(ArgumentError("$what needs one entry per scenario ($S), got $(length(x))"))
        return repeat(Float64.(x), 1, T)
    elseif x isa AbstractMatrix
        size(x) == (S, T) || throw(ArgumentError("$what must be $S×$T, got $(size(x))"))
        return Float64.(x)
    end
    throw(ArgumentError("$what must be a number, a vector or a matrix"))
end

"""
    WeatherScenarioSet(prob; n_intervals, names = nothing, load_scale = 1.0, vre_scale = 1.0,
                       lookahead_only = false)

`load_scale` and `vre_scale` may be a number (all scenarios and intervals), a vector
(one value per scenario, all intervals) or an `S × n_intervals` matrix.  With
`lookahead_only = true` a number or vector is applied to the look-ahead intervals only
and the forthcoming interval keeps scale 1 in every scenario, as a here-and-now
forthcoming dispatch requires (see `LASCOPFData.here_and_now`).
"""
function WeatherScenarioSet(prob::AbstractVector{<:Real}; n_intervals::Integer,
                            names = nothing, load_scale = 1.0, vre_scale = 1.0, lookahead_only::Bool = false)
    S = length(prob)
    S ≥ 1 || throw(ArgumentError("at least one weather scenario is needed"))
    p = Float64.(prob)
    all(>=(0.0), p) || throw(ArgumentError("scenario probabilities must be non-negative"))
    abs(sum(p) - 1.0) ≤ 1e-6 ||
        throw(ArgumentError("scenario probabilities must sum to 1 (they sum to $(sum(p)))"))
    nm = names === nothing ? ["sc$(i)" for i in 1:S] : String.(collect(names))
    length(nm) == S || throw(ArgumentError("need one name per scenario"))
    ls = _expand_scale(load_scale, S, Int(n_intervals), "load_scale")
    vs = _expand_scale(vre_scale, S, Int(n_intervals), "vre_scale")
    if lookahead_only
        load_scale isa AbstractMatrix || (ls[:, 1] .= 1.0)
        vre_scale isa AbstractMatrix || (vs[:, 1] .= 1.0)
    end
    all(>(0.0), ls) || throw(ArgumentError("load_scale must be positive"))
    all(>=(0.0), vs) || throw(ArgumentError("vre_scale must be non-negative"))
    return WeatherScenarioSet(nm, p ./ sum(p), ls, vs)
end

"""One deterministic scenario: the risk measure then reduces to the plain cost."""
single_weather_scenario(n_intervals::Integer) =
    WeatherScenarioSet([1.0]; n_intervals = n_intervals, names = ["base"])

n_scenarios(ws::WeatherScenarioSet) = length(ws.prob)

# ─────────────────────────────────────────────────────────────────────────────
# Settings
# ─────────────────────────────────────────────────────────────────────────────

"""
    CVaRSettings(; beta, alpha, psi, psi_mode, psi_split, psi_damping)

* `beta`  β_CVaR ∈ [0, 1]; 0 = risk-neutral (expected cost only).
* `alpha` α_CVaR ∈ (0, 1], the tail probability mass (see the file header).
* `psi`   Ψ.  Used as is when `psi_mode = :fixed`; the starting value otherwise.
* `psi_mode`
    - `:dual`  (default) exact (7a) by decomposition.  CVaR's dual form is
               CVaR_α(C) = max { Σ q·C : 0 ≤ q ≤ pr/α, Σ q = 1 }, so for fixed tail weights q
               the objective (1 − β)·E[C] + β·Σ q·C is a scenario-reweighted expectation
               that separates across grains.  The coordinator raises q by projected
               ascent on the total scenario costs; the saddle point is the optimum of (7a).
               Ψ is reported as VaR_α of the total cost.
    - `:fixed` Ψ is a given parameter, as in (10b)/(11b).
    - `:var`   the coordinator resets Ψ to VaR_α of the total scenario cost after every
               outer iteration (the Rockafellar–Uryasev optimality condition).
    - `:grain` every coarse grain has its own risk measure: the objective is
               Σ_k CVaR(C_k), an upper bound on CVaR(Σ_k C_k) (subadditivity) that needs
               no coordination of Ψ.  Solved with per-grain dual weights q_k, like `:dual`
               (a free Ψ_k inside each sub-problem is degenerate when a grain's cost is the
               same in every scenario, which is the case for the shared forthcoming dispatch).
  The three split modes below follow (10)–(11).  They minimise an upper bound on (7a),
  and with the equal split a grain whose cost exceeds Ψ/K in every scenario has
  V = C − Ψ/K, which turns its CVaR term into a rescaled expectation: the risk
  aversion can vanish altogether (see test/apmp/runtests.jl).
* `psi_split` how Ψ is shared among the K coarse grains (split modes only):
    - `:equal`        Ψ_k = Ψ/K, the manuscript's Ψ/(1 + Γ_MRD|𝓛|).
    - `:proportional` Ψ_k ∝ the grain's expected cost at the latest iterate.
* `psi_damping` θ ∈ (0, 1] in Ψ ← (1 − θ)·Ψ + θ·VaR for `psi_mode = :var`.
"""
struct CVaRSettings
    beta::Float64
    alpha::Float64
    psi::Float64
    psi_mode::Symbol
    psi_split::Symbol
    psi_damping::Float64
    function CVaRSettings(beta, alpha, psi, psi_mode, psi_split, psi_damping)
        0.0 ≤ beta ≤ 1.0 || throw(ArgumentError("beta (β_CVaR) must lie in [0, 1], got $beta"))
        0.0 < alpha ≤ 1.0 || throw(ArgumentError("alpha (α_CVaR) must lie in (0, 1], got $alpha"))
        psi_mode in (:dual, :fixed, :var, :grain) ||
            throw(ArgumentError("psi_mode must be :dual, :fixed, :var or :grain, got $psi_mode"))
        psi_split in (:equal, :proportional) ||
            throw(ArgumentError("psi_split must be :equal or :proportional, got $psi_split"))
        0.0 < psi_damping ≤ 1.0 || throw(ArgumentError("psi_damping must lie in (0, 1]"))
        return new(Float64(beta), Float64(alpha), Float64(psi), psi_mode, psi_split, Float64(psi_damping))
    end
end

CVaRSettings(; beta = 0.0, alpha = 0.05, psi = 0.0, psi_mode = :dual,
               psi_split = :equal, psi_damping = 1.0) =
    CVaRSettings(beta, alpha, psi, psi_mode, psi_split, psi_damping)

# ─────────────────────────────────────────────────────────────────────────────
# Risk measures on a discrete distribution
# ─────────────────────────────────────────────────────────────────────────────

function _check_distribution(costs, prob)
    length(costs) == length(prob) || throw(DimensionMismatch("costs and prob differ in length"))
    isempty(costs) && throw(ArgumentError("empty distribution"))
    return nothing
end

expected_cost(costs::AbstractVector{<:Real}, prob::AbstractVector{<:Real}) =
    (_check_distribution(costs, prob); sum(prob[i] * costs[i] for i in eachindex(costs)))

"""
    value_at_risk(costs, prob, alpha) -> Float64

VaR_α: the smallest cost level Ψ with P(C > Ψ) ≤ α.
"""
function value_at_risk(costs::AbstractVector{<:Real}, prob::AbstractVector{<:Real}, alpha::Real)
    _check_distribution(costs, prob)
    order = sortperm(costs)
    cum = 0.0
    for i in order
        cum += prob[i]
        cum ≥ 1.0 - alpha - 1e-12 && return Float64(costs[i])
    end
    return Float64(costs[order[end]])
end

"""
    conditional_value_at_risk(costs, prob, alpha) -> Float64

CVaR_α = Ψ + (1/α)·E[(C − Ψ)⁺] at Ψ = VaR_α.  This handles a scenario that straddles
the tail boundary correctly, i.e. it is the probability-weighted mean of the worst α
of the distribution.
"""
function conditional_value_at_risk(costs::AbstractVector{<:Real}, prob::AbstractVector{<:Real},
                                   alpha::Real)
    ψ = value_at_risk(costs, prob, alpha)
    return ψ + sum(prob[i] * max(costs[i] - ψ, 0.0) for i in eachindex(costs)) / alpha
end

"""
    risk_adjusted_cost(costs, prob, s::CVaRSettings; psi = nothing)

(1 − β)·E[C] + β·(Ψ + (1/α)·E[(C − Ψ)⁺]), i.e. objective (7a).  With `psi = nothing`
Ψ is set to its optimal value VaR_α, which turns the bracket into CVaR_α.
"""
function risk_adjusted_cost(costs::AbstractVector{<:Real}, prob::AbstractVector{<:Real},
                            s::CVaRSettings; psi::Union{Nothing,Real} = nothing)
    e = expected_cost(costs, prob)
    s.beta == 0.0 && return e
    ψ = psi === nothing ? value_at_risk(costs, prob, s.alpha) : Float64(psi)
    tail = ψ + sum(prob[i] * max(costs[i] - ψ, 0.0) for i in eachindex(costs)) / s.alpha
    return (1.0 - s.beta) * e + s.beta * tail
end

"""
    cvar_tail_weights(costs, prob, alpha) -> q

The maximising probability measure of the dual representation
CVaR_α(C) = max { Σ q·C : 0 ≤ q ≤ prob/α, Σ q = 1 }: q puts mass prob/α on the
costliest scenarios until it adds up to one.
"""
function cvar_tail_weights(costs::AbstractVector{<:Real}, prob::AbstractVector{<:Real}, alpha::Real)
    _check_distribution(costs, prob)
    q = zeros(length(costs))
    remaining = 1.0
    for i in sortperm(costs; rev = true)
        take = min(prob[i] / alpha, remaining)
        q[i] = take
        remaining -= take
        remaining ≤ 1e-15 && break
    end
    return q
end

"""
    risk_weights(costs, prob, s::CVaRSettings) -> w

Scenario weights with Σ w·C = (1 − β)·E[C] + β·CVaR_α(C).  They are a subgradient of
the risk-adjusted cost with respect to the scenario costs, so they turn the CVaR
objective into a reweighted expectation that each device can minimise on its own.
"""
risk_weights(costs::AbstractVector{<:Real}, prob::AbstractVector{<:Real}, s::CVaRSettings) =
    (1.0 - s.beta) .* prob .+ s.beta .* cvar_tail_weights(costs, prob, s.alpha)

"""
    project_tail_weights(y, prob, alpha) -> q

Euclidean projection of `y` onto the CVaR dual set {q : 0 ≤ q ≤ prob/α, Σ q = 1}
(a capped simplex), by bisection on the shift τ in q = clamp.(y .- τ, 0, prob/α).
"""
function project_tail_weights(y::AbstractVector{<:Real}, prob::AbstractVector{<:Real}, alpha::Real)
    u = prob ./ alpha
    sum(u) ≥ 1.0 - 1e-12 || throw(ArgumentError("prob/α must sum to at least 1"))
    f(τ) = sum(clamp.(y .- τ, 0.0, u)) - 1.0
    lo, hi = minimum(y) - maximum(u) - 1.0, maximum(y)          # f(lo) ≥ 0 ≥ f(hi)
    for _ in 1:200
        mid = 0.5 * (lo + hi)
        f(mid) > 0 ? (lo = mid) : (hi = mid)
        hi - lo < 1e-14 * max(1.0, abs(mid)) && break
    end
    q = clamp.(y .- 0.5 * (lo + hi), 0.0, u)
    return q ./ sum(q)
end

"""
    tail_weight_step(q, costs, prob, alpha, step) -> q′

One projected-ascent step on the CVaR dual: q′ = Π(q + step·C/spread(C)).  Dividing by
the cost spread makes `step` dimensionless (a step of 1 moves the weight across the
whole tail set at once).
"""
function tail_weight_step(q::AbstractVector{<:Real}, costs::AbstractVector{<:Real},
                          prob::AbstractVector{<:Real}, alpha::Real, step::Real)
    spread = maximum(costs) - minimum(costs)
    spread ≤ 1e-9 * max(1.0, maximum(abs, costs)) && return project_tail_weights(q, prob, alpha)
    return project_tail_weights(q .+ step .* (costs .- minimum(costs)) ./ spread, prob, alpha)
end

"""
    split_psi(psi, expected_grain_costs, mode) -> Vector{Float64}

Share Ψ among the coarse grains: `:equal` gives Ψ/K each (the manuscript's
Ψ/(1 + Γ_MRD|𝓛|)); `:proportional` shares it by expected grain cost.  The shares
always add up to Ψ.
"""
function split_psi(psi::Real, expected_grain_costs::AbstractVector{<:Real}, mode::Symbol)
    K = length(expected_grain_costs)
    K ≥ 1 || throw(ArgumentError("no grains to share Ψ among"))
    w = max.(Float64.(expected_grain_costs), 0.0)
    if mode == :equal || sum(w) ≤ eps()
        return fill(Float64(psi) / K, K)
    end
    return Float64(psi) .* (w ./ sum(w))
end

# ─────────────────────────────────────────────────────────────────────────────
# JuMP building block
# ─────────────────────────────────────────────────────────────────────────────

"""
    add_cvar_objective!(model, cost_sc, prob, s; psi = nothing, name = "cvar")
        -> (objective_expression, V, psi_variable)

Adds the tail-excess variables V^sc ≥ 0, V^sc ≥ C^sc − Ψ, and returns the expression
(1 − β)·Σ pr·C + β·(Ψ + (1/α)·Σ pr·V).

* `psi = nothing`: Ψ becomes a free variable (exact (7a); its optimum is VaR_α).
* `psi` a number or a `VariableRef`: that Ψ is used.  Pass a variable and `fix` it
  when Ψ_k changes between outer iterations, so the model need not be rebuilt.

With β = 0 nothing is added and the expected cost is returned.
"""
function add_cvar_objective!(model::JuMP.Model, cost_sc::AbstractVector, prob::AbstractVector{<:Real},
                             s::CVaRSettings; psi = nothing, name::String = "cvar")
    S = length(cost_sc)
    length(prob) == S || throw(DimensionMismatch("one probability per scenario cost is needed"))
    expected = sum(prob[i] * cost_sc[i] for i in 1:S)
    s.beta == 0.0 && return (expected, nothing, nothing)
    V = @variable(model, [1:S], lower_bound = 0.0, base_name = "$(name)_V")
    Ψ = psi === nothing ? @variable(model, base_name = "$(name)_psi") : psi
    for i in 1:S
        @constraint(model, V[i] - cost_sc[i] + Ψ >= 0.0)
    end
    obj = (1.0 - s.beta) * expected + s.beta * (Ψ + (1.0 / s.alpha) * sum(prob[i] * V[i] for i in 1:S))
    return (obj, V, psi === nothing ? Ψ : nothing)
end
