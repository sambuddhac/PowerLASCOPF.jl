# line_temperature.jl — conductor temperature of a line over the look-ahead horizon
# (manuscript eq. 9a).  One formulation shared by
#
#   * LineSolverBase (linesolver_base.jl): the line's own sub-problem over its future
#     flows PtNext, with the APP terms λ_txr, BSC, Pt_next_nu;
#   * the APMP grain models (algorithms/apmp/apmp_grains.jl): the τ grain's
#     post-contingency sub-problems;
#   * the APMP Level-3 line device (algorithms/apmp/apmp_pmp.jl): `thermal_line_prox!`.
#
# Heat balance (1): dψ/dt = α'·F² − β'·(ψ − ψ_amb).  With the flow piecewise constant over
# the dispatch intervals, the temperature at checkpoint ω (end of interval τ + ω − 1,
# ω = 1 … R) is exactly
#
#   ψ_ω = E[ω]·ψ0 + (1 − E[ω])·ψ_amb + κ·( Et[1,ω]·F_pre² + Et[2,ω]·F_post² + Σ_{k<ω} Et[k+2,ω]·F_k² )
#
# where F_pre / F_post are the flows before / after the outage at time ε inside the
# forthcoming interval, F_k the flow in look-ahead interval τ + k, and κ = α'/β'.  With
# κ = (ψ_max − ψ_amb)/L⁽⁰⁾² the long-term rating L⁽⁰⁾ is the flow whose equilibrium
# temperature is ψ_max.  Any temperature unit works (°C or K) as long as ψ0, ψ_amb and
# ψ_max use the same one.
#
# Only JuMP is needed, so the file is also included by the stand-alone APMP module.

"""
    thermal_coefficients(tau_thermal, dt, eps, R) -> (E_coeff, E_temp_coeff)

Coefficients of eq. (9a) for R checkpoints.  `tau_thermal` = 1/β' and `dt` (the interval
length) and `eps` (outage time inside the forthcoming interval) share one time unit.

* `E_coeff[ω] = exp(−β'·ω·dt)`, the weight of the initial temperature.
* `E_temp_coeff` is (R + 1) × R; column ω holds the heating weights: row 1 the pre-outage
  flow, row 2 the post-outage flow of the forthcoming interval, row k + 2 the flow of
  look-ahead interval k (k = 1 … ω − 1; zero for k ≥ ω).
"""
function thermal_coefficients(tau_thermal::Real, dt::Real, eps::Real, R::Integer)
    R ≥ 1 || throw(ArgumentError("thermal_coefficients: R must be ≥ 1"))
    tau_thermal > 0 || throw(ArgumentError("thermal_coefficients: the thermal time constant must be > 0"))
    0 ≤ eps ≤ dt || throw(ArgumentError("thermal_coefficients: need 0 ≤ ε ≤ δt"))
    bp = 1.0 / tau_thermal
    E = zeros(R)
    Et = zeros(R + 1, R)
    for ω in 1:R
        T = ω * dt
        seg(a, b) = exp(-bp * (T - b)) - exp(-bp * (T - a))
        E[ω] = exp(-bp * T)
        Et[1, ω] = seg(0.0, eps)
        Et[2, ω] = seg(eps, dt)
        for k in 1:(ω - 1)
            Et[k + 2, ω] = seg(k * dt, (k + 1) * dt)
        end
    end
    return E, Et
end

"""
    temperature_rhs(E_coeff, kappa, psi0, psi_amb, psi_max) -> Vector

Right-hand sides r_ω = (ψ_max − E[ω]·ψ0 − (1 − E[ω])·ψ_amb)/κ of the scaled constraints
Σ_rows Et[row, ω]·F_row² ≤ r_ω (MW² when the flows are in MW).
"""
temperature_rhs(E_coeff::AbstractVector, kappa::Real, psi0::Real, psi_amb::Real, psi_max::Real) =
    [(psi_max - E_coeff[ω] * psi0 - (1.0 - E_coeff[ω]) * psi_amb) / kappa for ω in eachindex(E_coeff)]

"""
    line_temperature_values(E_coeff, E_temp_coeff, kappa, psi0, psi_amb, F_pre, F_post, F_next) -> Vector

Temperatures ψ_ω at the checkpoints for given flows (`F_next[k]` = flow in look-ahead
interval k).
"""
function line_temperature_values(E::AbstractVector, Et::AbstractMatrix, kappa::Real, psi0::Real, psi_amb::Real,
                                 F_pre::Real, F_post::Real, F_next::AbstractVector)
    out = similar(E, Float64)
    for ω in eachindex(E)
        heat = Et[1, ω] * F_pre^2 + Et[2, ω] * F_post^2
        for k in 1:(ω - 1)
            k + 2 ≤ size(Et, 1) && k ≤ length(F_next) && (heat += Et[k + 2, ω] * F_next[k]^2)
        end
        out[ω] = E[ω] * psi0 + (1.0 - E[ω]) * psi_amb + kappa * heat
    end
    return out
end

