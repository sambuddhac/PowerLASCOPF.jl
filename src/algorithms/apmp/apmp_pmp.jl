# apmp_pmp.jl — Level 3: ADMM proximal message passing (PMP) over devices and nets
#
# Kraning, Chu, Lavaei & Boyd, "Dynamic network energy management via proximal message
# passing" (2013), DC network with phase angles.  Every device has terminals; every
# terminal sits on one net (bus).  A net requires Σ p_t = 0 and equal phase angles at
# its terminals.  Scaled-form iteration k → k+1:
#
#   device d:  (p_d, θ_d) ← argmin  f_d(p_d, θ_d) + (ρ/2)‖p_d − (p_d − p̄ − u)‖²
#                                                + (ρ/2)‖θ_d − (θ̄ − v)‖²
#   net n:     p̄_n = mean of its terminal powers,   θ̄_n = mean of its terminal angles
#              u_n ← u_n + p̄_n,   v_t ← v_t + (θ_t − θ̄_n)
#
# p_t is the power the device draws from the net (p.u.): a generator has p = −P/base,
# a load p = D/base, a line p₁ = −p₂ = f = (θ₁ − θ₂)/x.  All device updates are closed
# form or a one-dimensional convex search, so a PMP iteration costs O(#terminals).
#
# Used when `APMPConfig.inner_solver = :pmp`.  The generator update includes every
# APP term the outer layers put on P (Level 1 and Level 2), and the next/previous-
# interval beliefs, which are minimised out analytically.  The line update includes
# the APP terms on line flows (ED grains).  CVaR enters through scenario weights on the
# generation cost (see `risk_weights` in cvar_risk.jl).
#
# The τ grain is handled too.  Its forthcoming dispatch is shared by the weather
# scenarios (here-and-now): the scenario networks iterate together and each generator
# takes one proximal step for all of them (`pmp_solve_multi!`, shared = true).  In its
# post-contingency sub-problems every line is the line-temperature device of
# LineSolverBase — post-outage flow plus look-ahead flow beliefs under (9a) — updated by
# `thermal_line_prox!` (solvers/line_solvers/line_temperature.jl).  Only an outage
# inside the interval (ε > 0), whose pre-outage flows belong to another network, is
# solved directly by JuMP (see `_needs_direct`).

"""A next/previous-interval belief B with (β/2)(B − c)² + λ·B, lo ≤ B ≤ hi, |B − P| ≤ R."""
struct BeliefTerm
    beta::Float64
    center::Float64
    lin::Float64
    lo::Float64
    hi::Float64
    ramp::Float64
end

_belief_target(b::BeliefTerm) = b.center - b.lin / b.beta

function _belief_value(b::BeliefTerm, P::Float64)
    lo, hi = max(b.lo, P - b.ramp), min(b.hi, P + b.ramp)
    return clamp(_belief_target(b), lo, hi)
end

# d/dP of the belief's optimal value (envelope theorem: only the ramp bound moves with P).
function _belief_slope(b::BeliefTerm, P::Float64)
    target = _belief_target(b)
    if P - b.ramp > b.lo && target < P - b.ramp
        return b.beta * (P - b.ramp - target)
    elseif P + b.ramp < b.hi && target > P + b.ramp
        return b.beta * (P + b.ramp - target)
    end
    return 0.0
end

"""Generator device in one PMP solve: q2·P² + q1·P on [lo, hi], plus beliefs."""
struct GenDevice
    lo::Float64
    hi::Float64
    q2::Float64
    q1::Float64
    beliefs::Vector{BeliefTerm}
end

"""argmin over P of q2·P² + q1·P + Σ beliefs + (κ/2)(P − z)², by bisection on the derivative."""
function _gen_prox(gd::GenDevice, κ::Float64, z::Float64)
    lo, hi = gd.lo, gd.hi
    for b in gd.beliefs                       # keep every belief's interval non-empty
        lo = max(lo, b.lo - b.ramp)
        hi = min(hi, b.hi + b.ramp)
    end
    lo > hi && return 0.5 * (lo + hi)
    deriv(P) = 2gd.q2 * P + gd.q1 + κ * (P - z) + sum(_belief_slope(b, P) for b in gd.beliefs; init = 0.0)
    deriv(lo) ≥ 0 && return lo
    deriv(hi) ≤ 0 && return hi
    a, c = lo, hi
    for _ in 1:100
        mid = 0.5 * (a + c)
        deriv(mid) > 0 ? (c = mid) : (a = mid)
        c - a < 1e-11 * max(1.0, abs(mid)) && break
    end
    return 0.5 * (a + c)
