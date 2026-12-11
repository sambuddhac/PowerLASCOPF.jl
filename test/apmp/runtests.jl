# Tests for the risk-averse three-level APMP solver (src/algorithms/apmp).
#
#   julia --project=. test/apmp/runtests.jl            (about 1–2 minutes)
#   julia -t 8 --project=. test/apmp/runtests.jl       (grains solved on threads)
#
# The module is loaded on its own (JuMP + Ipopt), so these tests do not need the rest
# of PowerLASCOPF to compile.

using Test, LinearAlgebra, JuMP, Ipopt, Printf, DataFrames, Random, Distributed
include(joinpath(@__DIR__, "..", "..", "src", "algorithms", "apmp", "APMP.jl"))
using .APMP
const A = APMP

maxdiff(X, Y) = maximum(maximum(abs, X[k] .- Y[k]) for k in eachindex(X))

@testset "APMP" begin

@testset "CVaR on a discrete distribution" begin
    C = [100.0, 130.0, 90.0, 160.0, 120.0]
    p = [0.3, 0.2, 0.2, 0.1, 0.2]
    for α in (0.05, 0.1, 0.25, 0.5, 1.0)
        # Rockafellar–Uryasev LP: CVaR = min_Ψ Ψ + (1/α)·Σ p (C − Ψ)⁺
        m = Model(Ipopt.Optimizer); set_silent(m)
        obj, V, ψ = add_cvar_objective!(m, C, p, CVaRSettings(beta = 1.0, alpha = α))
        @objective(m, Min, obj); optimize!(m)
        @test objective_value(m) ≈ conditional_value_at_risk(C, p, α) atol = 1e-5
        q = cvar_tail_weights(C, p, α)
        @test sum(q) ≈ 1.0
        @test all(q .<= p ./ α .+ 1e-12) && all(q .>= 0)
        @test dot(q, C) ≈ conditional_value_at_risk(C, p, α)
        @test conditional_value_at_risk(C, p, α) >= value_at_risk(C, p, α) - 1e-12
    end
    @test conditional_value_at_risk(C, p, 1.0) ≈ expected_cost(C, p)
    @test conditional_value_at_risk(C, p, 0.1) ≈ 160.0          # the worst 10 % is scenario 4
    s = CVaRSettings(beta = 0.4, alpha = 0.25)
    @test risk_adjusted_cost(C, p, s) ≈ 0.6 * expected_cost(C, p) + 0.4 * conditional_value_at_risk(C, p, 0.25)
    @test dot(risk_weights(C, p, s), C) ≈ risk_adjusted_cost(C, p, s)
    @test_throws ArgumentError CVaRSettings(beta = 1.5)
    @test_throws ArgumentError CVaRSettings(alpha = 0.0)
    @test_throws ArgumentError CVaRSettings(psi_mode = :nope)
    @test CVaRSettings().psi_mode == :dual
end

@testset "projection onto the CVaR dual set" begin
    p = [0.5, 0.3, 0.2]
    α = 0.4
    for y in ([0.0, 0.0, 0.0], [3.0, -1.0, 2.0], [0.2, 0.9, 0.4], [-5.0, 10.0, 1.0])
        q = project_tail_weights(y, p, α)
        @test sum(q) ≈ 1.0 atol = 1e-10
        @test all(-1e-12 .<= q .<= p ./ α .+ 1e-12)
        # optimality: no feasible direction q + t(e_i − e_j) decreases ‖q − y‖
        for i in 1:3, j in 1:3
            i == j && continue
            (q[i] < p[i] / α - 1e-9 && q[j] > 1e-9) && @test (q[i] - y[i]) >= (q[j] - y[j]) - 1e-7
        end
    end
    # repeated ascent steps reach the tail weights
    C = [10.0, 30.0, 20.0]
    q = copy(p)
    for _ in 1:50
        q = tail_weight_step(q, C, p, α, 0.5)
    end
    @test q ≈ cvar_tail_weights(C, p, α) atol = 1e-8
    @test dot(q, C) ≈ conditional_value_at_risk(C, p, α)
