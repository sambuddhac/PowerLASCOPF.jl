# apmp_coordinator.jl — Level 1 (APP across coarse grains) and Level 2 (APP across the
# base/contingency sub-problems of a security-constrained grain)
#
# APP update for one coupling block x_a − x_b = 0 with multiplier Λ (Cohen 1980;
# manuscript (10a), (11a)):
#
#   grain a minimises  f_a(x_a) + (β/2)‖x_a − x_a^μ‖² + γ⟨x_a, x_a^μ − x_b^μ⟩ + ⟨Λ^μ, x_a⟩
#   grain b minimises  f_b(x_b) + (β/2)‖x_b − x_b^μ‖² + γ⟨x_b, x_b^μ − x_a^μ⟩ − ⟨Λ^μ, x_b⟩
#   then               Λ^{μ+1} = Λ^μ + α·(x_a^{μ+1} − x_b^{μ+1})
#
# All grains are solved with the iterate-μ values of their neighbours (Jacobi), so they
# are independent within an iteration and can run in parallel.
#
# Parameter choice.  A variable that appears in several coupling blocks gets
# β_v = 2·Σ γ_p (Gershgorin bound on γ·AᵀA, which keeps the auxiliary function
# dominant), and α_p = γ_p.  γ_p is scaled by prob⁽ᶜ⁾ of the train the block belongs
# to: a train grain's cost is weighted by prob⁽ᶜ⁾, so scaling its APP terms the same way
# keeps every grain equally well conditioned.

using Printf

"""
    APMPConfig(; kwargs...)

* `gamma` γ₀ (0 → automatic: the median of 2·c2 over units with c2 > 0).
* `beta_factor`, `alpha_factor`: multiply the default β_v and α_p (keep ≥ 1 and ≤ 1).
* `max_iter`, `tol`: Level-1 iterations; converged when the largest consensus mismatch
  and the largest change of any coupled value are both below `tol` (MW).
* `level2`: `:app` decomposes security-constrained grains into base + contingency
  sub-problems (the manuscript's second APP layer); `:joint` solves each grain as one model.
* `inner_max_iter`, `inner_tol`: Level-2 iterations per Level-1 iteration (warm-started).
* `inner_solver`: `:direct` (JuMP/Ipopt) or `:pmp` (Level-3 ADMM-PMP over devices).
* `parallel`: how the grains of an iteration are solved — `:serial`, `:threads`
  (`Threads.nthreads()` threads), or `:distributed` (on the Distributed workers, which
  keep their grains' models between iterations; see `apmp_setup_workers`).
  `threaded = true` is the older spelling of `parallel = :threads`.
* `apmp_levels!(cfg, 1 | 2 | 3)` sets `level2` and `inner_solver` for a decomposition depth.
* `pmp_rho`, `pmp_max_iter`, `pmp_tol`: Level-3 ADMM penalty, iteration limit and
  per-unit residual tolerance.  A sub-problem that reaches the limit is solved by
  JuMP/Ipopt from then on (counted in `history[k].pmp_fallbacks`).  PMP solutions are inexact; keep `pmp_tol` well below
  `tol`/base_MVA, and `inner_max_iter` ≥ 10 with `level2 = :app`.
* `risk_step`: dimensionless step of the CVaR dual weights q (`psi_mode = :dual` or
  `:grain`; see `tail_weight_step`) and of the multipliers μ of the split modes in
  `:pmp` mode.
"""
Base.@kwdef mutable struct APMPConfig
    gamma::Float64 = 0.0
    beta_factor::Float64 = 1.0
    alpha_factor::Float64 = 1.0
    prob_floor::Float64 = 1e-3
    max_iter::Int = 3000
    tol::Float64 = 1e-2
    level2::Symbol = :app
    inner_max_iter::Int = 10              # Level-2 APP passes per Level-1 iteration (warm-started)
    inner_tol::Float64 = 1e-3
    inner_solver::Symbol = :direct
    threaded::Bool = false
    parallel::Symbol = :serial            # :serial, :threads or :distributed
    verbose::Bool = true
    print_every::Int = 50
    optimizer::Any = default_optimizer()
    pmp_rho::Float64 = 1.0
    pmp_max_iter::Int = 5000              # then the sub-problem falls back to JuMP/Ipopt
    pmp_tol::Float64 = 1e-5                # per-unit residual (1e-5 pu = 1e-3 MW on 100 MVA)
    risk_step::Float64 = 0.2