end

"""Topology of one network sub-problem for PMP (terminal ↔ net incidence)."""
struct PMPNetwork
    nnet::Int
    nline::Int
    term_net::Vector{Int}
    gen_term::Vector{Int}
    load_term::Vector{Int}
    load_bus::Vector{Int}
    line_ids::Vector{Int}
    line_t1::Vector{Int}
    line_t2::Vector{Int}
    line_b::Vector{Float64}
    ref_term::Int
    net_size::Vector{Int}
end

function PMPNetwork(d::LASCOPFData, outage::AbstractVector{Int})
    N = n_bus(d)
    term_net = Int[]
    addterm(n) = (push!(term_net, n); length(term_net))
    gen_term = [addterm(d.gen_bus[g]) for g in 1:n_gen(d)]
    load_bus = [n for n in 1:N if any(!=(0.0), d.load[n, :])]
    load_term = [addterm(n) for n in load_bus]
    out = Set(outage)
    line_ids = [l for l in 1:n_line(d) if !(l in out)]
    line_t1 = [addterm(d.line_from[l]) for l in line_ids]
    line_t2 = [addterm(d.line_to[l]) for l in line_ids]
    line_b = [1.0 / d.line_x[l] for l in line_ids]
    ref_term = addterm(d.ref_bus)
    net_size = zeros(Int, N)
    for n in term_net
        net_size[n] += 1
    end
    return PMPNetwork(N, n_line(d), term_net, gen_term, load_term, load_bus, line_ids, line_t1, line_t2, line_b,
                      ref_term, net_size)
end

"""Warm-startable PMP iterate for one scenario (μ_line: multipliers of the thermal line devices)."""
mutable struct PMPState
    p::Vector{Float64}
    θ::Vector{Float64}
    u::Vector{Float64}
    v::Vector{Float64}
    rho::Float64
    mu_line::Matrix{Float64}
end

PMPState(pn::PMPNetwork, rho::Float64) =
    PMPState(zeros(length(pn.term_net)), zeros(length(pn.term_net)), zeros(pn.nnet),
             zeros(length(pn.term_net)), rho, zeros(0, 0))

"""
    ThermalLineData

Level-3 data of the lines of one post-contingency network that carry the temperature
limits (9a) — the same problem as `LineSolverBase`: the line's post-outage flow F and its
look-ahead flow beliefs B_1 … B_m (m = Γ_RND − 1) with

    Σ_rows A[ω, ·]·(F, B)² ≤ rhs[ω, i]   (ω = 1 … Γ_RND),   |F| ≤ rating,   |B_k| ≤ UB[i]

and the APP terms (hB/2)·B² − gB·B on the beliefs.  Index i runs over the network's
in-service lines.
"""
struct ThermalLineData
    A::Matrix{Float64}
    rhs::Matrix{Float64}
    UB::Vector{Float64}
    hB::Matrix{Float64}
    gB::Matrix{Float64}
end

"""
    pmp_solve!(pn, st, gens, loads_mw, line_lim_mw, line_terms, base; max_iter, tol)
        -> (P_mw, flows_mw, iterations, converged)

`line_terms` is `nothing` or a tuple (beta, center, lin) of vectors over the network's
in-service lines, holding APP terms on the line flows in MW.
"""
function pmp_solve!(pn::PMPNetwork, st::PMPState, gens::Vector{GenDevice}, loads_mw::Vector{Float64},
                    line_lim_mw::Vector{Float64}, line_terms, base::Float64;
                    max_iter::Int = 20000, tol::Float64 = 1e-6, adapt::Bool = true)
    P, flows, _, k, conv = pmp_solve_multi!(pn, [st], [gens], [loads_mw], line_lim_mw, Any[line_terms], Any[nothing],
                                            base; max_iter = max_iter, tol = tol, adapt = adapt)
    return P[:, 1], flows[:, 1], k, conv
end

