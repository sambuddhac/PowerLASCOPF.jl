# run_apmp_ieee_cases.jl — APMP on the IEEE SAHAR cases, checked against the centralized solve
#
#   julia --project=. examples/run_apmp_ieee_cases.jl                       # 14,30,48,57 at 2 levels
#   julia --project=. examples/run_apmp_ieee_cases.jl cases=14,30 levels=1,2,3
#   julia --project=. examples/run_apmp_ieee_cases.jl cases=57 levels=3 parallel=distributed workers=4
#
# For every case: the PowerLASCOPFSystem is built by the same loaders as the generic runner
# (example_cases/data_reader.jl), the case's LASCOPF_settings.yml is read, the problem is
# solved once by `solve_centralized` (one JuMP model, the reference), and then by
# `run_apmp_system` at each requested decomposition depth:
#   levels = 1  APP across grains, each grain one Ipopt model
#   levels = 2  … + APP across the base / N-1 copies of each SCOPF grain
#   levels = 3  … + ADMM-PMP across devices inside every copy
# A summary table is printed and written to apmp_ieee_cases.csv (option out=…).

using Printf, CSV, DataFrames
include(joinpath(@__DIR__, "..", "example_cases", "data_reader_generic.jl"))     # PowerLASCOPF + loaders
const PL = Main.PowerLASCOPF
const AP = PL.APMP

opts = Dict("cases" => "14,30,48,57", "levels" => "2", "parallel" => "serial", "workers" => "0",
            "contingencies" => "2", "out" => "apmp_ieee_cases.csv", "max_iter" => "6000")
for a in ARGS
    k, v = split(a, '='; limit = 2)
    opts[lowercase(k)] = v
end
cases = [parse(Int, c) for c in split(opts["cases"], ',')]
levels = [parse(Int, l) for l in split(opts["levels"], ',')]
parallel = Symbol(opts["parallel"])
ncont = parse(Int, opts["contingencies"])
parallel == :distributed && AP.apmp_setup_workers(max(parse(Int, opts["workers"]), 2))

"""The PowerLASCOPFSystem of IEEE `n`-bus (SAHAR CSV), built as run_case builds it."""
function build_ieee_system(n::Int)
    dir = joinpath(@__DIR__, "..", "example_cases", "IEEE_Test_Cases", "IEEE_$(n)_bus")
    f(x) = joinpath(dir, x)
    ts = first(filter(isfile, [f("TimeSeries_DA$(n)_sahar.csv"), f("TimeSeries_DA_sahar.csv")]))
    sys = PL.PowerLASCOPFSystem(PSY.System(100.0))
    nodes = powerlascopf_nodes_from_csv!(sys, f("Nodes$(n)_sahar.csv"))
    br = CSV.read(f("Trans$(n)_sahar.csv"), DataFrame)
    cont = findall(==(1), br.ContingencyMarked)
    settings = read_lascopf_settings(dir)
    rnd = Int(get(settings, "RNDIntervals", 2))
    powerlascopf_branches_from_csv!(sys, nodes, f("Trans$(n)_sahar.csv"), cont, length(cont), rnd)
    powerlascopf_thermal_generators_from_csv!(sys, nodes, f("ThermalGenerators$(n)_sahar.csv"), length(cont))
    powerlascopf_renewable_generators_from_csv!(sys, nodes, f("RenewableGenerators$(n)_sahar.csv"), Dict(), length(cont))
    powerlascopf_hydro_generators_from_csv!(sys, nodes, f("HydroGenerators$(n)_sahar.csv"), Dict(), length(cont))
    powerlascopf_loads_from_csv!(sys, nodes, f("Loads$(n)_sahar.csv"), read_timeseries_data(ts, "CSV"))
    return sys, settings
end

rows = NamedTuple[]
for n in cases
    sys, settings = build_ieee_system(n)
    rnd, rsd = Int(get(settings, "RNDIntervals", 2)), Int(get(settings, "RSDIntervals", 1))
    d, _ = PL.lascopf_data_from_system(sys; settings, n_contingencies = ncont, gamma_rnd = rnd, gamma_rsd = rsd,
                                       name = "$(n)bus")
    tc = @elapsed ref = AP.solve_centralized(d)
    @printf("\n=== IEEE %d-bus: %d buses, %d AC lines, %d units, contingencies %s, %d scenarios; centralized %.6f (%.1f s)\n",
            n, AP.n_bus(d), AP.n_line(d), AP.n_gen(d), d.line_names[d.contingencies], AP.n_scenarios(d), ref.objective, tc)
    for lv in levels
        out, res, _ = PL.run_apmp_system(sys; settings, n_contingencies = ncont, gamma_rnd = rnd, gamma_rsd = rsd,
                                         case_name = "$(n)bus", verbose = true, level2 = lv == 1 ? :joint : :app,
                                         inner_solver = lv == 3 ? :pmp : :direct, parallel = parallel,
                                         max_iter = parse(Int, opts["max_iter"]), print_every = 500)
        dmax = maximum(maximum(abs, res.dispatch[k] .- ref.dispatch[k]) for k in eachindex(ref.dispatch))
        temps = filter(!isnan, vec(res.temperatures))
        row = (case = "$(n)bus", levels = lv, parallel = string(parallel),
               workers = parallel == :distributed ? nprocs() - 1 : 0, converged = res.converged,
               iterations = res.iterations, seconds = round(res.solve_time, digits = 1),
               objective = res.risk_objective, centralized = ref.objective,
               rel_gap = (res.risk_objective - ref.objective) / abs(ref.objective),
               max_dispatch_diff_MW = dmax, pmp_fallbacks = res.history[end].pmp_fallbacks,
               max_temp_C = isempty(temps) ? NaN : maximum(temps), expected_cost = res.expected_cost, cvar = res.cvar)
        push!(rows, row)
        @printf("  levels=%d %-11s conv=%-5s iters=%5d  %7.1f s  obj %.4f (gap %+.1e)  max|ΔP| %.3f MW  PMP→Ipopt %d  Tmax %.2f °C\n",
                lv, row.parallel, row.converged, row.iterations, row.seconds, row.objective, row.rel_gap,
                row.max_dispatch_diff_MW, row.pmp_fallbacks, row.max_temp_C)
    end
end
CSV.write(opts["out"], DataFrame(rows))
println("\nSummary written to ", abspath(opts["out"]))