end

mutable struct GrainState
    grain::Grain
    models::Vector{Any}                  # SubModel or PMPSubModel; models[1] is the base
    inner_lambda::Vector{Matrix{Float64}}
    inner_P::Vector{Matrix{Float64}}
    psi_k::Float64
    mu::Vector{Float64}                  # tail multipliers: q = pr·μ/α (:dual, or :pmp split modes)
    cost_sc::Vector{Float64}             # prob⁽ᶜ⁾-weighted grain cost per scenario
    ports::Dict{Tuple, Matrix{Float64}}
    inner_iters::Int
    inner_residual::Float64
end

# PMP covers every sub-problem (shared here-and-now dispatch: one generator device for
# all scenarios; temperature limits: the thermal line devices) except an outage inside
# the forthcoming interval (ε > 0), whose pre-outage flows live in the base network.
_needs_direct(d::LASCOPFData, g::Grain, sb::SubProblem) =
    sb.temp_cont > 0 && d.thermal.enforce && d.thermal.eps > 0

function _build_state(d::LASCOPFData, net::NetworkCache, g::Grain, cfg::APMPConfig,
                      psi0::Vector{Float64}, kappa::Vector{Float64}, P_init::Matrix{Float64})
    models = Any[]
    use_pmp(sb) = cfg.inner_solver == :pmp && !_needs_direct(d, g, sb)
    function pmp_model(sb)
        pm = PMPSubModel(d, g, sb, cfg.pmp_rho; psi0 = psi0, kappa = kappa)
        pm.make_direct = () -> build_sub_model(d, net, g, [sb], psi0, kappa; optimizer = cfg.optimizer)
        return pm
    end
    if cfg.level2 == :joint || length(g.subs) == 1
        if length(g.subs) == 1 && use_pmp(g.subs[1])
            push!(models, pmp_model(g.subs[1]))
        else
            push!(models, build_sub_model(d, net, g, g.subs, psi0, kappa; optimizer = cfg.optimizer))
        end
    else
        for sb in g.subs
            push!(models, use_pmp(sb) ? pmp_model(sb) :
                                        build_sub_model(d, net, g, [sb], psi0, kappa; optimizer = cfg.optimizer))
        end
    end
    J = length(models)
    S = n_scenarios(d)
    return GrainState(g, models, [zeros(size(P_init)) for _ in 1:J], [copy(P_init) for _ in 1:J],
                      0.0, ones(S), zeros(S), Dict{Tuple, Matrix{Float64}}(), 0, 0.0)
end

# Scenario weights of the grain's cost: prob⁽ᶜ⁾·pr·((1 − β) + (β/α)·μ) = prob⁽ᶜ⁾·((1 − β)·pr + β·q)
function _scenario_weights(st::GrainState, d::LASCOPFData)
    s = d.cvar
    return st.grain.weight .* d.scenarios.prob .* ((1.0 - s.beta) .+ (s.beta / s.alpha) .* st.mu)
end

function _solve_model!(sm::SubModel, terms, inner, st::GrainState, d::LASCOPFData, cfg::APMPConfig)
    if sm.psi !== nothing && d.cvar.psi_mode != :grain
        fix(sm.psi, st.psi_k; force = true)
    end
    set_objective_terms!(sm, terms, inner, _scenario_weights(st, d))
    return solve_sub!(sm)
end