"""
    pmp_solve_multi!(pn, sts, gens, loads, line_lim_mw, line_terms, therm, base; shared = false, ...)
        -> (P_mw, flows_mw, beliefs, iterations, converged)

PMP on one network topology for several weather scenarios at once (`sts[s]`,
`gens[s]`, …).  With `shared = true` every generator has one output for all scenarios
(the here-and-now forthcoming dispatch): its device update minimises the sum of the
scenario objectives plus Σ_s (κ_s/2)(P − z_s)², i.e. one proximal step with
κ = Σ κ_s and z = Σ κ_s z_s / κ.  `therm[s]` is `nothing` or a `ThermalLineData`; the
lines then take the update `thermal_line_prox!` and `beliefs[s]` (m × in-service lines)
returns their look-ahead flow beliefs in MW.
"""
function pmp_solve_multi!(pn::PMPNetwork, sts::Vector{PMPState}, gens::Vector{Vector{GenDevice}},
                          loads::Vector{Vector{Float64}}, line_lim_mw::Vector{Float64}, line_terms::Vector,
                          therm::Vector, base::Float64; shared::Bool = false,
                          max_iter::Int = 20000, tol::Float64 = 1e-6, adapt::Bool = true)
    S = length(sts)
    tn = pn.term_net
    nt = length(tn)
    G = length(gens[1])
    nli = length(pn.line_ids)
    pbar = [zeros(pn.nnet) for _ in 1:S]
    θbar = [zeros(pn.nnet) for _ in 1:S]
    θbar_old = [zeros(pn.nnet) for _ in 1:S]
    prev_dev = [zeros(nt) for _ in 1:S]
    for s in 1:S
        _net_means!(pbar[s], θbar[s], sts[s].p, sts[s].θ, pn)
    end
    beliefs = [therm[s] === nothing ? zeros(0, nli) : zeros(size(therm[s].hB, 1), nli) for s in 1:S]
    for s in 1:S
        th = therm[s]
        th === nothing && continue
        size(sts[s].mu_line) == (size(th.A, 1), nli) || (sts[s].mu_line = zeros(size(th.A, 1), nli))
    end
    combined = shared ? [GenDevice(maximum(gens[s][i].lo for s in 1:S), minimum(gens[s][i].hi for s in 1:S),
                                   sum(gens[s][i].q2 for s in 1:S), sum(gens[s][i].q1 for s in 1:S),
                                   reduce(vcat, (gens[s][i].beliefs for s in 1:S))) for i in 1:G] : GenDevice[]
    mmax = maximum((size(b, 1) for b in beliefs); init = 0)
    ybuf, hbuf, gbuf, ubuf = zeros(mmax + 1), zeros(mmax + 1), zeros(mmax + 1), zeros(mmax + 1)
    converged = false
    k = 0
    for outer in 1:max_iter
        k = outer
        for s in 1:S
            st = sts[s]
            for t in 1:nt
                prev_dev[s][t] = st.p[t] - pbar[s][tn[t]]
            end
            copyto!(θbar_old[s], θbar[s])
        end
        # ── generator devices (Jacobi: all use the net values of iteration k) ──
        for i in 1:G
            t = pn.gen_term[i]; n = tn[t]
            if shared
                κtot, zsum = 0.0, 0.0
                for s in 1:S
                    st = sts[s]
                    κ = st.rho / base^2
                    κtot += κ
                    zsum += κ * (-(st.p[t] - pbar[s][n] - st.u[n]) * base)
                end
                P = _gen_prox(combined[i], κtot, zsum / κtot)
                for s in 1:S
                    sts[s].p[t] = -P / base
                    sts[s].θ[t] = θbar[s][n] - sts[s].v[t]
                end
            else
                for s in 1:S
                    st = sts[s]
                    a = st.p[t] - pbar[s][n] - st.u[n]
                    P = _gen_prox(gens[s][i], st.rho / base^2, -a * base)
                    st.p[t] = -P / base
                    st.θ[t] = θbar[s][n] - st.v[t]
                end
            end
        end
        for s in 1:S
            st = sts[s]
            p, θ, u, v = st.p, st.θ, st.u, st.v
            ρ = st.rho
            for (i, t) in enumerate(pn.load_term)
                p[t] = loads[s][i] / base
                θ[t] = θbar[s][tn[t]] - v[t]
            end
            p[pn.ref_term] = 0.0
            θ[pn.ref_term] = 0.0
            lt = line_terms[s]
            th = therm[s]
            for (i, l) in enumerate(pn.line_ids)
                t1, t2 = pn.line_t1[i], pn.line_t2[i]
                n1, n2 = tn[t1], tn[t2]
                a1 = p[t1] - pbar[s][n1] - u[n1]
                a2 = p[t2] - pbar[s][n2] - u[n2]
                c1 = θbar[s][n1] - v[t1]
                c2 = θbar[s][n2] - v[t2]
                b = pn.line_b[i]
                coef = ρ * (2.0 + 1.0 / (2b^2))
                rhs = ρ * (a1 - a2 + (c1 - c2) / (2b))
                if lt !== nothing
                    β, ctr, lin = lt[1][i], lt[2][i], lt[3][i]
                    coef += β * base^2
                    rhs += β * base * ctr - lin * base
                end
                lim = line_lim_mw[l] / base
                if th !== nothing
                    # line device with temperature limits (9a): flow F and beliefs B in MW
                    m = size(th.hB, 1)
                    y = view(ybuf, 1:(m + 1)); h = view(hbuf, 1:(m + 1)); g = view(gbuf, 1:(m + 1)); U = view(ubuf, 1:(m + 1))
                    h[1] = coef / base^2; g[1] = rhs / base; U[1] = isfinite(lim) ? lim * base : 1e12
                    for kk in 1:m
                        h[kk + 1] = max(th.hB[kk, i], 1e-12); g[kk + 1] = th.gB[kk, i]; U[kk + 1] = th.UB[i]
                    end
                    thermal_line_prox!(y, view(st.mu_line, :, i), h, g, U, th.A, view(th.rhs, :, i))
                    f = y[1] / base
                    for kk in 1:m
                        beliefs[s][kk, i] = y[kk + 1]
                    end
                else
                    f = rhs / coef
                    isfinite(lim) && (f = clamp(f, -lim, lim))
                end
                σ = c1 + c2
                dd = f / b
                p[t1] = f; p[t2] = -f
                θ[t1] = 0.5 * (σ + dd); θ[t2] = 0.5 * (σ - dd)
            end
        end
        # ── net updates and residuals ──
        all_ok = true
        for s in 1:S
            st = sts[s]
            p, θ, u, v = st.p, st.θ, st.u, st.v
            _net_means!(pbar[s], θbar[s], p, θ, pn)
            r2 = 0.0; s2 = 0.0
            for t in 1:nt
                n = tn[t]
                v[t] += θ[t] - θbar[s][n]
                r2 += pbar[s][n]^2 + (θ[t] - θbar[s][n])^2
                s2 += ((p[t] - pbar[s][n]) - prev_dev[s][t])^2 + (θbar[s][n] - θbar_old[s][n])^2
            end
            u .+= pbar[s]
            r, sd = sqrt(r2), st.rho * sqrt(s2)
            all_ok &= (r < tol && sd < tol)
            if adapt && outer % 25 == 0              # residual balancing, rescale scaled duals
                if r > 10sd
                    st.rho *= 2.0; u ./= 2.0; v ./= 2.0
                elseif sd > 10r
                    st.rho /= 2.0; u .*= 2.0; v .*= 2.0
                end
            end
        end
        if all_ok
            converged = true
            break
        end
    end
    P = [-sts[s].p[pn.gen_term[i]] * base for i in 1:G, s in 1:S]
    flows = zeros(pn.nline, S)
    for s in 1:S, (i, l) in enumerate(pn.line_ids)
        flows[l, s] = sts[s].p[pn.line_t1[i]] * base
    end
    return P, flows, beliefs, k, converged
