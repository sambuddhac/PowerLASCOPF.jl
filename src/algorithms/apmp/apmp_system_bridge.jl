# apmp_system_bridge.jl — the APMP solver on the PowerLASCOPF object model
#
# Included in PowerLASCOPF after APMP (it needs both).  The data loaders build a
# PowerLASCOPFSystem: Nodes, transmissionLines with their LineSolverBase, Extended
# {Thermal, Renewable, Hydro} generators with their Extended*Cost (Sienna cost cores),
# and Loads.  This file reads that system, runs APMP, and writes the answer back:
#
#   lascopf_data_from_system  PowerLASCOPFSystem → APMP.LASCOPFData (costs through
#                             sienna_cost_coefficients, contingencies from the lines'
#                             cont_scen_tracker, units detected as in the table adapter)
#   sync_line_solvers!        the temperature model APMP enforces — eq. (9a)
#                             coefficients, κ, ψ0, ψ_amb, ψ_max, short-term rating — into
#                             each line's LineSolverBase (set_thermal_model!), so the
#                             legacy line solver and APMP state the same constraint
#   apply_apmp_results!       dispatch, next-interval dispatch, flows and temperatures
#                             back into the generator, line and node objects
#   run_apmp_system           the three above, with the laptop / cluster execution profile

"""Where each APMP bus, line and unit lives in the PowerLASCOPFSystem."""
struct APMPSystemMap
    nodes::Vector{Any}          # Node of APMP bus n
    lines::Vector{Any}          # transmissionLine of APMP line l
    gens::Vector{Any}           # Extended*Generator of APMP unit g
    skipped_lines::Vector{String}
    pscale::Float64             # MW per unit of the objects' power fields
end

const PSY_TWO_TERMINAL_HVDC = isdefined(PSY, :TwoTerminalHVDCLine) ? PSY.TwoTerminalHVDCLine : getfield(PSY, :HVDCLine)

_raw(x, f::Symbol, default = nothing) = hasfield(typeof(x), f) ? getfield(x, f) : default
_bus_number(bus) = PSY.get_number(bus)
_is_ac_line(br) = !(br isa PSY_TWO_TERMINAL_HVDC) && hasfield(typeof(br), :x) && hasfield(typeof(br), :rating)

# The objects keep the numbers of the input tables (SAHAR: per unit for IEEE 5/14, MW
# for 30/48/57/118/300).  Same rule as APMP._power_scale.
function _system_power_scale(sys::PowerLASCOPFSystem, units::Symbol, base_mva::Float64)
    units === :pu && return base_mva
    units === :mw && return 1.0
    units === :auto || throw(ArgumentError("APMP: PowerUnits must be auto, pu or MW (got $units)"))
    largest = 0.0
    for l in sys.extended_loads
        largest = max(largest, abs(l.Pl_nominal), abs(Float64(_raw(l.load_type, :active_power, 0.0))))
    end
    for eg in sys.extended_thermal_generators
        lim = _raw(eg.generator, :active_power_limits)
        lim === nothing || (largest = max(largest, lim.max))
    end
    for eg in sys.extended_renewable_generators
        largest = max(largest, Float64(_raw(eg.generator, :rating, 0.0)))
    end
    for eg in sys.extended_hydro_generators
        lim = _raw(eg.generator, :active_power_limits)
        lim === nothing || (largest = max(largest, lim.max))
    end
    return largest > 20.0 ? 1.0 : base_mva
end

# Load of one Load object at interval t (5-minute steps from hour `hour` of its PL
# array, linearly interpolated between hours), or its nominal demand.
function _load_value(l, hour::Int, t::Int, dt_min::Float64)
    prof = l.Pl_profile
    (hour <= 0 || isempty(prof)) && return l.Pl_nominal
    x = hour + (t - 1) * dt_min / 60.0
    h0 = clamp(floor(Int, x), 1, length(prof))
    h1 = min(h0 + 1, length(prof))
    return prof[h0] + (prof[h1] - prof[h0]) * (x - floor(x))