# ADMM-PMP converges slowly on sub-problems whose limits bind hard (e.g. double-outage
# copies at the short-term rating).  A sub-problem that reaches `pmp_max_iter` is solved
# directly from then on, so one stubborn sub-problem cannot stall every outer iteration.
function _solve_model!(pm::PMPSubModel, terms, inner, st::GrainState, d::LASCOPFData, cfg::APMPConfig)
    pm.direct === nothing || return _solve_model!(pm.direct, terms, inner, st, d, cfg)
    out = solve_pmp_sub!(pm, d, terms, inner, _scenario_weights(st, d);
                         max_iter = cfg.pmp_max_iter, tol = cfg.pmp_tol)
    if out[2] == :PMP_ITERATION_LIMIT && pm.make_direct !== nothing
        pm.direct = pm.make_direct()
        return _solve_model!(pm.direct, terms, inner, st, d, cfg)
    end
    return out
end

"""Number of PMP sub-problems that switched to the direct solve."""
pmp_fallbacks(states) = count(m -> m isa PMPSubModel && m.direct !== nothing, (m for st in states for m in st.models))

_own_key(m) = (m isa SubModel ? m.is_base : m.is_base) ? (:own,) : (:copy,)

"""
    solve_grain!(st, terms, d, cfg, gamma_inner)

Solve one coarse grain for the given Level-1 terms.  A grain with several sub-problems
runs the Level-2 APP until its copies agree with the base dispatch.
"""
function solve_grain!(st::GrainState, terms::Dict{Tuple, PortTerms}, d::LASCOPFData, cfg::APMPConfig,
                      gamma_inner::Float64)
    J = length(st.models)
    if J == 1
        ok, status, vals, cost = _solve_model!(st.models[1], terms, nothing, st, d, cfg)
        ok || error(_fail_message(st.grain, st.grain.subs[1], status))
        st.ports, st.cost_sc = vals, cost
        st.inner_iters, st.inner_residual = 1, 0.0
        return st
    end
    G, S = n_gen(d), n_scenarios(d)
    γ = gamma_inner
    β_base = cfg.beta_factor * 2γ * (J - 1)
    β_copy = cfg.beta_factor * 2γ
    α = cfg.alpha_factor * γ
    results = Vector{Any}(undef, J)
    res, iters = Inf, 0
    for ν in 1:cfg.inner_max_iter
        iters = ν
        P0 = st.inner_P[1]
        lin0 = zeros(G, S)
        for j in 2:J
            lin0 .+= γ .* (P0 .- st.inner_P[j]) .- st.inner_lambda[j]
        end
        inner = Vector{PortTerms}(undef, J)
        inner[1] = PortTerms(P0, fill(β_base, G, S), lin0)
        for j in 2:J
            inner[j] = PortTerms(st.inner_P[j], fill(β_copy, G, S),
                                 γ .* (st.inner_P[j] .- P0) .+ st.inner_lambda[j])
        end
        for j in 1:J
            results[j] = _solve_model!(st.models[j], terms, inner[j], st, d, cfg)
            results[j][1] || error(_fail_message(st.grain, st.grain.subs[min(j, end)], results[j][2]))
        end
        newP = [results[j][3][_own_key(st.models[j])] for j in 1:J]
        res = 0.0
        for j in 2:J
            r = newP[j] .- newP[1]
            st.inner_lambda[j] .+= α .* r
            res = max(res, maximum(abs, r))
        end
        step = maximum(maximum(abs, newP[j] .- st.inner_P[j]) for j in 1:J)
        st.inner_P = newP
        (res < cfg.inner_tol && step < cfg.inner_tol) && break
    end
    ports = Dict{Tuple, Matrix{Float64}}()
    for j in 1:J, (k, v) in results[j][3]
        k == (:copy,) && continue
        ports[k] = v
    end
    st.ports, st.cost_sc = ports, results[1][4]
    st.inner_iters, st.inner_residual = iters, res
    return st
end

