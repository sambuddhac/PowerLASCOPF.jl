# apmp_grains.jl — coarse grains (Level 1), their network sub-problems (Level 2),
# the consensus pairs that couple them, and the direct JuMP model of a sub-problem.
#
# Coarse grains (manuscript Section V and Fig. 1)
# ───────────────────────────────────────────────
#   grain 1            forthcoming interval τ, kind :lascopf.  N−1 SCOPF for τ, plus
#                      the line-temperature limits (9a) over the RND window, plus
#                      beliefs of every train's flows in τ+1 … τ+Γ_RND−1.
#   grain (c, s)       train c = 0 … |𝓛| (c = 0: no outage), interval τ + s:
#       c ≥ 1, s ≤ Γ_RND − 1         :ed     economic dispatch (no flow limits)
#       s ≤ Γ_MRD − 1 otherwise       :opf    flows ≤ L⁽⁰⁾ on topology c
#       s = Γ_MRD                     :scopf  topology c, secure against every c' ≠ c
#
# Each grain owns its dispatch P (the :own port) and holds beliefs about its
# neighbours: the previous interval's dispatch (:prev), the next interval's dispatch of
# each train that follows it (:next, c), and, for the forthcoming grain, the flows of
# the RND look-ahead intervals (:flowbel, c, s).  ED grains expose their own flows
# (:flows) so the forthcoming grain's beliefs can be reconciled with them.
#
# Sub-problems (Level 2)
# ──────────────────────
# Grains with security constraints (:lascopf, :scopf) contain one network per topology:
# the base sub-problem (cost, CVaR, :own, :prev) and one "copy" per contingency, each
# with its own copy of P.  The Level-2 APP drives every copy to the base dispatch
# (preventive security).  For the forthcoming grain, copy c also carries the
# temperature constraints and the beliefs of train c.

using JuMP
import MathOptInterface as MOI

struct SubProblem
    outage::Vector{Int}       # lines out in this sub-problem's topology
    limit::Symbol             # :long (L⁽⁰⁾), :short (L⁽ᶜ⁾) or :none (economic dispatch)
    is_base::Bool             # holds the cost, CVaR, :own and :prev
    next_trains::Vector{Int}  # trains whose next-interval generation beliefs live here
    temp_cont::Int            # contingency (1 … |𝓛|) whose temperature limits live here; 0 = none
end

struct Grain
    id::Int
    kind::Symbol              # :lascopf, :ed, :opf, :scopf
    train::Int                # c (0 = no outage); 0 for the forthcoming grain
    step::Int                 # s, the grain is interval τ + s (0 for the forthcoming grain)
    t::Int                    # column of `load` / `pmax` (= s + 1)
    weight::Float64           # prob⁽ᶜ⁾ (1 for the forthcoming grain)
    has_prev::Bool
    has_flows::Bool
    subs::Vector{SubProblem}
end

grain_label(g::Grain) = g.kind == :lascopf ? "τ (forthcoming)" : "train $(g.train), τ+$(g.step) ($(g.kind))"

"""
    build_grains(d) -> Vector{Grain}

All coarse grains for `d`.  Contingencies must already be screened for islanding
(`drop_islanding_contingencies!`); double outages that island are left out of the
SCOPF grains' security sets.
"""
function build_grains(d::LASCOPFData)
    L, R, M = n_cont(d), d.gamma_rnd, gamma_mrd(d)
    grains = Grain[]
    subs = SubProblem[SubProblem(Int[], :long, true, [0], 0)]
    for c in 1:L
        push!(subs, SubProblem([d.contingencies[c]], :short, false, [c], c))
    end
    push!(grains, Grain(1, :lascopf, 0, 0, 1, 1.0, false, false, subs))
    for c in 0:L
        out = c == 0 ? Int[] : [d.contingencies[c]]
        w = d.prob_cont[c + 1]
        for s in 1:M
            nxt = s < M ? [c] : Int[]
            if s == M
                kind = :scopf
                gsubs = SubProblem[SubProblem(out, :long, true, nxt, 0)]
                for c2 in 1:L
                    c2 == c && continue
                    o2 = sort(unique(vcat(out, d.contingencies[c2])))
                    is_connected(d, o2) || continue
                    push!(gsubs, SubProblem(o2, :short, false, Int[], 0))
                end
            elseif c ≥ 1 && s ≤ R - 1
                kind = :ed
                gsubs = SubProblem[SubProblem(out, :none, true, nxt, 0)]
            else
                kind = :opf
                gsubs = SubProblem[SubProblem(out, :long, true, nxt, 0)]
            end
            push!(grains, Grain(length(grains) + 1, kind, c, s, s + 1, w, true, kind == :ed, gsubs))
        end
    end
    return grains