end

@testset "weather scenarios" begin
    sc = WeatherScenarioSet([0.6, 0.4]; n_intervals = 3, load_scale = [0.9, 1.2], lookahead_only = true)
    @test sc.load_scale[:, 1] == [1.0, 1.0]
    @test sc.load_scale[:, 2] == [0.9, 1.2]
    @test_throws ArgumentError WeatherScenarioSet([0.6, 0.6]; n_intervals = 2)
    # here_and_now needs identical forthcoming-interval scales
    bad = WeatherScenarioSet([0.5, 0.5]; n_intervals = 3, load_scale = [0.9, 1.1])
    @test_throws ArgumentError paper_five_bus(scenarios = bad)
    @test paper_five_bus(scenarios = bad, here_and_now = false) isa LASCOPFData
end

@testset "DC network: PTDF and islanding" begin
    d = paper_five_bus()
    H = compute_ptdf(d, Int[])
    # PTDF flows equal the flows of an explicit DC power flow
    inj = [60.0, -20.0, -45.0, -40.0, 45.0]
    N, L = 5, 7
    B = zeros(N, N)
    for l in 1:L
        i, j, b = d.line_from[l], d.line_to[l], 1 / d.line_x[l]
        B[i, i] += b; B[j, j] += b; B[i, j] -= b; B[j, i] -= b
    end
    θ = zeros(N)
    θ[2:N] = B[2:N, 2:N] \ inj[2:N]
    F = [(θ[d.line_from[l]] - θ[d.line_to[l]]) / d.line_x[l] for l in 1:L]
    @test H * inj ≈ F atol = 1e-9
    @test is_connected(d, [1]) && compute_ptdf(d, [1]) !== nothing
    # a radial 3-bus system islands when line 2–3 is lost
    sc = single_weather_scenario(2)
    r = LASCOPFData(bus_ids = [1, 2, 3], line_from = [1, 2], line_to = [2, 3], line_x = [0.1, 0.1],
                    rate_long = [100.0, 100.0], rate_short = [120.0, 120.0], gen_bus = [1],
                    c2 = [0.01], c1 = [10.0], c0 = [0.0], pmin = [0.0], pmax = fill(200.0, 1, 2),
                    ramp = [50.0], p_prev = [50.0], load = [0 0; 20 20; 30 30], contingencies = [2],
                    prob_cont = [0.99, 0.01], gamma_rnd = 1, gamma_rsd = 0, scenarios = sc)
    @test !is_connected(r, [2])
    @test compute_ptdf(r, [2]) === nothing
    @test A.drop_islanding_contingencies!(r) == [2]
    @test isempty(r.contingencies) && r.prob_cont == [1.0]
end

@testset "line temperature: closed form against the heat-balance ODE" begin
    th = ThermalParams(psi_amb = 35.0, psi_max = 100.0, tau_thermal = 12.0, dt = 5.0, eps = 1.5)
    κ = 65.0 / 100.0^2
    ψ0, Fpre, Fpost, Ffut = 80.0, 95.0, 125.0, [110.0, 90.0, 70.0]
    R = 4
    closed = line_temperature_path(th, κ, ψ0, Fpre, Fpost, Ffut, R)
    # RK4 on dψ/dt = β'(κ F² − (ψ − ψ_amb)), one constant-flow segment at a time so the
    # integrator never steps across a switch of the flow
    bp = 1 / th.tau_thermal
    function rk4(ψ, F, len; n = 2000)
        h = len / n
        g(y) = bp * (κ * F^2 - (y - th.psi_amb))
        for _ in 1:n
            k1 = g(ψ); k2 = g(ψ + h / 2 * k1); k3 = g(ψ + h / 2 * k2); k4 = g(ψ + h * k3)
            ψ += h / 6 * (k1 + 2k2 + 2k3 + k4)
        end
        return ψ
    end
    ψ = rk4(rk4(ψ0, Fpre, th.eps), Fpost, th.dt - th.eps)          # forthcoming interval, outage at ε
    ode = [ψ]
    for s in 1:(R - 1)
        ψ = rk4(ψ, Ffut[s], th.dt)
        push!(ode, ψ)
    end
    @test closed ≈ ode atol = 1e-9
    for j in 0:3
        e, a, b, c = temperature_coefficients(th, j)
        @test a + b + sum(c; init = 0.0) ≈ 1 - e                     # weights of a convex combination
    end
    # equilibrium at the long-term rating is ψ_max
    d = paper_five_bus()
    @test thermal_kappa(d) .* d.rate_long .^ 2 .+ d.thermal.psi_amb ≈ fill(d.thermal.psi_max, 7)
