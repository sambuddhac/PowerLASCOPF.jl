# apmp_centralized.jl — the whole risk-averse LASCOPF (7)–(9) as one JuMP model
#
# Reference for the decomposition: the APMP fixed point must coincide with this
# model's optimum when both use the same risk objective.  Three objectives:
#   :exact   (7a): one Ψ for the total cost, chosen optimally (Rockafellar–Uryasev).
#   :split   the decomposed objective of (10)–(11) for given shares Ψ_k (what APMP
#            minimises with psi_mode = :fixed or :var).
#   :grain   every grain picks its own Ψ_k (APMP with psi_mode = :grain).

"""
    solve_centralized(d; risk = :exact, psi_k = nothing, optimizer) -> NamedTuple

Fields: `status`, `objective`, `dispatch` (per grain, units × scenarios), `grain_cost`
(grains × scenarios, prob⁽ᶜ⁾-weighted), `total_cost`, `expected_cost`, `var`, `cvar`,
`psi`, `grains`, `data` (the screened copy of `d`).
"""
function solve_centralized(d0::LASCOPFData; risk::Symbol = :exact, psi_k = nothing,
                           optimizer = default_optimizer())
    risk in (:exact, :split, :grain) || throw(ArgumentError("risk must be :exact, :split or :grain"))
    d = deepcopy(d0)
    validate(d)
    drop_islanding_contingencies!(d)
    net = NetworkCache(d)
    psi0 = initial_line_temperatures(d, net)
    kappa = thermal_kappa(d)
    grains = build_grains(d)
    idx = grain_index(grains)
    K, G, S, NL = length(grains), n_gen(d), n_scenarios(d), n_line(d)
    risk == :split && (psi_k === nothing || length(psi_k) != K) &&
        throw(ArgumentError("risk = :split needs psi_k with one entry per grain ($K)"))
    m = Model(optimizer)
    set_silent(m)

    P = Vector{Matrix{VariableRef}}(undef, K)
    base_flows = Vector{Matrix{AffExpr}}(undef, K)
    for g in grains
        X = @variable(m, [gi = 1:G, s = 1:S], lower_bound = d.pmin[gi],
                      upper_bound = pmax_at(d, gi, g.t, s), base_name = "P$(g.id)")
        P[g.id] = X
        if shared_dispatch(d, g.t)                     # here-and-now forthcoming dispatch
            for gi in 1:G, s in 2:S
                @constraint(m, X[gi, s] == X[gi, 1])
            end
        end
        loads = [load_at(d, g.t, s) for s in 1:S]
        for s in 1:S
            @constraint(m, sum(X[:, s]) == sum(loads[s]))
        end
        for sb in g.subs
            F = _flow_exprs(gen_ptdf(net, d, sb.outage), ptdf(net, d, sb.outage), X, loads)
            lim = sb.limit == :long ? d.rate_long : sb.limit == :short ? d.rate_short : nothing
            if lim !== nothing
                for s in 1:S, l in 1:NL
                    l in sb.outage && continue
                    @constraint(m, -lim[l] <= F[l, s] <= lim[l])
                end
            end
            sb.is_base && (base_flows[g.id] = F)
        end
        if g.has_flows                       # same bound the forthcoming grain puts on its beliefs
            for s in 1:S, l in 1:NL
                @constraint(m, -d.rate_short[l] <= base_flows[g.id][l, s] <= d.rate_short[l])
            end
        end
    end

    # Ramping (9b): realised dispatch → τ → τ+1 → … along every train
    for gi in 1:G, s in 1:S
        @constraint(m, -d.ramp[gi] <= P[1][gi, s] - d.p_prev[gi] <= d.ramp[gi])
    end
    for c in 0:n_cont(d)
        chain = vcat(1, [idx[(c, s)] for s in 1:gamma_mrd(d)])
        for k in 1:(length(chain) - 1)
            _ramp_pair!(m, P[chain[k + 1]], P[chain[k]], d.ramp)
        end
    end

    # Line temperature (9a), with the trains' actual RND flows
    if d.thermal.enforce
        th, R = d.thermal, d.gamma_rnd
        loads1 = [load_at(d, 1, s) for s in 1:S]
        F_pre = _flow_exprs(gen_ptdf(net, d, Int[]), ptdf(net, d, Int[]), P[1], loads1)
        for c in 1:n_cont(d)
            lout = d.contingencies[c]
            F_post = _flow_exprs(gen_ptdf(net, d, [lout]), ptdf(net, d, [lout]), P[1], loads1)
            for j in 0:(R - 1)
                e, apre, apost, afut = temperature_coefficients(th, j)
                for l in 1:NL
                    l == lout && continue
                    rhs = (th.psi_max - e * psi0[l] - (1.0 - e) * th.psi_amb) / kappa[l]
                    for s in 1:S
                        q = apost * F_post[l, s]^2
                        apre > 0 && add_to_expression!(q, apre * F_pre[l, s]^2)
                        for k in 1:j
                            add_to_expression!(q, afut[k] * base_flows[idx[(c, k)]][l, s]^2)
                        end
                        @constraint(m, q <= rhs)
                    end
                end
            end
        end
    end

    # Objective
    prob, cv = d.scenarios.prob, d.cvar
    cost = [[grains[k].weight * sum(d.c2[gi] * P[k][gi, s]^2 + d.c1[gi] * P[k][gi, s] + d.c0[gi] for gi in 1:G)
             for s in 1:S] for k in 1:K]
    psi_var = nothing
    if risk == :exact
        total = [sum(cost[k][s] for k in 1:K) for s in 1:S]
        obj, _, psi_var = add_cvar_objective!(m, total, prob, cv; psi = nothing, name = "sys")
    else
        obj = QuadExpr()
        for k in 1:K
            o, _, _ = add_cvar_objective!(m, cost[k], prob, cv; name = "g$k",
                                          psi = risk == :split ? Float64(psi_k[k]) : nothing)
            add_to_expression!(obj, o)
        end
    end
    @objective(m, Min, obj)
    _optimize_robust!(m)
    st = termination_status(m)
    st in _GOOD_STATUS || error("centralized LASCOPF did not solve: $st")
    dispatch = [value.(P[k]) for k in 1:K]
    gc = [value(cost[k][s]) for k in 1:K, s in 1:S]
    total = vec(sum(gc; dims = 1))
    return (status = st, objective = objective_value(m), dispatch = dispatch, grain_cost = gc,
            total_cost = total, expected_cost = expected_cost(total, prob),
            var = value_at_risk(total, prob, cv.alpha), cvar = conditional_value_at_risk(total, prob, cv.alpha),
            psi = psi_var === nothing ? NaN : value(psi_var), grains = grains, data = d)
end