end

"""
    lascopf_data_from_system(sys::PowerLASCOPFSystem; settings = Dict(), n_contingencies = 2,
                             gamma_rnd = 2, gamma_rsd = 1, base_mva = 100.0, name = "case")
        -> (LASCOPFData, APMPSystemMap)

The APMP data of a PowerLASCOPFSystem built by the data loaders:

* buses from `sys.nodes` (the REF bus is the angle reference);
* AC lines from `sys.transmission_lines` (x, rating; two-terminal HVDC links are left
  out of the DC network and listed in the map), contingency candidates = lines with
  `cont_scen_tracker > 0` (ContingencyMarked), screened as in the table adapter;
* units from the extended thermal, renewable and hydro generators, with their cost from
  the Extended*Cost / Sienna cost core (`sienna_cost_coefficients`: FuelCurve × fuel
  price + VOM, fixed cost in c0), limits and ramp rates (per minute) from the PSY device;
* demand from `sys.extended_loads` — the nominal demand, or with setting `LoadHour = h`
  the PL array (nominal × hourly shape) from hour h on, interpolated to the dispatch
  intervals; `LoadProfile` multiplies either.

Power fields are read in the unit of the input tables and converted with `PowerUnits`
(auto/pu/MW); weather scenarios, CVaR and temperatures come from `settings` (see
`APMP.apmp_settings`).
"""
function lascopf_data_from_system(sys::PowerLASCOPFSystem; settings::AbstractDict = Dict{String, Any}(),
                                  n_contingencies::Int = 2, gamma_rnd::Int = 2, gamma_rsd::Int = 1,
                                  base_mva::Float64 = 100.0, name::String = "case")
    st = APMP.apmp_settings(settings)
    T = gamma_rnd + gamma_rsd + 1
    isempty(sys.nodes) && throw(ArgumentError("APMP: the PowerLASCOPFSystem has no nodes"))
    pscale = _system_power_scale(sys, st.power_units, base_mva)
    @info "APMP: PowerLASCOPFSystem power fields read in $(pscale == 1.0 ? "MW" : "per unit on $(base_mva) MVA") (PowerUnits = $(st.power_units))"

    nodes = sys.nodes
    bus_ids = [_bus_number(n.node_type) for n in nodes]
    bidx = Dict(b => i for (i, b) in enumerate(bus_ids))
    ref = something(findfirst(n -> PSY.get_bustype(n.node_type) == PSY.ACBusTypes.REF, nodes), 1)

    lf, lt, lx, lr, ln, lcont = Int[], Int[], Float64[], Float64[], String[], Bool[]
    line_objs, skipped = Any[], String[]
    for tl in sys.transmission_lines
        br = tl.transl_type
        if !_is_ac_line(br) || !(Float64(getfield(br, :x)) > 0)
            push!(skipped, PSY.get_name(br))
            continue
        end
        arc = PSY.get_arc(br)
        f, t = _bus_number(PSY.get_from(arc)), _bus_number(PSY.get_to(arc))
        (haskey(bidx, f) && haskey(bidx, t)) || throw(ArgumentError("APMP: line $(PSY.get_name(br)) ends on an unknown bus"))
        rate = Float64(getfield(br, :rating)) * pscale
        push!(lf, bidx[f]); push!(lt, bidx[t]); push!(lx, Float64(getfield(br, :x)))
        push!(lr, rate > 0 ? rate : 1e4)
        push!(ln, PSY.get_name(br))
        push!(lcont, tl.cont_scen_tracker > 0)
        push!(line_objs, tl)
    end
    isempty(skipped) || @info "APMP: left out of the DC network (HVDC or zero reactance)" lines = skipped

    dt = st.thermal.dt
    costscale = st.cost_units == :pu ? 1.0 / base_mva : 1.0
    gb, gn, gk, c2, c1, c0, pmin, pmaxv, ramp, gen_objs = Int[], String[], Symbol[], Float64[], Float64[],
                                                          Float64[], Float64[], Float64[], Float64[], Any[]
    function addgen!(eg, cost, kind, lo, hi, r)
        gen = eg.generator
        Bool(_raw(gen, :available, true)) || return
        b = _bus_number(PSY.get_bus(gen))
        haskey(bidx, b) || throw(ArgumentError("APMP: unit $(PSY.get_name(gen)) sits on unknown bus $b"))
        a2, a1, a0 = sienna_cost_coefficients(cost)
        push!(gb, bidx[b]); push!(gn, PSY.get_name(gen)); push!(gk, kind)
        push!(c2, a2 * costscale^2); push!(c1, a1 * costscale); push!(c0, a0)
        push!(pmin, lo); push!(pmaxv, hi); push!(ramp, r); push!(gen_objs, eg)
    end
    _ramp(gen, hi) = (rl = _raw(gen, :ramp_limits); rl === nothing || !(rl.up > 0) ? max(hi, 1.0) : rl.up * pscale * dt)
    for eg in sys.extended_thermal_generators
        lim = getfield(eg.generator, :active_power_limits)
        hi = lim.max * pscale
        addgen!(eg, eg.thermal_cost_function, :thermal, lim.min * pscale, hi, _ramp(eg.generator, hi))
    end
    for eg in sys.extended_renewable_generators
        hi = Float64(_raw(eg.generator, :rating, 0.0)) * pscale
        pm = string(PSY.get_prime_mover_type(eg.generator))
        addgen!(eg, eg.renewable_cost_function, occursin("PV", uppercase(pm)) ? :solar : :wind, 0.0, hi, max(hi, 1.0))
    end
    for eg in sys.extended_hydro_generators
        lim = _raw(eg.generator, :active_power_limits)
        lim === nothing && continue
        hi = lim.max * pscale
        addgen!(eg, eg.hydro_cost_function, :hydro, lim.min * pscale, hi, _ramp(eg.generator, hi))
    end
    isempty(gb) && throw(ArgumentError("APMP: the PowerLASCOPFSystem has no available units"))

    hour = Int(APMP._setting(settings, "LoadHour", 0))
    prof = APMP._load_profile(st, T)
    load = zeros(length(bus_ids), T)
    for l in sys.extended_loads
        Bool(_raw(l.load_type, :available, true)) || continue
        b = _bus_number(PSY.get_bus(l.load_type))
        haskey(bidx, b) || throw(ArgumentError("APMP: load $(PSY.get_name(l.load_type)) sits on unknown bus $b"))
        for t in 1:T
            load[bidx[b], t] += abs(_load_value(l, hour, t, dt)) * pscale * prof[t]
        end
    end

    d = APMP.LASCOPFData(name = name, base_mva = base_mva, bus_ids = bus_ids, ref_bus = ref,
                         line_from = lf, line_to = lt, line_x = lx, rate_long = lr,
                         rate_short = lr .* max(st.short_factor, 1.0), line_names = ln,
                         gen_bus = gb, gen_names = gn, gen_kind = gk, c2 = c2, c1 = c1, c0 = c0,
                         pmin = pmin, pmax = repeat(pmaxv, 1, T), ramp = ramp, p_prev = copy(pmin),
                         load = load, gamma_rnd = gamma_rnd, gamma_rsd = gamma_rsd,
                         scenarios = APMP._scenario_set(st, T), cvar = st.cvar, thermal = st.thermal,
                         here_and_now = st.here_and_now)
    d = APMP._finish_data!(d, lcont, st.cont_prob, n_contingencies; screen = st.screen)
    return d, APMPSystemMap(collect(Any, nodes), line_objs, gen_objs, skipped, pscale)