"""
    add_line_temperature_constraints!(model, E_coeff, E_temp_coeff, kappa, psi0, psi_amb, psi_max,
                                      F_pre, F_post, F_next) -> Vector{ConstraintRef}

Adds ψ_ω ≤ ψ_max for ω = 1 … length(E_coeff), divided by κ for conditioning.  `F_pre`
and `F_post` are numbers, variables or affine expressions; `F_next` is a vector of them
(look-ahead intervals 1, 2, …).  Rows of `E_temp_coeff` beyond its size count as zero.
"""
function add_line_temperature_constraints!(model, E::AbstractVector, Et::AbstractMatrix, kappa::Real,
                                           psi0::Real, psi_amb::Real, psi_max::Real,
                                           F_pre, F_post, F_next::AbstractVector)
    kappa > 0 || throw(ArgumentError("add_line_temperature_constraints!: κ must be > 0"))
    r = temperature_rhs(E, kappa, psi0, psi_amb, psi_max)
    refs = ConstraintRef[]
    for ω in eachindex(E)
        q = zero(JuMP.QuadExpr)
        size(Et, 1) ≥ 1 && Et[1, ω] != 0 && JuMP.add_to_expression!(q, Et[1, ω] * F_pre^2)
        size(Et, 1) ≥ 2 && Et[2, ω] != 0 && JuMP.add_to_expression!(q, Et[2, ω] * F_post^2)
        for k in 1:(ω - 1)
            (k + 2 ≤ size(Et, 1) && k ≤ length(F_next) && Et[k + 2, ω] != 0) || continue
            JuMP.add_to_expression!(q, Et[k + 2, ω] * F_next[k]^2)
        end
        push!(refs, JuMP.@constraint(model, q <= r[ω]))
    end
    return refs
end

"""
    thermal_line_prox!(y, mu, h, g, U, A, r; tol = 1e-10, max_sweeps = 400) -> y

The Level-3 (ADMM-PMP) update of a line that carries temperature limits:

    minimise  Σ_i (h_i/2)·y_i² − g_i·y_i
    s.t.      |y_i| ≤ U_i,     Σ_i A[ω, i]·y_i² ≤ r[ω]   (ω = 1 … size(A, 1))

with h > 0 and A ≥ 0 (y = the line's post-outage flow and its look-ahead flow beliefs,
A and r from `thermal_coefficients` / `temperature_rhs`).  For fixed multipliers μ ≥ 0
the Lagrangian separates and y_i(μ) = clamp(g_i / (h_i + 2Σ_ω μ_ω A[ω,i]), ±U_i);
μ is found by dual coordinate ascent (each coordinate exactly, by bisection), warm
started from and written back to `mu`.  If a constraint cannot be met (r[ω] < 0, the
line is already too hot), the coordinates it involves are set to 0.
"""
function thermal_line_prox!(y::AbstractVector, mu::AbstractVector, h::AbstractVector, g::AbstractVector,
                            U::AbstractVector, A::AbstractMatrix, r::AbstractVector;
                            tol::Float64 = 1e-10, max_sweeps::Int = 400)
    n, m = length(h), length(r)
    function primal!()
        @inbounds for i in 1:n
            hi = h[i]
            for ω in 1:m
                hi += 2.0 * mu[ω] * A[ω, i]
            end
            y[i] = isfinite(hi) ? clamp(g[i] / hi, -U[i], U[i]) : 0.0
        end
        return nothing
    end
    function viol(ω)
        s = 0.0
        @inbounds for i in 1:n
            s += A[ω, i] * y[i]^2
        end
        return s - r[ω]
    end
    scale(ω) = tol * max(1.0, abs(r[ω]))
    # constraints that cannot be met force their coordinates to zero
    blocked = falses(n)
    for ω in 1:m
        if r[ω] < 0
            for i in 1:n
                A[ω, i] > 0 && (blocked[i] = true)
            end
        end
    end
    primal!()
    any(blocked) && (y[blocked] .= 0.0)
    if all(ω -> viol(ω) ≤ scale(ω), 1:m) && all(==(0.0), mu)
        return y
    end
    for _ in 1:max_sweeps
        change = 0.0
        for ω in 1:m
            r[ω] < 0 && continue
            old = mu[ω]
            mu[ω] = 0.0
            primal!()
            if viol(ω) ≤ 0.0
                change = max(change, old)
                continue
            end
            lo, hi = 0.0, max(old, 1e-12)
            mu[ω] = hi; primal!()
            while viol(ω) > 0.0 && hi < 1e30
                lo = hi; hi *= 4.0
                mu[ω] = hi; primal!()
            end
            for _ in 1:200
                mid = 0.5 * (lo + hi)
                mu[ω] = mid; primal!()
                viol(ω) > 0.0 ? (lo = mid) : (hi = mid)
                hi - lo ≤ 1e-14 * max(1.0, hi) && break
            end
            mu[ω] = hi
            change = max(change, abs(hi - old) / max(1.0, hi))
        end
        primal!()
        any(blocked) && (y[blocked] .= 0.0)
        feasible = all(ω -> viol(ω) ≤ scale(ω), 1:m)
        slack_ok = all(ω -> mu[ω] == 0.0 || abs(viol(ω)) ≤ 1e3 * scale(ω), 1:m)
        (feasible && slack_ok && change < 1e-9) && break
    end
    primal!()
    any(blocked) && (y[blocked] .= 0.0)
    # remove any round-off violation by shrinking towards zero (keeps the box)
    shrink = 1.0
    for ω in 1:m
        v = viol(ω) + r[ω]
        (r[ω] ≥ 0 && v > r[ω]) && (shrink = min(shrink, sqrt(r[ω] / v)))
    end
    shrink < 1.0 && (y .*= shrink)
    return y
end