end

function _net_means!(pbar, θbar, p, θ, pn::PMPNetwork)
    fill!(pbar, 0.0); fill!(θbar, 0.0)
    for (t, n) in enumerate(pn.term_net)
        pbar[n] += p[t]; θbar[n] += θ[t]
    end
    for n in 1:pn.nnet
        if pn.net_size[n] > 0
            pbar[n] /= pn.net_size[n]; θbar[n] /= pn.net_size[n]
        end
    end
    return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# A sub-problem solved by PMP, with the same interface as the JuMP SubModel
# ─────────────────────────────────────────────────────────────────────────────

mutable struct PMPSubModel
    grain::Grain
    sub::SubProblem
    pn::PMPNetwork
    states::Vector{PMPState}
    is_base::Bool
    port_keys::Vector{Tuple}
    last_iterations::Int
    all_converged::Bool
    make_direct::Any       # () -> SubModel, used when PMP hits its iteration limit
    direct::Any            # that SubModel once built; the sub-problem stays on it
    psi0::Vector{Float64}  # initial conductor temperatures (thermal line devices)
    kappa::Vector{Float64}
end

# The sub-problem carries the temperature limits (9a) on its lines: the τ grain's
# post-contingency sub-problem of train c.
_thermal_sub(d::LASCOPFData, sb::SubProblem) = sb.temp_cont > 0 && d.thermal.enforce && d.gamma_rnd ≥ 1