end

"""
    sync_line_solvers!(map, d; psi0 = initial temperatures) -> map

Writes the temperature model of every APMP line into its LineSolverBase:
`thermal_coefficients(τ_th, δt, ε, Γ_RND)`, κ, ψ0, ψ_amb, ψ_max (°C, as in the settings),
`cont_count` = number of contingencies, and `Pt_max` = the short-term rating L⁽ᶜ⁾ (MW).
"""
function sync_line_solvers!(m::APMPSystemMap, d::APMP.LASCOPFData;
                            psi0::Vector{Float64} = APMP.initial_line_temperatures(d, APMP.NetworkCache(d)))
    th = d.thermal
    E, Et = thermal_coefficients(th.tau_thermal, th.dt, th.eps, d.gamma_rnd)
    kappa = APMP.thermal_kappa(d)
    for (l, tl) in enumerate(m.lines)
        ls = tl.solver_line_base
        ls.cont_count = max(APMP.n_cont(d), 1)
        set_thermal_model!(ls; E_coeff = E, E_temp_coeff = Et, kappa = kappa[l], temp_init = psi0[l],
                           temp_amb = th.psi_amb, max_temp = th.psi_max, RND_int = d.gamma_rnd)
        ls.Pt_max = d.rate_short[l]
    end
    return m