function _fail_message(g::Grain, sb::SubProblem, status)
    what = isempty(sb.outage) ? "no outage" : "outage of line(s) $(sb.outage)"
    return "APMP: $(grain_label(g)), sub-problem with $what, did not solve (status $status). " *
           "If solve_centralized on the same data also fails, the case is infeasible with these " *
           "contingencies: raise ShortTermRatingFactor or the ramp limits, choose other contingency " *
           "lines (ContingencyScreening does not check ramping between look-ahead intervals or temperatures), " *
           "or set EnforceTemperature: false."
end

_auto_gamma(d::LASCOPFData) = (q = [2c for c in d.c2 if c > 0]; isempty(q) ? 0.01 : sort(q)[cld(length(q), 2)])

function _initial_port(d::LASCOPFData, g::Grain, key::Tuple)
    G, S, NL = n_gen(d), n_scenarios(d), n_line(d)
    is_flow_port(key) && return zeros(NL, S)
    t = key[1] == :prev ? g.t - 1 : key[1] == :next ? g.t + 1 : g.t
    return [clamp(d.p_prev[gi], d.pmin[gi], pmax_at(d, gi, t, s)) for gi in 1:G, s in 1:S]
end

function _port_terms(ngrains::Int, pairs::Vector{ConsensusPair}, x, λ, γp, cfg::APMPConfig)
    acc = [Dict{Tuple, Tuple{Float64, Matrix{Float64}}}() for _ in 1:ngrains]
    function add!(k, key, γ, lin)
        if haskey(acc[k], key)
            g0, l0 = acc[k][key]
            acc[k][key] = (g0 + γ, l0 .+ lin)
        else
            acc[k][key] = (γ, copy(lin))
        end
    end
    for (i, p) in enumerate(pairs)
        xa, xb = x[p.a][p.key_a], x[p.b][p.key_b]
        add!(p.a, p.key_a, γp[i], γp[i] .* (xa .- xb) .+ λ[i])
        add!(p.b, p.key_b, γp[i], γp[i] .* (xb .- xa) .- λ[i])
    end
    terms = [Dict{Tuple, PortTerms}() for _ in 1:ngrains]
    for k in 1:ngrains, (key, (γsum, lin)) in acc[k]
        c = x[k][key]
        terms[k][key] = PortTerms(c, fill(cfg.beta_factor * 2γsum, size(c)), lin)
    end
    return terms
end

"""Result of `run_apmp`.  Costs are in \$/h; dispatch in MW (units × scenarios)."""
struct APMPResult
    converged::Bool
    iterations::Int
    grains::Vector{Grain}
    dispatch::Vector{Matrix{Float64}}
    grain_cost::Matrix{Float64}
    total_cost::Vector{Float64}
    expected_cost::Float64
    var::Float64
    cvar::Float64
    risk_objective::Float64
    decomposed_objective::Float64
    psi::Float64
    psi_k::Vector{Float64}
    tail_weights::Vector{Float64}        # CVaR dual weights q (`:dual`); = pr otherwise
    max_residual::Float64
    history::Vector{NamedTuple}
    temperatures::Array{Float64, 3}
    initial_temperatures::Vector{Float64}
    dropped_contingencies::Vector{Int}
    data::LASCOPFData
    solve_time::Float64
end

"""
    decomposed_risk_objective(grain_cost, prob, s, psi_k)

Σ_k [(1 − β)·Σ pr·C_k + β·(Ψ_k + (1/α)·Σ pr·(C_k − Ψ_k)⁺)], the objective the
decomposed problem (10)–(11) minimises.  It is never below (7a) evaluated at
Ψ = Σ_k Ψ_k, because Σ_k (C_k − Ψ_k)⁺ ≥ (Σ_k C_k − Σ_k Ψ_k)⁺.
"""
function decomposed_risk_objective(grain_cost::Matrix{Float64}, prob::Vector{Float64}, s::CVaRSettings,
                                   psi_k::Vector{Float64})
    total = 0.0
    for k in 1:size(grain_cost, 1)
        total += risk_adjusted_cost(grain_cost[k, :], prob, s; psi = psi_k[k])
    end
    return total