end

@testset "manuscript Table II, column 1" begin
    d = paper_five_bus(rate_long = 1000.0, contingencies = Int[], thermal = ThermalParams(enforce = false))
    c = solve_centralized(d)
    @test c.dispatch[1][:, 1] ≈ [140.771, 24.229] atol = 0.05
end

@testset "grains and consensus pairs" begin
    d = paper_five_bus(contingencies = [1, 3])
    g = build_grains(d)
    @test length(g) == 1 + (2 + 1) * A.gamma_mrd(d)                 # τ + trains c = 0, 1, 2
    @test g[1].kind == :lascopf && length(g[1].subs) == 3            # base + one copy per contingency
    @test count(x -> x.kind == :scopf, g) == 3
    @test all(p -> p.a != p.b, build_pairs(d, g))
end

d = paper_five_bus(contingencies = [1, 3])
c = solve_centralized(d)

@testset "APMP = centralized ($(l2), $(inner))" for (l2, inner) in ((:joint, :direct), (:app, :direct), (:joint, :pmp), (:app, :pmp))
    r = run_apmp(d; config = APMPConfig(level2 = l2, inner_solver = inner, verbose = false,
                                        max_iter = 6000, threaded = Threads.nthreads() > 1))
    @test r.converged
    @test maxdiff(r.dispatch, c.dispatch) < 0.05
    @test r.risk_objective ≈ c.objective rtol = 1e-5
    @test maximum(filter(!isnan, r.temperatures)) <= d.thermal.psi_max + 0.05
end

@testset "PMP device solve = direct solve" begin
    dd = paper_five_bus(contingencies = Int[], thermal = ThermalParams(enforce = false), rate_long = fill(130.0, 7))
    cd = solve_centralized(dd)
    r = run_apmp(dd; config = APMPConfig(inner_solver = :pmp, verbose = false, max_iter = 6000))
    @test r.converged && maxdiff(r.dispatch, cd.dispatch) < 0.05
end

