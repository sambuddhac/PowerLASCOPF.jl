# Integration test: APMP on the PowerLASCOPFSystem objects (IEEE 14-bus, SAHAR CSV).
#
#   julia --project=. test/apmp/test_system_bridge.jl
#
# Loads the PowerLASCOPF source and the data loaders as the generic runner does (about a
# minute), builds the system, and checks
#   * sienna_cost_coefficients on the Sienna / Extended* costs the loaders build,
#   * lascopf_data_from_system against the table adapter on the same files,
#   * after run_apmp_system: the LineSolverBase of every line holds the temperature model
#     APMP enforced (same temperatures from the line solver's fields), and the dispatch
#     was written back into the generator objects.

using Test, CSV, DataFrames, JuMP
include(joinpath(@__DIR__, "..", "..", "example_cases", "data_reader_generic.jl"))   # PowerLASCOPF + loaders
const PL = Main.PowerLASCOPF
const AP = PL.APMP

case = joinpath(@__DIR__, "..", "..", "example_cases", "IEEE_Test_Cases", "IEEE_14_bus")
f(name) = joinpath(case, name)
sys = PL.PowerLASCOPFSystem(PSY.System(100.0))
nodes = powerlascopf_nodes_from_csv!(sys, f("Nodes14_sahar.csv"))
br = CSV.read(f("Trans14_sahar.csv"), DataFrame)
cont = findall(==(1), br.ContingencyMarked)
powerlascopf_branches_from_csv!(sys, nodes, f("Trans14_sahar.csv"), cont, length(cont), 2)
powerlascopf_thermal_generators_from_csv!(sys, nodes, f("ThermalGenerators14_sahar.csv"), length(cont))
powerlascopf_renewable_generators_from_csv!(sys, nodes, f("RenewableGenerators14_sahar.csv"), Dict(), length(cont))
powerlascopf_hydro_generators_from_csv!(sys, nodes, f("HydroGenerators14_sahar.csv"), Dict(), length(cont))
powerlascopf_loads_from_csv!(sys, nodes, f("Loads14_sahar.csv"), read_timeseries_data(f("TimeSeries_DA_sahar.csv"), "CSV"))

settings = Dict{String, Any}("ContingencyProbability" => 0.01, "BetaCVaR" => 0.0)   # one weather scenario