end

"""
    run_apmp(d; config = APMPConfig()) -> APMPResult

Solve the risk-averse LASCOPF (7)–(9) with the three-level APMP scheme:
Level 1 APP across coarse grains, Level 2 APP across base/contingency sub-problems,
and, with `inner_solver = :pmp`, Level 3 ADMM-PMP across devices.
`d` is copied; contingencies that island the network are dropped (and reported).
"""
function run_apmp(d0::LASCOPFData; config::APMPConfig = APMPConfig())
    cfg = config
    cfg.level2 in (:app, :joint) || throw(ArgumentError("level2 must be :app or :joint"))
    cfg.inner_solver in (:direct, :pmp) || throw(ArgumentError("inner_solver must be :direct or :pmp"))
    par = cfg.parallel == :serial && cfg.threaded ? :threads : cfg.parallel
    par in (:serial, :threads, :distributed) ||
        throw(ArgumentError("parallel must be :serial, :threads or :distributed"))
    if par == :distributed && nprocs() == 1
        @warn "APMP: parallel = :distributed but there are no worker processes; solving the grains serially"
        par = :serial
    end
    t0 = time()
    d = deepcopy(d0)
    validate(d)
    dropped = drop_islanding_contingencies!(d)
    net = NetworkCache(d)
    psi0 = initial_line_temperatures(d, net)
    kappa = thermal_kappa(d)
    grains = build_grains(d)
    pairs = build_pairs(d, grains)
    K, G, S = length(grains), n_gen(d), n_scenarios(d)
    prob = d.scenarios.prob
    cv = d.cvar

    γ0 = cfg.gamma > 0 ? cfg.gamma : _auto_gamma(d)
    γp = [γ0 * max(d.prob_cont[p.train + 1], cfg.prob_floor) for p in pairs]
    αp = cfg.alpha_factor .* γp
    γ_inner = [γ0 * max(g.weight, cfg.prob_floor) * 1.0 for g in grains]

    # Coupled values x[k][key] (iterate μ) and multipliers Λ
    x = [Dict{Tuple, Matrix{Float64}}() for _ in 1:K]
    for p in pairs
        x[p.a][p.key_a] = _initial_port(d, grains[p.a], p.key_a)
        x[p.b][p.key_b] = _initial_port(d, grains[p.b], p.key_b)
    end
    λ = [zeros(size(x[p.a][p.key_a])) for p in pairs]
    P_init = [_initial_port(d, g, (:own,)) for g in grains]
    pool = nothing
    if par == :distributed
        # the models live on the workers; the master keeps only the coupling data
        pool = DistributedGrains(d, grains, cfg, psi0, kappa, P_init)
        states = [GrainState(g, Any[], Matrix{Float64}[], Matrix{Float64}[], 0.0, ones(S), zeros(S),
                             Dict{Tuple, Matrix{Float64}}(), 0, 0.0) for g in grains]
    else
        states = [_build_state(d, net, g, cfg, psi0, kappa, P_init[k]) for (k, g) in enumerate(grains)]
    end
    fallbacks() = pool === nothing ? pmp_fallbacks(states) : sum(pool.fallbacks)

    Ψ = cv.psi
    psi_k = split_psi(Ψ, ones(K), cv.psi_split)
    dual = cv.psi_mode == :dual
    by_grain = cv.psi_mode == :grain
    q = copy(prob)                                   # CVaR dual weights (:dual), start risk-neutral
    qg = [copy(prob) for _ in 1:K]                   # one set per grain (:grain)
    if dual || by_grain
        for st in states
            st.mu .= cv.alpha                        # μ = α·q/pr
        end
    end
    _mu_from_q(qq) = ifelse.(prob .> 0, cv.alpha .* qq ./ max.(prob, eps()), 0.0)
    history = NamedTuple[]
    converged = false
    maxres = Inf
    it = 0
    cfg.verbose && @printf("APMP: %d grains, %d consensus blocks, %d scenario(s), level2=%s, inner=%s, %s, γ₀=%.4g\n",
                           K, length(pairs), S, cfg.level2, cfg.inner_solver,
                           par == :distributed ? "distributed on $(nprocs() - 1) workers" :
                           par == :threads ? "$(Threads.nthreads()) threads" : "serial", γ0)
    try
        for iter in 1:cfg.max_iter
            it = iter
            terms = _port_terms(K, pairs, x, λ, γp, cfg)
            for k in 1:K
                states[k].psi_k = psi_k[k]
            end
            if par == :distributed
                solve_grains_distributed!(pool, states, terms, γ_inner)
            elseif par == :threads
                Threads.@threads for k in 1:K
                    solve_grain!(states[k], terms[k], d, cfg, γ_inner[k])
                end
            else
                for k in 1:K
                    solve_grain!(states[k], terms[k], d, cfg, γ_inner[k])
                end
            end

            # Λ update and convergence measures
            maxres, maxstep = 0.0, 0.0
            for (i, p) in enumerate(pairs)
                r = states[p.a].ports[p.key_a] .- states[p.b].ports[p.key_b]
                λ[i] .+= αp[i] .* r
                maxres = max(maxres, maximum(abs, r))
            end
            for k in 1:K, (key, v) in x[k]
                nv = states[k].ports[key]
                maxstep = max(maxstep, maximum(abs, nv .- v))
                x[k][key] = copy(nv)
            end

            # Risk bookkeeping: Ψ (VaR level) and, in :pmp mode, the CVaR multipliers
            C = reduce(vcat, (permutedims(states[k].cost_sc) for k in 1:K))
            total = vec(sum(C; dims = 1))
            qstep = 0.0
            if cv.beta > 0
                if dual
                    qn = tail_weight_step(q, total, prob, cv.alpha, cfg.risk_step)
                    qstep = maximum(abs, qn .- q)
                    q = qn
                    for st in states
                        st.mu .= _mu_from_q(q)
                    end
                    Ψ = value_at_risk(total, prob, cv.alpha)
                    psi_k = split_psi(Ψ, C * prob, :proportional)
                elseif cv.psi_mode == :var
                    ψnew = value_at_risk(total, prob, cv.alpha)
                    Ψ = iter == 1 ? ψnew : (1 - cv.psi_damping) * Ψ + cv.psi_damping * ψnew
                    psi_k = split_psi(Ψ, C * prob, cv.psi_split)
                elseif by_grain                  # Σ_k CVaR(C_k): every grain its own dual weights
                    for k in 1:K
                        qn = tail_weight_step(qg[k], C[k, :], prob, cv.alpha, cfg.risk_step)
                        qstep = max(qstep, maximum(abs, qn .- qg[k]))
                        qg[k] = qn
                        states[k].mu .= _mu_from_q(qn)
                        psi_k[k] = value_at_risk(C[k, :], prob, cv.alpha)
                    end
                    Ψ = sum(psi_k)
                end
                if cfg.inner_solver == :pmp && cv.psi_mode in (:fixed, :var)
                    for k in 1:K
                        scale = max(abs(psi_k[k]), maximum(abs, C[k, :]), 1.0)
                        states[k].mu .= clamp.(states[k].mu .+ cfg.risk_step .* (C[k, :] .- psi_k[k]) ./ scale, 0.0, 1.0)
                    end
                end
            end
            dec = dual ? risk_adjusted_cost(total, prob, cv) : decomposed_risk_objective(C, prob, cv, psi_k)
            inner_max = maximum(st.inner_iters for st in states)
            push!(history, (iter = iter, residual = maxres, step = maxstep, objective = dec,
                            expected = expected_cost(total, prob), cvar = conditional_value_at_risk(total, prob, cv.alpha),
                            psi = Ψ, q_step = qstep, inner_iters = inner_max, pmp_fallbacks = fallbacks()))
            if cfg.verbose && (iter == 1 || iter % cfg.print_every == 0)
                @printf("  iter %5d  residual %.3e MW  step %.3e  objective %.6f  Ψ %.4f  inner ≤ %d\n",
                        iter, maxres, maxstep, dec, Ψ, inner_max)
            end
            if iter > 1 && maxres < cfg.tol && maxstep < cfg.tol && qstep < cfg.tol
                converged = true
                break
            end
        end
    finally
        pool === nothing || release!(pool)
    end

    C = reduce(vcat, (permutedims(states[k].cost_sc) for k in 1:K))
    total = vec(sum(C; dims = 1))
    dispatch = [copy(states[k].ports[(:own,)]) for k in 1:K]
    temps = evaluate_temperatures(d, net, grains, dispatch, psi0)
    res = APMPResult(converged, it, grains, dispatch, C, total, expected_cost(total, prob),
                     value_at_risk(total, prob, cv.alpha), conditional_value_at_risk(total, prob, cv.alpha),
                     risk_adjusted_cost(total, prob, cv),
                     dual ? risk_adjusted_cost(total, prob, cv) : decomposed_risk_objective(C, prob, cv, psi_k),
                     Ψ, copy(psi_k), dual ? copy(q) : copy(prob), maxres, history, temps, psi0, dropped, d, time() - t0)
    cfg.verbose && @printf("APMP %s after %d iterations (residual %.2e MW, %.1f s). E[C] = %.4f, CVaR = %.4f\n",
                           converged ? "converged" : "stopped", it, maxres, res.solve_time,
                           res.expected_cost, res.cvar)
    return res