@testset "CVaR changes the here-and-now dispatch" begin
    sc = WeatherScenarioSet([0.6, 0.3, 0.1]; n_intervals = 3, names = ["mild", "normal", "heatwave"],
                            load_scale = [0.9, 1.0, 1.10], lookahead_only = true)
    mk(β; kw...) = paper_five_bus(scenarios = sc, ramp = 20.0, rate_long = fill(130.0, 7),
                                  cvar = CVaRSettings(beta = β, alpha = 0.1; kw...))
    neutral, averse = solve_centralized(mk(0.0)), solve_centralized(mk(0.9))
    @test averse.cvar < neutral.cvar - 0.5                  # less tail cost …
    @test averse.expected_cost > neutral.expected_cost      # … paid for in expectation
    @test abs(averse.dispatch[1][1, 1] - neutral.dispatch[1][1, 1]) > 0.5
    @test all(averse.dispatch[1][:, s] ≈ averse.dispatch[1][:, 1] for s in 2:3)
    # scenario-indexed forthcoming dispatch (the manuscript read literally): β has no effect
    lit(β) = paper_five_bus(scenarios = sc, ramp = 20.0, rate_long = fill(130.0, 7), here_and_now = false,
                            cvar = CVaRSettings(beta = β, alpha = 0.1))
    @test solve_centralized(lit(0.9)).dispatch[1] ≈ solve_centralized(lit(0.0)).dispatch[1] atol = 1e-3

    dd = mk(0.9)
    cfg() = APMPConfig(level2 = :joint, verbose = false, max_iter = 6000, threaded = Threads.nthreads() > 1)
    r = run_apmp(dd; config = cfg())                                   # :dual (default)
    @test r.converged
    @test r.risk_objective ≈ averse.objective rtol = 1e-6
    @test r.dispatch[1][:, 1] ≈ averse.dispatch[1][:, 1] atol = 0.1
    @test r.tail_weights ≈ [0.0, 0.0, 1.0] atol = 1e-6
    # every grain its own CVaR
    rg = run_apmp(mk(0.9; psi_mode = :grain); config = cfg())
    cg = solve_centralized(mk(0.9; psi_mode = :grain); risk = :grain)
    @test rg.converged
    @test rg.dispatch[1][:, 1] ≈ cg.dispatch[1][:, 1] atol = 0.1
    # the manuscript's split Ψ/K (10)–(11): an upper bound that here loses the risk aversion
    rs = run_apmp(mk(0.9; psi_mode = :var, psi_split = :equal); config = cfg())
    @test rs.converged
    @test rs.decomposed_objective >= rs.risk_objective - 1e-6
    @test rs.dispatch[1][:, 1] ≈ neutral.dispatch[1][:, 1] atol = 0.1
end

