# apmp_data.jl — problem data, DC network matrices and line-temperature coefficients
#
# Units: power in MW, cost in $/h, reactance in p.u. on `base_mva`, temperature in °C,
# time in minutes.  Interval index t = 1 is the forthcoming dispatch interval τ;
# t = s + 1 is look-ahead interval τ + s, s = 1 … Γ_MRD.

using LinearAlgebra

"""
    ThermalParams

Conductor heat-balance parameters for eq. (1): dψ/dt = α'·P² − β'·(ψ − ψ_amb).

* `tau_thermal` is the thermal time constant 1/β' in minutes.
* α' is not entered directly.  For each line, α'/β' = (ψ_max − ψ_amb)/L⁽⁰⁾², so the
  long-term rating is the flow whose equilibrium temperature (2b) is exactly ψ_max.
* `eps` is ε, the time into the forthcoming interval at which the outage happens
  (Section IV of the manuscript assumes ε = 0).
* `psi_init`, one value per line, is the conductor temperature at the start of the
  forthcoming interval.  If left empty it is the equilibrium temperature of the
  base-case flow under the previous dispatch.
"""
Base.@kwdef mutable struct ThermalParams
    psi_amb::Float64 = 40.0
    psi_max::Float64 = 100.0
    tau_thermal::Float64 = 15.0
    dt::Float64 = 5.0
    eps::Float64 = 0.0
    psi_init::Vector{Float64} = Float64[]
    enforce::Bool = true
end

"""
    LASCOPFData

Everything the APMP solver needs, as plain arrays (no PowerSystems objects).

* buses: `bus_ids` (original numbers), `ref_bus` (index of the angle reference).
* lines: `line_from`, `line_to` (bus indices), `line_x` (p.u.), `rate_long` (L⁽⁰⁾,
  MW, normal rating) and `rate_short` (L⁽ᶜ⁾, MW, short-term/emergency rating).
* generators: `gen_bus`, cost C(P) = c2·P² + c1·P + c0, `pmin`, `pmax[g, t]` (time
  varying for wind/solar), `ramp` (MW per interval), and `p_prev`, the dispatch
  realised in the interval before τ.
* `load[n, t]`, MW.
* `contingencies[c]` is the line that is out in contingency c = 1 … |𝓛|;
  `prob_cont[c + 1]` is prob⁽ᶜ⁾ and `prob_cont[1]` is the no-outage probability.
* `gamma_rnd`, `gamma_rsd`: Γ_RND and Γ_RSD.  The horizon has Γ_MRD + 1 intervals.
* `here_and_now` (default `true`): the forthcoming-interval dispatch P⁽⁰⁾⁽⁰⁾ is one decision
  shared by all weather scenarios, and the scenarios differ only over the look-ahead
  intervals.  The manuscript writes P⁽⁰⁾⁽⁰,ˢᶜ⁾ with a scenario index; taken literally,
  the problem then separates by scenario, and because CVaR is non-decreasing in every
  scenario cost, β_CVaR could change the reported objective but never the dispatch.
  Set `false` to recover that literal reading.  With `true`, every scenario must have
  the same load and renewable scale in interval 1.
"""
Base.@kwdef mutable struct LASCOPFData
    name::String = "case"
    base_mva::Float64 = 100.0
    bus_ids::Vector{Int}
    ref_bus::Int = 1
    line_from::Vector{Int}
    line_to::Vector{Int}
    line_x::Vector{Float64}
    rate_long::Vector{Float64}
    rate_short::Vector{Float64}
    line_names::Vector{String} = String[]
    gen_bus::Vector{Int}
    gen_names::Vector{String} = String[]
    gen_kind::Vector{Symbol} = Symbol[]
    c2::Vector{Float64}
    c1::Vector{Float64}
    c0::Vector{Float64}
    pmin::Vector{Float64}
    pmax::Matrix{Float64}
    ramp::Vector{Float64}
    p_prev::Vector{Float64}
    load::Matrix{Float64}
    contingencies::Vector{Int} = Int[]
    prob_cont::Vector{Float64} = [1.0]
    gamma_rnd::Int = 2
    gamma_rsd::Int = 1
    scenarios::WeatherScenarioSet
    cvar::CVaRSettings = CVaRSettings()
    thermal::ThermalParams = ThermalParams()
    here_and_now::Bool = true
end