end

"""Map (train, step) → grain id for the look-ahead grains."""
grain_index(grains::Vector{Grain}) = Dict((g.train, g.step) => g.id for g in grains if g.kind != :lascopf)

"""
    ConsensusPair

One block of coupling constraints x(a, key_a) − x(b, key_b) = 0, element-wise over
units (or lines) and weather scenarios.  Generation pairs carry Λ^ADJ of (10a)/(11a);
flow pairs carry Λ^LA.
"""
struct ConsensusPair
    a::Int
    key_a::Tuple
    b::Int
    key_b::Tuple
    train::Int
end

function build_pairs(d::LASCOPFData, grains::Vector{Grain})
    idx = grain_index(grains)
    L, R, M = n_cont(d), d.gamma_rnd, gamma_mrd(d)
    pairs = ConsensusPair[]
    for c in 0:L
        first = idx[(c, 1)]
        push!(pairs, ConsensusPair(1, (:own,), first, (:prev,), c))
        push!(pairs, ConsensusPair(1, (:next, c), first, (:own,), c))
        for s in 1:(M - 1)
            a, b = idx[(c, s)], idx[(c, s + 1)]
            push!(pairs, ConsensusPair(a, (:own,), b, (:prev,), c))
            push!(pairs, ConsensusPair(a, (:next, c), b, (:own,), c))
        end
        if c ≥ 1
            for s in 1:(R - 1)
                push!(pairs, ConsensusPair(1, (:flowbel, c, s), idx[(c, s)], (:flows,), c))
            end
        end
    end
    return pairs
end

is_flow_port(key::Tuple) = key[1] in (:flowbel, :flows)

"""Proximal centre, proximal weight and linear coefficient for one port (APP terms)."""
struct PortTerms
    center::Matrix{Float64}
    beta::Matrix{Float64}
    lin::Matrix{Float64}
end

# ─────────────────────────────────────────────────────────────────────────────
# Direct (JuMP) model of a sub-problem, or of a whole grain in :joint mode
# ─────────────────────────────────────────────────────────────────────────────

mutable struct SubModel
    grain::Grain
    subs::Vector{SubProblem}
    model::JuMP.Model
    P::Matrix{VariableRef}
    ports::Dict{Tuple, Matrix}
    cost_sc::Vector{QuadExpr}
    risk_obj::Any
    psi::Union{Nothing, VariableRef}
    is_base::Bool
    has_temperature::Bool
end

default_optimizer() = optimizer_with_attributes(Ipopt.Optimizer, "print_level" => 0, "sb" => "yes",
                                                "tol" => 1e-9, "acceptable_tol" => 1e-7)

function _flow_exprs(Hg::AbstractMatrix, Hl::AbstractMatrix, P::Matrix{VariableRef},
                     loads::Vector{Vector{Float64}})
    NL, G = size(Hg)
    S = length(loads)
    F = Matrix{AffExpr}(undef, NL, S)
    for s in 1:S, l in 1:NL
        e = AffExpr(-dot(view(Hl, l, :), loads[s]))
        for g in 1:G
            h = Hg[l, g]
            abs(h) > 1e-12 && add_to_expression!(e, h, P[g, s])
        end
        F[l, s] = e
    end
    return F
end

function _ramp_pair!(m, X, Y, ramp)
    G, S = size(X)
    for g in 1:G, s in 1:S
        @constraint(m, -ramp[g] <= X[g, s] - Y[g, s] <= ramp[g])
    end
end