@testset "adapters" begin
    # PowerModels-style dictionary (per unit, base 100 MVA), as PowerModels.parse_file returns
    pm = Dict{String, Any}("baseMVA" => 100.0, "per_unit" => true, "name" => "tiny",
        "bus" => Dict("1" => Dict("bus_i" => 1, "bus_type" => 3), "2" => Dict("bus_i" => 2, "bus_type" => 1),
                      "3" => Dict("bus_i" => 3, "bus_type" => 1)),
        "branch" => Dict("1" => Dict("f_bus" => 1, "t_bus" => 2, "br_x" => 0.1, "rate_a" => 2.0, "br_status" => 1),
                         "2" => Dict("f_bus" => 2, "t_bus" => 3, "br_x" => 0.1, "rate_a" => 2.0, "br_status" => 1),
                         "3" => Dict("f_bus" => 1, "t_bus" => 3, "br_x" => 0.2, "rate_a" => 2.0, "br_status" => 1)),
        "gen" => Dict("1" => Dict("gen_bus" => 1, "pmax" => 3.0, "pmin" => 0.0, "gen_status" => 1, "model" => 2,
                                  "cost" => [0.01 * 100^2, 12.0 * 100, 0.0]),
                      "2" => Dict("gen_bus" => 3, "pmax" => 1.0, "pmin" => 0.0, "gen_status" => 1, "model" => 2,
                                  "cost" => [0.05 * 100^2, 20.0 * 100, 0.0])),
        "load" => Dict("1" => Dict("load_bus" => 2, "pd" => 1.2, "status" => 1),
                       "2" => Dict("load_bus" => 3, "pd" => 0.6, "status" => 1)))
    dp = lascopf_data_from_powermodels(pm; n_contingencies = 1, gamma_rnd = 1, gamma_rsd = 1)
    @test dp.c2 ≈ [0.01, 0.05] && dp.c1 ≈ [12.0, 20.0]
    @test dp.rate_long ≈ [200.0, 200.0, 200.0] && sum(dp.load[:, 1]) ≈ 180.0
    @test dp.contingencies == [1] && sum(dp.prob_cont) ≈ 1.0
    out, res = run_apmp_case(pm; settings = Dict("BetaCVaR" => 0.5, "ScenarioProbabilities" => "[0.7, 0.3]",
                                                  "LoadScale" => "[1.0, 1.1]", "APMPLevel2" => "joint"),
                             n_contingencies = 1, gamma_rnd = 1, gamma_rsd = 1, verbose = false)
    @test out["status"] == "FEASIBLE"
    @test sum(values(out["generator_dispatch"])) ≈ 180.0 atol = 0.1
    @test haskey(out["apmp"]["risk"], "CVaR") && length(out["apmp"]["risk"]["tail_weights"]) == 2
    st = apmp_settings(Dict("Algorithm" => "APMP", "PsiMode" => "grain", "HereAndNow" => "false"))
    @test st.cvar.psi_mode == :grain && !st.here_and_now
    @test apmp_settings(Dict()).cvar.psi_mode == :dual

    # SAHAR tables as load_case_data returns them: CostCurve_a/b/c = quadratic/linear/constant
    tb = Dict{String, Any}("name" => "tiny_sahar",
        "nodes" => DataFrame(BusNumber = [1, 2, 3], BusType = ["REF", "PQ", "PQ"]),
        "branches" => DataFrame(LineName = ["L1", "L2", "L3"], fromNode = [1, 2, 1], toNode = [2, 3, 3],
                                Reactance = [0.1, 0.1, 0.2], RateLimit = [2.0, 2.0, 2.0]),
        "thermal_generators" => DataFrame(GeneratorName = ["G1", "G2"], BusNumber = [1, 3],
                                          ActivePowerMin = [0.0, 0.0], ActivePowerMax = [3.0, 1.0],
                                          CostCurve_a = [0.01, 0.05], CostCurve_b = [12.0, 20.0],
                                          CostCurve_c = [7.0, 0.0]),
        "loads" => DataFrame(BusNumber = [2, 3], ActivePower = [1.2, 0.6]))
    dt = lascopf_data_from_tables(tb; n_contingencies = 1, gamma_rnd = 1, gamma_rsd = 1)
    @test dt.c2 ≈ [0.01, 0.05]
    @test dt.c1 ≈ [12.0, 20.0]
    @test dt.c0 ≈ [7.0, 0.0]
    @test sum(dt.load[:, 1]) ≈ 180.0
    # the same case written in MW is detected (PowerUnits = auto) and gives the same data
    tm = Dict{String, Any}(k => (v isa DataFrame ? copy(v) : v) for (k, v) in tb)
    tm["loads"].ActivePower .*= 100; tm["thermal_generators"].ActivePowerMax .*= 100
    tm["branches"].RateLimit .*= 100
    dm = lascopf_data_from_tables(tm; n_contingencies = 1, gamma_rnd = 1, gamma_rsd = 1)
    @test sum(dm.load[:, 1]) ≈ 180.0
    @test dm.rate_long ≈ dt.rate_long && dm.pmax ≈ dt.pmax
    @test A._power_scale(tb, :mw, 100.0) == 1.0 && A._power_scale(tm, :pu, 100.0) == 100.0
end

@testset "contingency screening (MATPOWER case30)" begin
    # Outages of lines 1 or 2 overload the other export line of unit 1 beyond L⁽ᶜ⁾: the
    # first three flagged lines make the problem infeasible, so the screen skips them.
    import PowerModels
    PowerModels.silence()
    pm = PowerModels.parse_file(joinpath(@__DIR__, "..", "..", "example_cases", "matpower", "case30.m"))
    raw = lascopf_data_from_powermodels(pm; n_contingencies = 3, settings = Dict("ContingencyScreening" => "false"))
    @test raw.contingencies == [1, 2, 3]
    @test_throws ErrorException solve_centralized(raw)
    d = lascopf_data_from_powermodels(pm; n_contingencies = 3)
    @test length(d.contingencies) == 3 && isempty(intersect(d.contingencies, [1, 2]))
    @test solve_centralized(d).status in A._GOOD_STATUS