end

"""
    evaluate_temperatures(d, net, grains, dispatch, psi0) -> Array (line × contingency × checkpoint)

Conductor temperature at the end of each RND interval after each contingency, from
the forthcoming dispatch and the train's own look-ahead dispatch (not the beliefs),
taking the worst weather scenario.  Outaged lines are NaN.
"""
function evaluate_temperatures(d::LASCOPFData, net::NetworkCache, grains::Vector{Grain},
                               dispatch::Vector{Matrix{Float64}}, psi0::Vector{Float64})
    L, NL, R, S = n_cont(d), n_line(d), d.gamma_rnd, n_scenarios(d)
    idx = grain_index(grains)
    kappa = thermal_kappa(d)
    out = fill(NaN, NL, L, R)
    for c in 1:L
        lout = d.contingencies[c]
        for s in 1:S
            Pτ = dispatch[1][:, s]
            l1 = load_at(d, 1, s)
            F_pre = line_flows(net, d, Int[], Pτ, l1)
            F_post = line_flows(net, d, [lout], Pτ, l1)
            F_fut = [line_flows(net, d, [lout], dispatch[idx[(c, k)]][:, s], load_at(d, k + 1, s)) for k in 1:(R - 1)]
            for l in 1:NL
                l == lout && continue
                path = line_temperature_path(d.thermal, kappa[l], psi0[l], F_pre[l], F_post[l],
                                             [F_fut[k][l] for k in 1:(R - 1)], R)
                for j in 1:R
                    out[l, c, j] = isnan(out[l, c, j]) ? path[j] : max(out[l, c, j], path[j])
                end
            end
        end
    end
    return out
end

"""Forthcoming dispatch (MW) per unit, scenario 1, as a name → value dictionary."""
function forthcoming_dispatch(res::APMPResult; scenario::Int = 1)
    d = res.data
    names = isempty(d.gen_names) ? ["G$(g)" for g in 1:n_gen(d)] : d.gen_names
    return Dict(names[g] => res.dispatch[1][g, scenario] for g in 1:n_gen(d))
end