end

"""
    apply_apmp_results!(map, res) -> map

Writes the APMP answer (weather scenario 1, MW, in the objects' power unit) into the
PowerLASCOPF objects: each generator's `Pg` (forthcoming interval τ), `P_gen_next`
(τ + 1 in the no-outage train) and `P_gen_prev`; each line's `pt1`/`pt2` (base-case
flow from→to / to→from) and its LineSolverBase `temp_init`; each node's `P_avg`
(net injection).
"""
function apply_apmp_results!(m::APMPSystemMap, res::APMP.APMPResult)
    d = res.data
    net = APMP.NetworkCache(d)
    idx = APMP.grain_index(res.grains)
    P = res.dispatch[1][:, 1]
    Pn = haskey(idx, (0, 1)) ? res.dispatch[idx[(0, 1)]][:, 1] : P
    for (g, eg) in enumerate(m.gens)
        hasfield(typeof(eg), :Pg) || continue
        eg.Pg = P[g] / m.pscale
        hasfield(typeof(eg), :P_gen_next) && (eg.P_gen_next = Pn[g] / m.pscale)
        hasfield(typeof(eg), :P_gen_prev) && (eg.P_gen_prev = d.p_prev[g] / m.pscale)
    end
    F = APMP.line_flows(net, d, Int[], P, APMP.load_at(d, 1, 1))
    for (l, tl) in enumerate(m.lines)
        tl.pt1, tl.pt2 = F[l] / m.pscale, -F[l] / m.pscale
        tl.solver_line_base.temp_init = res.initial_temperatures[l]
    end
    inj = zeros(APMP.n_bus(d))
    for g in 1:APMP.n_gen(d)
        inj[d.gen_bus[g]] += P[g]
    end
    inj .-= APMP.load_at(d, 1, 1)
    for (n, node) in enumerate(m.nodes)
        hasfield(typeof(node), :P_avg) && (node.P_avg = inj[n] / m.pscale)
    end
    return m
end

"""
    prepare_apmp_execution!(cfg, profile) -> cfg

For `parallel = :distributed`: adds the worker processes the profile asks for — through
`ClusterManagers.SlurmManager` inside a Slurm job, locally otherwise — and loads APMP on
them (`APMP.apmp_setup_workers`).  Falls back to serial if no worker can be started.
"""
function prepare_apmp_execution!(cfg::APMP.APMPConfig, profile)
    cfg.parallel == :distributed || return cfg
    missing_workers = profile.workers - (nprocs() - 1)
    try
        if missing_workers > 0 && haskey(ENV, "SLURM_JOB_ID")
            # ClusterManagers is loaded on demand (a project dependency, not used elsewhere);
            # invokelatest lets addprocs see the methods it defines.
            cm = Base.require(Base.PkgId(Base.UUID("34f1f09b-3a8b-5176-ab39-66d58a4d544e"), "ClusterManagers"))
            mgr = Base.invokelatest(getfield(cm, :SlurmManager), missing_workers)
            Base.invokelatest(APMP.apmp_setup_workers; manager = mgr)
        else
            APMP.apmp_setup_workers(profile.workers)
        end
    catch e
        @warn "APMP: could not start worker processes; solving the grains serially" exception = e
    end
    nprocs() > 1 || (cfg.parallel = :serial)
    return cfg