function PMPSubModel(d::LASCOPFData, g::Grain, sb::SubProblem, rho::Float64;
                     psi0::Vector{Float64} = Float64[], kappa::Vector{Float64} = Float64[])
    pn = PMPNetwork(d, sb.outage)
    keys = Tuple[]
    if sb.is_base
        push!(keys, (:own,))
        g.has_prev && push!(keys, (:prev,))
        g.has_flows && push!(keys, (:flows,))
    else
        push!(keys, (:copy,))
    end
    for c in sb.next_trains
        push!(keys, (:next, c))
    end
    if _thermal_sub(d, sb)
        isempty(psi0) && throw(ArgumentError("PMPSubModel: a sub-problem with temperature limits needs psi0 and kappa"))
        for k in 1:(d.gamma_rnd - 1)
            push!(keys, (:flowbel, sb.temp_cont, k))
        end
    end
    return PMPSubModel(g, sb, pn, [PMPState(pn, rho) for _ in 1:n_scenarios(d)], sb.is_base, keys, 0, true,
                       nothing, nothing, psi0, kappa)
end

"""Fold any number of (β/2)(x − c)² + λx terms into q2·x² + q1·x."""
function _fold_quadratic(terms::Vector{PortTerms}, i::Int)
    q2, q1 = 0.0, 0.0
    for pt in terms
        q2 += 0.5 * pt.beta[i]
        q1 += -pt.beta[i] * pt.center[i] + pt.lin[i]
    end
    return q2, q1
end

function _thermal_line_data(pm::PMPSubModel, d::LASCOPFData, terms::Dict{Tuple, PortTerms}, s::Int)
    sb, pn, th = pm.sub, pm.pn, d.thermal
    R = d.gamma_rnd
    m = R - 1
    c = sb.temp_cont
    E, Et = thermal_coefficients(th, R)
    A = zeros(R, m + 1)
    for ω in 1:R
        A[ω, 1] = Et[2, ω]
        for k in 1:(ω - 1)
            A[ω, k + 1] = Et[k + 2, ω]
        end
    end
    nli = length(pn.line_ids)
    rhs = zeros(R, nli)
    UB = zeros(nli)
    hB = zeros(m, nli)
    gB = zeros(m, nli)
    for (i, l) in enumerate(pn.line_ids)
        rhs[:, i] = temperature_rhs(E, pm.kappa[l], pm.psi0[l], th.psi_amb, th.psi_max)
        UB[i] = d.rate_short[l]
        for k in 1:m
            pt = get(terms, (:flowbel, c, k), nothing)
            pt === nothing && continue
            β = pt.beta[l, s]
            hB[k, i] = β
            gB[k, i] = β * pt.center[l, s] - pt.lin[l, s]
        end
    end
    return ThermalLineData(A, rhs, UB, hB, gB)
end