"""
    build_sub_model(d, net, grain, subs, psi0, kappa; optimizer) -> SubModel

One JuMP model in which all sub-problems in `subs` share a single dispatch P.  Pass one
sub-problem for Level-2 APP, or all of a grain's sub-problems for `:joint`.
"""
function build_sub_model(d::LASCOPFData, net::NetworkCache, grain::Grain, subs::Vector{SubProblem},
                         psi0::Vector{Float64}, kappa::Vector{Float64}; optimizer = default_optimizer())
    m = Model(optimizer)
    set_silent(m)
    G, S, NL, t = n_gen(d), n_scenarios(d), n_line(d), grain.t
    P = @variable(m, [g = 1:G, s = 1:S], lower_bound = d.pmin[g], upper_bound = pmax_at(d, g, t, s),
                  base_name = "P")
    loads = [load_at(d, t, s) for s in 1:S]
    for s in 1:S
        @constraint(m, sum(P[:, s]) == sum(loads[s]))          # (8c)–(8e), lossless DC
    end
    if shared_dispatch(d, t)                                     # here-and-now P⁽⁰⁾⁽⁰⁾
        for g in 1:G, s in 2:S
            @constraint(m, P[g, s] == P[g, 1])
        end
    end
    if grain.kind == :lascopf                                    # (9b) against the realised dispatch
        for g in 1:G, s in 1:S
            @constraint(m, -d.ramp[g] <= P[g, s] - d.p_prev[g] <= d.ramp[g])
        end
    end

    ports = Dict{Tuple, Matrix}()
    base_flows = nothing
    is_base = any(sb.is_base for sb in subs)
    has_temp = false
    for sb in subs
        F = _flow_exprs(gen_ptdf(net, d, sb.outage), ptdf(net, d, sb.outage), P, loads)
        lim = sb.limit == :long ? d.rate_long : sb.limit == :short ? d.rate_short : nothing
        if lim !== nothing                                       # (8f)–(8h)
            for s in 1:S, l in 1:NL
                l in sb.outage && continue
                @constraint(m, -lim[l] <= F[l, s] <= lim[l])
            end
        end
        sb.is_base && (base_flows = F)
        for c in sb.next_trains                                  # beliefs of τ+s+1, with (9b)
            N = @variable(m, [g = 1:G, s = 1:S], lower_bound = d.pmin[g],
                          upper_bound = pmax_at(d, g, t + 1, s), base_name = "Pnext$(c)")
            _ramp_pair!(m, N, P, d.ramp)
            ports[(:next, c)] = N
        end
        if sb.temp_cont > 0 && d.thermal.enforce && d.gamma_rnd ≥ 1
            _add_temperature_constraints!(m, d, net, sb, P, F, psi0, kappa, ports)
            has_temp = true
        end
    end

    cost_sc = QuadExpr[]
    risk = nothing
    psi = nothing
    if is_base
        ports[(:own,)] = P
        if grain.has_prev
            Q = @variable(m, [g = 1:G, s = 1:S], lower_bound = d.pmin[g],
                          upper_bound = pmax_at(d, g, t - 1, s), base_name = "Pprev")
            _ramp_pair!(m, P, Q, d.ramp)
            ports[(:prev,)] = Q
        end
        grain.has_flows && (ports[(:flows,)] = base_flows)
        cost_sc = [sum(d.c2[g] * P[g, s]^2 + d.c1[g] * P[g, s] + d.c0[g] for g in 1:G) for s in 1:S]
        if d.cvar.beta > 0 && d.cvar.psi_mode in (:fixed, :var)
            psi = @variable(m, base_name = "psi_k")
            risk, _, _ = add_cvar_objective!(m, [grain.weight * cost_sc[s] for s in 1:S],
                                             d.scenarios.prob, d.cvar; psi = psi)
        end
        # risk === nothing: scenario weights are supplied at every solve (`:dual`, `:grain`, β = 0)
    else
        ports[(:copy,)] = P
    end
    return SubModel(grain, subs, m, P, ports, cost_sc, risk, psi, is_base, has_temp)
end