n_bus(d::LASCOPFData)  = length(d.bus_ids)
n_line(d::LASCOPFData) = length(d.line_x)
n_gen(d::LASCOPFData)  = length(d.gen_bus)
n_cont(d::LASCOPFData) = length(d.contingencies)
gamma_mrd(d::LASCOPFData) = d.gamma_rnd + d.gamma_rsd
n_intervals(d::LASCOPFData) = gamma_mrd(d) + 1
n_scenarios(d::LASCOPFData) = n_scenarios(d.scenarios)
"""Whether grain `t` must use one dispatch for all weather scenarios (see `here_and_now`)."""
shared_dispatch(d::LASCOPFData, t::Int) = d.here_and_now && t == 1 && n_scenarios(d) > 1

const VRE_KINDS = (:wind, :solar)

"""Load at interval `t` in weather scenario `s`, MW per bus."""
load_at(d::LASCOPFData, t::Int, s::Int) = d.load[:, t] .* d.scenarios.load_scale[s, t]

"""Upper generation limit of unit `g` at interval `t` in scenario `s`."""
function pmax_at(d::LASCOPFData, g::Int, t::Int, s::Int)
    base = d.pmax[g, t]
    kind = isempty(d.gen_kind) ? :thermal : d.gen_kind[g]
    return kind in VRE_KINDS ? base * d.scenarios.vre_scale[s, t] : base
end

"""
    validate(d) -> d

Checks dimensions, probabilities and ratings, and returns `d`.  Errors name the
offending field.
"""
function validate(d::LASCOPFData)
    N, L, G, T = n_bus(d), n_line(d), n_gen(d), n_intervals(d)
    d.gamma_rnd ≥ 1 || throw(ArgumentError("gamma_rnd (Γ_RND) must be ≥ 1"))
    d.gamma_rsd ≥ 0 || throw(ArgumentError("gamma_rsd (Γ_RSD) must be ≥ 0"))
    1 ≤ d.ref_bus ≤ N || throw(ArgumentError("ref_bus out of range"))
    for (f, v) in (("line_from", d.line_from), ("line_to", d.line_to), ("rate_long", d.rate_long),
                   ("rate_short", d.rate_short))
        length(v) == L || throw(DimensionMismatch("$f has $(length(v)) entries, expected $L lines"))
    end
    all(x -> 1 ≤ x ≤ N, d.line_from) && all(x -> 1 ≤ x ≤ N, d.line_to) ||
        throw(ArgumentError("a line end is not a valid bus index"))
    all(>(0.0), d.line_x) || throw(ArgumentError("line reactances must be positive"))
    all(>(0.0), d.rate_long) || throw(ArgumentError("rate_long must be positive"))
    all(d.rate_short .>= d.rate_long) || throw(ArgumentError("rate_short must be ≥ rate_long"))
    for (f, v) in (("c2", d.c2), ("c1", d.c1), ("c0", d.c0), ("pmin", d.pmin), ("ramp", d.ramp),
                   ("p_prev", d.p_prev), ("gen_bus", d.gen_bus))
        length(v) == G || throw(DimensionMismatch("$f has $(length(v)) entries, expected $G generators"))
    end
    all(>=(0.0), d.c2) || throw(ArgumentError("quadratic cost coefficients must be ≥ 0 (convexity)"))
    size(d.pmax) == (G, T) || throw(DimensionMismatch("pmax must be $G×$T"))
    size(d.load) == (N, T) || throw(DimensionMismatch("load must be $N×$T (buses × intervals)"))
    all(d.pmax .>= d.pmin) || throw(ArgumentError("pmax < pmin for some unit/interval"))
    all(>=(0.0), d.ramp) || throw(ArgumentError("ramp limits must be ≥ 0"))
    length(d.prob_cont) == n_cont(d) + 1 ||
        throw(DimensionMismatch("prob_cont needs |𝓛| + 1 = $(n_cont(d) + 1) entries (entry 1 = no outage)"))
    all(>=(0.0), d.prob_cont) && abs(sum(d.prob_cont) - 1.0) ≤ 1e-6 ||
        throw(ArgumentError("prob_cont must be non-negative and sum to 1"))
    all(c -> 1 ≤ c ≤ L, d.contingencies) || throw(ArgumentError("contingency line index out of range"))
    allunique(d.contingencies) || throw(ArgumentError("a line appears twice in the contingency list"))
    size(d.scenarios.load_scale, 2) == T ||
        throw(DimensionMismatch("weather scenarios cover $(size(d.scenarios.load_scale, 2)) intervals, expected $T"))
    isempty(d.thermal.psi_init) || length(d.thermal.psi_init) == L ||
        throw(DimensionMismatch("thermal.psi_init needs one value per line"))
    d.thermal.psi_max > d.thermal.psi_amb || throw(ArgumentError("psi_max must exceed psi_amb"))
    0.0 ≤ d.thermal.eps ≤ d.thermal.dt || throw(ArgumentError("eps must lie in [0, dt]"))
    if d.here_and_now && n_scenarios(d) > 1
        sc = d.scenarios
        all(isapprox(sc.load_scale[s, 1], sc.load_scale[1, 1]; atol = 1e-9) &&
            isapprox(sc.vre_scale[s, 1], sc.vre_scale[1, 1]; atol = 1e-9) for s in 1:n_scenarios(d)) ||
            throw(ArgumentError("here_and_now = true needs the same load and VRE scale in interval 1 " *
                                "for every weather scenario (the forthcoming dispatch is shared)"))
    end
    return d