end

"""
    run_apmp_system(sys; settings = Dict(), n_contingencies = 2, gamma_rnd = 2, gamma_rsd = 1,
                    case_name = "case", verbose = true, kwargs...) -> (Dict, APMPResult, APMPSystemMap)

APMP on a PowerLASCOPFSystem: `lascopf_data_from_system` → execution profile
(`APMPLevels`, `APMPParallel`, `APMPWorkers`; laptop: 2 levels, cluster: 3 levels on
Distributed workers) → `run_apmp` → `sync_line_solvers!` and `apply_apmp_results!`.
Keyword arguments override `APMPConfig` fields (e.g. `max_iter = 500`, `parallel = :serial`).
"""
function run_apmp_system(sys::PowerLASCOPFSystem; settings::AbstractDict = Dict{String, Any}(),
                         n_contingencies::Int = 2, gamma_rnd::Int = 2, gamma_rsd::Int = 1,
                         case_name::AbstractString = "case", verbose::Bool = true, kwargs...)
    d, m = lascopf_data_from_system(sys; settings, n_contingencies, gamma_rnd, gamma_rsd, name = String(case_name))
    st = APMP.apmp_settings(settings)
    cfg = st.config
    cfg.verbose = verbose
    for (k, v) in kwargs
        setfield!(cfg, k, convert(fieldtype(APMP.APMPConfig, k), v))
    end
    prepare_apmp_execution!(cfg, st.profile)
    if verbose
        levels = cfg.level2 == :joint ? 1 : cfg.inner_solver == :pmp ? 3 : 2
        println("  APMP on the PowerLASCOPFSystem objects: $(APMP.n_bus(d)) buses, $(APMP.n_line(d)) AC lines, " *
                "$(APMP.n_gen(d)) units, $(APMP.n_cont(d)) contingencies $(d.line_names[d.contingencies]), " *
                "$(APMP.n_scenarios(d)) weather scenario(s), Γ_RND=$(d.gamma_rnd), Γ_RSD=$(d.gamma_rsd)")
        println("  execution: $(st.profile.cluster ? "cluster" : "laptop") profile → $levels level(s) " *
                "(level2 = $(cfg.level2), inner = $(cfg.inner_solver)), grains $(cfg.parallel)" *
                (cfg.parallel == :distributed ? " on $(nprocs() - 1) workers" : ""))
        println("  risk: β_CVaR=$(d.cvar.beta), α_CVaR=$(d.cvar.alpha), Ψ mode $(d.cvar.psi_mode); " *
                "temperatures ψ_amb=$(d.thermal.psi_amb) °C, ψ_max=$(d.thermal.psi_max) °C")
    end
    res = APMP.run_apmp(d; config = cfg)
    sync_line_solvers!(m, res.data; psi0 = res.initial_temperatures)
    apply_apmp_results!(m, res)
    out = APMP.apmp_results_dict(res; case_name)
    out["apmp"]["source"] = "PowerLASCOPFSystem (Extended*Cost via sienna_cost_coefficients, LineSolverBase synced)"
    out["apmp"]["levels"] = cfg.level2 == :joint ? 1 : cfg.inner_solver == :pmp ? 3 : 2
    out["apmp"]["parallel"] = string(cfg.parallel)
    out["apmp"]["workers"] = cfg.parallel == :distributed ? nprocs() - 1 : 0
    out["apmp"]["pmp_fallbacks"] = isempty(res.history) ? 0 : res.history[end].pmp_fallbacks
    out["apmp"]["hvdc_left_out"] = m.skipped_lines
    return out, res, m
end