@testset "APMP on the PowerLASCOPFSystem (IEEE 14-bus)" begin
    @testset "Sienna / Extended* costs" begin
        eg = first(sys.extended_thermal_generators)              # nodeA: 20·(0.043 P² + 14 P) + 3.55 P, fixed 4
        @test all(PL.sienna_cost_coefficients(eg.thermal_cost_function) .≈ (20 * 0.043, 20 * 14 + 3.55, 4.0))
        @test PL.sienna_cost_coefficients(eg.thermal_cost_function; include_fixed = false)[3] ≈ 0.0
        h = first(sys.extended_hydro_generators)                 # CostCurve(VariableCost) + fixed
        @test all(PL.sienna_cost_coefficients(h.hydro_cost_function) .≈ (0.0, 10.0, 5.0))
        r = first(sys.extended_renewable_generators)
        @test all(PL.sienna_cost_coefficients(r.renewable_cost_function) .≈ (0.0, 0.22, 0.0))
        su = IS.CostCurve(IS.QuadraticCurve(1.0, 2.0, 3.0), IS.UnitSystem.SYSTEM_BASE)
        @test all(PL.sienna_cost_coefficients(su; system_base = 100.0) .≈ (1e-4, 0.02, 3.0))
        # the legacy GenSolver objective now reads the FuelCurve (it failed on it before)
        # (Pg = 100 MW, committed).  The interval's APP terms cannot be evaluated: the loader
        # sizes D with cont_count + 1 entries and Pg_next_nu with cont_count, and
        # regularization_term indexes PgNext by both (legacy, left as is), so the check
        # uses the scalar regularization r·Pg² the struct also allows (r = 0.5).
        T = typeof(eg.thermal_cost_function.regularization_term)
        ec = PL.ExtendedThermalGenerationCost{T}(eg.thermal_cost_function.thermal_cost_core, 0.5)
        @test PL.build_thermal_cost_expression(ec, 100.0, 1.0) ≈
              20 * (0.043 * 100^2 + 14 * 100) + 3.55 * 100 + 4.0 + 0.5 * 100^2
    end

    ds, m = PL.lascopf_data_from_system(sys; settings, n_contingencies = 2, gamma_rnd = 2, gamma_rsd = 1, name = "14bus")
    @testset "system bridge = table adapter" begin
        tables = Dict{String, Any}("name" => "14bus",
            "nodes" => CSV.read(f("Nodes14_sahar.csv"), DataFrame), "branches" => br,
            "thermal_generators" => CSV.read(f("ThermalGenerators14_sahar.csv"), DataFrame),
            "renewable_generators" => CSV.read(f("RenewableGenerators14_sahar.csv"), DataFrame),
            "hydro_generators" => CSV.read(f("HydroGenerators14_sahar.csv"), DataFrame),
            "loads" => CSV.read(f("Loads14_sahar.csv"), DataFrame))
        dt = AP.lascopf_data_from_tables(tables; settings, n_contingencies = 2, gamma_rnd = 2, gamma_rsd = 1)
        @test m.pscale == 100.0                                   # IEEE 14 SAHAR is per unit
        @test ds.line_names == dt.line_names && ds.line_x ≈ dt.line_x && ds.rate_long ≈ dt.rate_long
        @test ds.load ≈ dt.load && ds.ref_bus == dt.ref_bus
        @test ds.contingencies == dt.contingencies
        @test m.skipped_lines == ["DCLine3", "DCLine4"]
        # the loader skips HydroPumpedStorage; compare the units both have
        for (g, name) in enumerate(ds.gen_names)
            k = findfirst(==(name), dt.gen_names)
            @test k !== nothing
            @test (ds.c2[g], ds.c1[g], ds.c0[g]) == (dt.c2[k], dt.c1[k], dt.c0[k])
            @test ds.pmin[g] ≈ dt.pmin[k] && ds.pmax[g, 1] ≈ dt.pmax[k, 1] && ds.ramp[g] ≈ dt.ramp[k]
        end
    end

    @testset "run_apmp_system writes back and syncs LineSolverBase" begin
        out, res, mm = PL.run_apmp_system(sys; settings, n_contingencies = 2, gamma_rnd = 2, gamma_rsd = 1,
                                          case_name = "14bus", verbose = false, parallel = :serial)
        @test res.converged
        d = res.data
        th = d.thermal
        E, Et = PL.thermal_coefficients(th.tau_thermal, th.dt, th.eps, d.gamma_rnd)
        net = AP.NetworkCache(d)
        idx = AP.grain_index(res.grains)
        for (c, lout) in enumerate(d.contingencies), (l, tl) in enumerate(mm.lines)
            l == lout && continue
            ls = tl.solver_line_base
            @test ls.E_coeff ≈ E && ls.E_temp_coeff ≈ Et && ls.RND_int == d.gamma_rnd
            @test ls.Pt_max ≈ d.rate_short[l] && ls.max_temp == th.psi_max
            # temperatures from the line solver's own fields = APMP's evaluation
            P = res.dispatch[1][:, 1]
            Fpre = AP.line_flows(net, d, Int[], P, AP.load_at(d, 1, 1))[l]
            Fpost = AP.line_flows(net, d, [lout], P, AP.load_at(d, 1, 1))[l]
            Fn = [AP.line_flows(net, d, [lout], res.dispatch[idx[(c, k)]][:, 1], AP.load_at(d, k + 1, 1))[l]
                  for k in 1:(d.gamma_rnd - 1)]
            ψ = PL.line_temperature_values(ls.E_coeff, ls.E_temp_coeff, ls.alpha_factor / ls.beta_factor,
                                           ls.temp_init, ls.temp_amb, Fpre, Fpost, Fn)
            @test ψ ≈ res.temperatures[l, c, :] rtol = 1e-9
        end
        g1 = first(sys.extended_thermal_generators)
        @test g1.Pg ≈ res.dispatch[1][1, 1] / mm.pscale
        @test out["apmp"]["levels"] == 2 && out["apmp"]["hvdc_left_out"] == ["DCLine3", "DCLine4"]
    end
end