"""
    solve_pmp_sub!(pm, d, terms, inner, cost_weight) -> (ok, status, ports, weighted_cost)

`cost_weight[s]` multiplies the generation cost of scenario s (grain weight × risk
weight); it is ignored for copies, which carry no cost.  A grain whose forthcoming
dispatch is shared by the weather scenarios runs all scenario networks together with
one generator device per unit; a sub-problem with temperature limits uses the thermal
line devices.
"""
function solve_pmp_sub!(pm::PMPSubModel, d::LASCOPFData, terms::Dict{Tuple, PortTerms},
                        inner::Union{Nothing, PortTerms}, cost_weight::Vector{Float64};
                        max_iter::Int = 20000, tol::Float64 = 1e-6)
    g, sb = pm.grain, pm.sub
    G, S, NL, t = n_gen(d), n_scenarios(d), n_line(d), g.t
    own_key = pm.is_base ? (:own,) : (:copy,)
    ports = Dict{Tuple, Matrix{Float64}}(k => zeros(is_flow_port(k) ? NL : G, S) for k in pm.port_keys)
    cost = zeros(S)
    lim = sb.limit == :long ? d.rate_long : sb.limit == :short ? d.rate_short : fill(Inf, NL)
    thermal = _thermal_sub(d, sb)
    gens_s = Vector{Vector{GenDevice}}(undef, S)
    loads_s = Vector{Vector{Float64}}(undef, S)
    lterms_s = Vector{Any}(undef, S)
    therm_s = Vector{Any}(undef, S)
    for s in 1:S
        gens = GenDevice[]
        for gi in 1:G
            idx = LinearIndices((G, S))[gi, s]
            lo, hi = d.pmin[gi], pmax_at(d, gi, t, s)
            if g.kind == :lascopf
                lo = max(lo, d.p_prev[gi] - d.ramp[gi]); hi = min(hi, d.p_prev[gi] + d.ramp[gi])
            end
            on_p = PortTerms[]
            haskey(terms, own_key) && push!(on_p, terms[own_key])
            inner === nothing || push!(on_p, inner)
            q2, q1 = _fold_quadratic(on_p, idx)
            if pm.is_base
                w = cost_weight[s]
                q2 += w * d.c2[gi]; q1 += w * d.c1[gi]
            end
            bel = BeliefTerm[]
            for c in sb.next_trains
                pt = terms[(:next, c)]
                push!(bel, BeliefTerm(pt.beta[idx], pt.center[idx], pt.lin[idx], d.pmin[gi],
                                      pmax_at(d, gi, t + 1, s), d.ramp[gi]))
            end
            if pm.is_base && g.has_prev
                pt = terms[(:prev,)]
                push!(bel, BeliefTerm(pt.beta[idx], pt.center[idx], pt.lin[idx], d.pmin[gi],
                                      pmax_at(d, gi, t - 1, s), d.ramp[gi]))
            end
            push!(gens, GenDevice(lo, hi, q2, q1, bel))
        end
        gens_s[s] = gens
        loads_s[s] = load_at(d, t, s)[pm.pn.load_bus]
        lterms_s[s] = nothing
        if pm.is_base && g.has_flows && haskey(terms, (:flows,))
            pt = terms[(:flows,)]
            ids = pm.pn.line_ids
            lterms_s[s] = ([pt.beta[l, s] for l in ids], [pt.center[l, s] for l in ids], [pt.lin[l, s] for l in ids])
        end
        therm_s[s] = thermal ? _thermal_line_data(pm, d, terms, s) : nothing
    end
    pm.all_converged = true
    pm.last_iterations = 0
    P = zeros(G, S); flows = zeros(NL, S); bel = Vector{Matrix{Float64}}(undef, S)
    if shared_dispatch(d, t) && S > 1
        P, flows, bel, its, conv = pmp_solve_multi!(pm.pn, pm.states, gens_s, loads_s, lim, lterms_s, therm_s,
                                                    d.base_mva; shared = true, max_iter = max_iter, tol = tol)
        pm.last_iterations, pm.all_converged = its, conv
    else
        for s in 1:S
            Ps, fs, bs, its, conv = pmp_solve_multi!(pm.pn, [pm.states[s]], [gens_s[s]], [loads_s[s]], lim,
                                                     Any[lterms_s[s]], Any[therm_s[s]], d.base_mva;
                                                     max_iter = max_iter, tol = tol)
            P[:, s] = Ps[:, 1]; flows[:, s] = fs[:, 1]; bel[s] = bs[1]
            pm.last_iterations = max(pm.last_iterations, its)
            pm.all_converged &= conv
        end
    end
    for s in 1:S
        gens = gens_s[s]
        ports[own_key][:, s] = P[:, s]
        haskey(ports, (:flows,)) && (ports[(:flows,)][:, s] = flows[:, s])
        bi = 0
        for c in sb.next_trains
            bi += 1
            ports[(:next, c)][:, s] = [_belief_value(gens[gi].beliefs[bi], P[gi, s]) for gi in 1:G]
        end
        if pm.is_base && g.has_prev
            bi += 1
            ports[(:prev,)][:, s] = [_belief_value(gens[gi].beliefs[bi], P[gi, s]) for gi in 1:G]
        end
        if thermal
            for k in 1:(d.gamma_rnd - 1), (i, l) in enumerate(pm.pn.line_ids)
                ports[(:flowbel, sb.temp_cont, k)][l, s] = bel[s][k, i]
            end
        end
        pm.is_base && (cost[s] = g.weight * sum(d.c2[gi] * P[gi, s]^2 + d.c1[gi] * P[gi, s] + d.c0[gi] for gi in 1:G))
    end
    status = pm.all_converged ? :PMP_CONVERGED : :PMP_ITERATION_LIMIT
    return true, status, ports, pm.is_base ? cost : Float64[]
end