"""
Temperature limits (9a) for contingency `sb.temp_cont`, at the end of every RND
interval, using this model's copy of the forthcoming dispatch for the pre- and
post-outage flows and belief variables for the flows of τ+1 … τ+Γ_RND−1.
"""
function _add_temperature_constraints!(m, d::LASCOPFData, net::NetworkCache, sb::SubProblem,
                                       P::Matrix{VariableRef}, F_post::Matrix{AffExpr},
                                       psi0::Vector{Float64}, kappa::Vector{Float64},
                                       ports::Dict{Tuple, Matrix})
    c = sb.temp_cont
    lout = d.contingencies[c]
    R, S, NL = d.gamma_rnd, n_scenarios(d), n_line(d)
    th = d.thermal
    loads1 = [load_at(d, 1, s) for s in 1:S]
    F_pre = _flow_exprs(gen_ptdf(net, d, Int[]), ptdf(net, d, Int[]), P, loads1)
    beliefs = Dict{Int, Matrix{VariableRef}}()
    for k in 1:(R - 1)
        X = @variable(m, [l = 1:NL, s = 1:S], lower_bound = -d.rate_short[l],
                      upper_bound = d.rate_short[l], base_name = "Fbel$(c)_$(k)")
        for s in 1:S
            fix(X[lout, s], 0.0; force = true)
        end
        ports[(:flowbel, c, k)] = X
        beliefs[k] = X
    end
    # (9a) through the formulation shared with LineSolverBase (line_temperature.jl)
    E, Et = thermal_coefficients(th, R)
    for l in 1:NL
        l == lout && continue
        for s in 1:S
            add_line_temperature_constraints!(m, E, Et, kappa[l], psi0[l], th.psi_amb, th.psi_max,
                                              F_pre[l, s], F_post[l, s], [beliefs[k][l, s] for k in 1:(R - 1)])
        end
    end
    return nothing
end

function _add_prox!(obj::QuadExpr, X::AbstractMatrix, pt::PortTerms)
    for i in eachindex(X)
        b = pt.beta[i]
        b > 0 && add_to_expression!(obj, 0.5 * b * (X[i] - pt.center[i])^2)
        pt.lin[i] != 0 && add_to_expression!(obj, pt.lin[i] * X[i])
    end
    return obj
end

"""
Set the objective: risk-weighted cost (base only) + Level-1 port terms + Level-2 terms on P.
`scen_weight[s]` multiplies the scenario cost when the sub-problem has no CVaR
variables of its own (`:dual` mode and β = 0); it already contains prob⁽ᶜ⁾.
"""
function set_objective_terms!(sm::SubModel, terms::Dict{Tuple, PortTerms}, inner::Union{Nothing, PortTerms},
                              scen_weight::AbstractVector{<:Real} = Float64[])
    obj = QuadExpr()
    if sm.risk_obj !== nothing
        add_to_expression!(obj, sm.risk_obj)
    elseif sm.is_base
        for (s, c) in enumerate(sm.cost_sc)
            add_to_expression!(obj, scen_weight[s], c)
        end
    end
    for (key, X) in sm.ports
        pt = get(terms, key, nothing)
        pt === nothing || _add_prox!(obj, X, pt)
    end
    inner === nothing || _add_prox!(obj, sm.P, inner)
    @objective(sm.model, Min, obj)
    return nothing
end

const _GOOD_STATUS = (MOI.OPTIMAL, MOI.LOCALLY_SOLVED, MOI.ALMOST_OPTIMAL, MOI.ALMOST_LOCALLY_SOLVED)

"""
    _optimize_robust!(m) -> Bool

`optimize!`, then up to two retries if the status is not optimal: from a cold start
(a stale warm start can strand Ipopt), then with Ipopt's adaptive barrier update.  The
CVaR epigraph V ≥ C − Ψ, V ≥ 0 is degenerate at its kink, and the default monotone μ
update occasionally reports a convex, feasible model as locally infeasible.  The
adaptive setting is kept for later solves of the same model.
"""
function _optimize_robust!(m::JuMP.Model)
    optimize!(m)
    termination_status(m) in _GOOD_STATUS && return true
    vars = all_variables(m)
    set_start_value.(vars, nothing)
    optimize!(m)
    termination_status(m) in _GOOD_STATUS && return true
    try
        set_attribute(m, "mu_strategy", "adaptive")
    catch
        return false                                   # not Ipopt
    end
    optimize!(m)
    return termination_status(m) in _GOOD_STATUS
end

"""
    solve_sub!(sm) -> (ok, status, port_values, weighted_cost_per_scenario)

Solves and reads back every port.  The primal solution is kept as the next start point.
"""
function solve_sub!(sm::SubModel)
    ok = _optimize_robust!(sm.model)
    st = termination_status(sm.model)
    vals = Dict{Tuple, Matrix{Float64}}()
    cost = Float64[]
    if ok
        for (k, X) in sm.ports
            vals[k] = value.(X)
        end
        sm.is_base && (cost = sm.grain.weight .* value.(sm.cost_sc))
        vars = all_variables(sm.model)
        x = value.(vars)                     # read everything before modifying the model
        set_start_value.(vars, x)
    end
    return ok, st, vals, cost
end