end

# ─────────────────────────────────────────────────────────────────────────────
# DC network matrices
# ─────────────────────────────────────────────────────────────────────────────

"""
    is_connected(d, outaged) -> Bool

Whether every bus can still reach the reference bus with the lines in `outaged` removed.
"""
function is_connected(d::LASCOPFData, outaged::AbstractVector{Int})
    N = n_bus(d)
    out = Set(outaged)
    adj = [Int[] for _ in 1:N]
    for l in 1:n_line(d)
        l in out && continue
        push!(adj[d.line_from[l]], d.line_to[l])
        push!(adj[d.line_to[l]], d.line_from[l])
    end
    seen = falses(N)
    stack = [d.ref_bus]
    seen[d.ref_bus] = true
    while !isempty(stack)
        i = pop!(stack)
        for j in adj[i]
            seen[j] || (seen[j] = true; push!(stack, j))
        end
    end
    return all(seen)
end

"""
    compute_ptdf(d, outaged) -> Matrix (lines × buses) or `nothing` if islanded

Injection shift factors Φ: flow (MW) on each line per MW injected at each bus and
withdrawn at the reference bus, with the `outaged` lines removed.  Rows of outaged
lines are zero.
"""
function compute_ptdf(d::LASCOPFData, outaged::AbstractVector{Int})
    is_connected(d, outaged) || return nothing
    N, L = n_bus(d), n_line(d)
    out = Set(outaged)
    B = zeros(N, N)
    for l in 1:L
        l in out && continue
        i, j, b = d.line_from[l], d.line_to[l], 1.0 / d.line_x[l]
        B[i, i] += b; B[j, j] += b; B[i, j] -= b; B[j, i] -= b
    end
    keep = [i for i in 1:N if i != d.ref_bus]
    X = zeros(N, N)
    X[keep, keep] = inv(B[keep, keep])
    Φ = zeros(L, N)
    for l in 1:L
        l in out && continue
        i, j, b = d.line_from[l], d.line_to[l], 1.0 / d.line_x[l]
        Φ[l, :] .= b .* (X[i, :] .- X[j, :])
    end
    return Φ
end

"""
    NetworkCache(d)

Holds the generator-to-bus map and the PTDFs of every topology used, computed on
first use (`ptdf(net, outaged)`, `gen_ptdf(net, outaged)`).
"""
struct NetworkCache
    gen_map::Matrix{Float64}                         # buses × generators
    ptdfs::Dict{Vector{Int}, Matrix{Float64}}
    gen_ptdfs::Dict{Vector{Int}, Matrix{Float64}}
    lock::ReentrantLock
end

function NetworkCache(d::LASCOPFData)
    A = zeros(n_bus(d), n_gen(d))
    for g in 1:n_gen(d)
        A[d.gen_bus[g], g] = 1.0
    end
    return NetworkCache(A, Dict{Vector{Int}, Matrix{Float64}}(), Dict{Vector{Int}, Matrix{Float64}}(),
                        ReentrantLock())
end

function ptdf(net::NetworkCache, d::LASCOPFData, outaged::AbstractVector{Int})
    key = sort(unique(collect(outaged)))
    lock(net.lock) do
        get!(net.ptdfs, key) do
            Φ = compute_ptdf(d, key)
            Φ === nothing && throw(ArgumentError("removing lines $key islands the network"))
            Φ
        end
    end
end

function gen_ptdf(net::NetworkCache, d::LASCOPFData, outaged::AbstractVector{Int})
    key = sort(unique(collect(outaged)))
    Φ = ptdf(net, d, key)
    lock(net.lock) do
        get!(() -> Φ * net.gen_map, net.gen_ptdfs, key)
    end
end

"""Line flows (MW) for dispatch `P` and bus load `load` on topology `outaged`."""
line_flows(net::NetworkCache, d::LASCOPFData, outaged, P::AbstractVector, load::AbstractVector) =
    gen_ptdf(net, d, outaged) * P .- ptdf(net, d, outaged) * load