end

@testset "line temperature: one formulation for LineSolverBase and APMP" begin
    E, Et = thermal_coefficients(15.0, 5.0, 1.0, 3)
    κ, ψ0, ψa, ψm = (100.0 - 40.0) / 120.0^2, 70.0, 40.0, 100.0
    Fpre, Fpost, Fn = 90.0, 140.0, [110.0, 80.0]
    ψ = line_temperature_values(E, Et, κ, ψ0, ψa, Fpre, Fpost, Fn)
    m = Model()
    @variable(m, xpre); @variable(m, xpost); @variable(m, xn[1:2])
    vals = Dict(xpre => Fpre, xpost => Fpost, xn[1] => Fn[1], xn[2] => Fn[2])
    refs = add_line_temperature_constraints!(m, E, Et, κ, ψ0, ψa, ψm, xpre, xpost, xn)
    # each constraint is Σ Et·F² ≤ (ψ_max − E·ψ0 − (1 − E)·ψ_amb)/κ, i.e. ψ_ω ≤ ψ_max
    for ω in 1:3
        lhs = JuMP.value(v -> vals[v], constraint_object(refs[ω]).func)
        rhs = constraint_object(refs[ω]).set.upper
        @test ψ[ω] ≈ E[ω] * ψ0 + (1 - E[ω]) * ψa + κ * lhs
        @test (ψ[ω] <= ψm) == (lhs <= rhs)
    end
end

@testset "thermal line device prox = Ipopt" begin
    rng_state = copy(Random.default_rng())
    Random.seed!(11)
    worst = 0.0
    for trial in 1:40
        mm = rand(1:3); n = mm + 1; R = mm + 1
        E, Et = thermal_coefficients(15.0, 5.0, 0.0, R)
        Am = zeros(R, n)
        for ω in 1:R
            Am[ω, 1] = Et[2, ω]
            for k in 1:(ω - 1)
                Am[ω, k + 1] = Et[k + 2, ω]
            end
        end
        h = 0.01 .+ rand(n); g = 200 .* randn(n) .* h; U = 50 .+ 100 .* rand(n)
        r = (20 + 60rand()) .^ 2 .* (1 .- E) .* (0.5 + rand())
        y, mu = zeros(n), zeros(R)
        thermal_line_prox!(y, mu, h, g, U, Am, r)
        mdl = Model(Ipopt.Optimizer); set_silent(mdl); set_attribute(mdl, "tol", 1e-12)
        @variable(mdl, -U[i] <= x[i = 1:n] <= U[i])
        @constraint(mdl, [ω = 1:R], sum(Am[ω, i] * x[i]^2 for i in 1:n) <= r[ω])
        @objective(mdl, Min, sum(h[i] / 2 * x[i]^2 - g[i] * x[i] for i in 1:n))
        optimize!(mdl)
        xv = value.(x)
        obj(z) = sum(h[i] / 2 * z[i]^2 - g[i] * z[i] for i in 1:n)
        worst = max(worst, maximum(abs.(y .- xv)) / max(1, maximum(abs.(xv))))
        @test all(Am * (y .^ 2) .<= r .* (1 + 1e-8) .+ 1e-8)
        @test obj(y) <= obj(xv) + 1e-6 * max(1, abs(obj(xv)))
    end
    @test worst < 1e-4
    copy!(Random.default_rng(), rng_state)
end

@testset "table costs follow the Sienna FuelCurve" begin
    tb = Dict{String, Any}("name" => "fuel",
        "nodes" => DataFrame(BusNumber = [1, 2], BusType = ["REF", "PQ"]),
        "branches" => DataFrame(LineName = ["L1"], fromNode = [1], toNode = [2], Reactance = [0.1], RateLimit = [300.0]),
        "thermal_generators" => DataFrame(GeneratorName = ["G1"], BusNumber = [1], ActivePowerMin = [0.0],
                                          ActivePowerMax = [200.0], CostCurve_a = [0.01], CostCurve_b = [12.0],
                                          CostCurve_c = [7.0], FuelCost = [2.0], VOM_Cost = [3.0], FixedCost = [5.0]),
        "hydro_generators" => DataFrame(GeneratorName = ["H1"], BusNumber = [2], ActivePowerMin = [0.0],
                                        ActivePowerMax = [50.0], VariableCost = [9.0], FuelCost = [0.0], FixedCost = [1.0]),
        "loads" => DataFrame(BusNumber = [2], ActivePower = [120.0]))
    d = lascopf_data_from_tables(tb; n_contingencies = 0, gamma_rnd = 1, gamma_rsd = 0)
    @test d.c2 ≈ [0.02, 0.0] && d.c1 ≈ [27.0, 9.0] && d.c0 ≈ [19.0, 1.0]
end

@testset "execution profile (laptop / cluster)" begin
    had = get(ENV, "SLURM_JOB_ID", nothing), get(ENV, "SLURM_NTASKS", nothing)
    delete!(ENV, "SLURM_JOB_ID")
    if nprocs() == 1
        p = apmp_execution_profile(Dict{String, Any}())
        @test p.levels == 2 && !p.cluster
        @test p.parallel == (Threads.nthreads() > 1 ? :threads : :serial)
        cfg = apmp_settings(Dict{String, Any}()).config
        @test cfg.level2 == :app && cfg.inner_solver == :direct
        ENV["SLURM_JOB_ID"] = "1"; ENV["SLURM_NTASKS"] = "9"
        p = apmp_execution_profile(Dict{String, Any}())
        @test p.levels == 3 && p.parallel == :distributed && p.workers == 8 && p.cluster
        cfg = apmp_settings(Dict{String, Any}("APMPLevels" => 1, "APMPParallel" => "serial")).config
        @test cfg.level2 == :joint && cfg.inner_solver == :direct && cfg.parallel == :serial
        # an explicit APMPLevel2 / APMPInnerSolver wins over APMPLevels: auto
        cfg = apmp_settings(Dict{String, Any}("APMPInnerSolver" => "pmp")).config
        @test cfg.inner_solver == :pmp
    end
    had[1] === nothing ? delete!(ENV, "SLURM_JOB_ID") : (ENV["SLURM_JOB_ID"] = had[1])
    had[2] === nothing ? delete!(ENV, "SLURM_NTASKS") : (ENV["SLURM_NTASKS"] = had[2])
    @test apmp_levels!(APMPConfig(), 3).inner_solver == :pmp
    @test_throws ArgumentError apmp_levels!(APMPConfig(), 4)
end

@testset "Level 1 on Distributed workers = serial" begin
    added = nprocs() == 1 ? addprocs(2; exeflags = A._project_flag()) : Int[]
    try
        ws = apmp_setup_workers()
        @test length(ws) >= 2
        @test all(w -> remotecall_fetch(isdefined, w, Main, :APMP), ws)
        for (l2, inner) in ((:app, :direct), (:app, :pmp))
            cfg(par) = APMPConfig(level2 = l2, inner_solver = inner, verbose = false, max_iter = 6000, parallel = par)
            rs = run_apmp(d; config = cfg(:serial))
            rd = run_apmp(d; config = cfg(:distributed))
            @test rd.converged && rd.iterations == rs.iterations
            @test maxdiff(rd.dispatch, rs.dispatch) < 1e-6
            @test rd.history[end].pmp_fallbacks == rs.history[end].pmp_fallbacks
        end
        # the workers drop a run's models when it ends
        @test all(w -> remotecall_eval(Main, w, :(isempty(APMP._WORKER_RUNS))), ws)
    finally
        isempty(added) || rmprocs(added)
    end
end

end # @testset "APMP"