"""
    screen_contingencies(d) -> (kept, dropped)

Splits `d.contingencies` into those that keep the network connected and those that
island it (a DC model cannot represent an island without a slack of its own).
"""
function screen_contingencies(d::LASCOPFData)
    kept, dropped = Int[], Int[]
    for l in d.contingencies
        push!(is_connected(d, [l]) ? kept : dropped, l)
    end
    return kept, dropped
end

"""
    drop_islanding_contingencies!(d) -> dropped line indices

Removes contingencies that island the network and gives their probability to the
no-outage case.
"""
function drop_islanding_contingencies!(d::LASCOPFData)
    kept, dropped = screen_contingencies(d)
    isempty(dropped) && return dropped
    keep_idx = [c for c in 1:n_cont(d) if d.contingencies[c] in kept]
    lost = sum(d.prob_cont[c + 1] for c in 1:n_cont(d) if !(c in keep_idx); init = 0.0)
    d.prob_cont = vcat(d.prob_cont[1] + lost, d.prob_cont[keep_idx .+ 1])
    d.contingencies = d.contingencies[keep_idx]
    return dropped
end

# ─────────────────────────────────────────────────────────────────────────────
# Line temperature (manuscript Section III)
# ─────────────────────────────────────────────────────────────────────────────

"""α'/β' for every line, from the convention ψ_eq(L⁽⁰⁾) = ψ_max (see ThermalParams)."""
thermal_kappa(d::LASCOPFData) = (d.thermal.psi_max - d.thermal.psi_amb) ./ d.rate_long .^ 2

"""
    temperature_coefficients(th, j) -> (e_init, a_pre, a_post, a_future)

Coefficients of the conductor temperature at the end of RND interval j
(j = 0 … Γ_RND − 1; j = 0 is the forthcoming interval), for an outage at ε:

    ψ(T_j) = e_init·ψ_init + (1 − e_init)·ψ_amb
             + (α'/β')·[ a_pre·F_pre² + a_post·F_post² + Σ_{s=1}^{j} a_future[s]·F_s² ]

where F_pre is the pre-outage flow on [0, ε), F_post the post-outage flow on [ε, δt)
of the forthcoming interval, and F_s the flow in look-ahead interval s.  This is the
closed-form solution (2a) of (1) with piecewise-constant flow, i.e. the E_Γ, E_0,
E_ε, E_τ constants of Theorem 1.  The a's add up to 1 − e_init.

By Lemma 1 the temperature is monotone between these instants, so bounding it at
every T_j bounds it over the whole RND window.
"""
function temperature_coefficients(th::ThermalParams, j::Int)
    j ≥ 0 || throw(ArgumentError("checkpoint index must be ≥ 0"))
    E, Et = thermal_coefficients(th.tau_thermal, th.dt, th.eps, j + 1)   # line_temperature.jl
    ω = j + 1
    return (E[ω], Et[1, ω], Et[2, ω], [Et[k + 2, ω] for k in 1:j])
end

"""
    thermal_coefficients(th::ThermalParams, R) -> (E_coeff, E_temp_coeff)

The (9a) coefficients for R checkpoints in the layout of `LineSolverBase`
(see solvers/line_solvers/line_temperature.jl).
"""
thermal_coefficients(th::ThermalParams, R::Integer) = thermal_coefficients(th.tau_thermal, th.dt, th.eps, R)

"""
    initial_line_temperatures(d, net) -> Vector{Float64}

`d.thermal.psi_init` if given, otherwise the equilibrium temperature (2b) of each
line's base-case flow under `p_prev`, capped at ψ_max.  The forthcoming load is
scaled to balance `p_prev` for this estimate.
"""
function initial_line_temperatures(d::LASCOPFData, net::NetworkCache)
    isempty(d.thermal.psi_init) || return copy(d.thermal.psi_init)
    ld = d.load[:, 1]
    total = sum(ld)
    ld = total > 0 ? ld .* (sum(d.p_prev) / total) : ld
    F = line_flows(net, d, Int[], d.p_prev, ld)
    ψ = d.thermal.psi_amb .+ thermal_kappa(d) .* F .^ 2
    return min.(ψ, d.thermal.psi_max)
end

"""
    line_temperature_path(th, kappa, ψ0, F_pre, F_post, F_future, R) -> temperatures at T_0 … T_{R−1}

Evaluates the closed form for one line (κ = α'/β'), used to report and to test the
temperature constraints.
"""
function line_temperature_path(th::ThermalParams, kappa::Real, ψ0::Real, F_pre::Real, F_post::Real,
                               F_future::AbstractVector{<:Real}, R::Int)
    E, Et = thermal_coefficients(th, R)
    return line_temperature_values(E, Et, kappa, ψ0, th.psi_amb, F_pre, F_post, F_future)
end
