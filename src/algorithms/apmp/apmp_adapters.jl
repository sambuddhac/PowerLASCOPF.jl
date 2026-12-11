# apmp_adapters.jl — building LASCOPFData from the existing PowerLASCOPF inputs
#
#   lascopf_data_from_tables   the DataFrames returned by load_case_data (SAHAR CSV/JSON,
#                              RTS-GMLC, …) — i.e. the `system_data` Dict that
#                              run_case passes to execute_simulation
#   lascopf_data_from_powermodels  a PowerModels network dictionary (PowerModels.parse_file
#                              of a MATPOWER .m or PSS/E .raw file)
#   apmp_settings              the APMP/CVaR/weather keys of LASCOPF_settings.yml
#   run_apmp_case              one call from the generic runner: data → run_apmp → the
#                              result Dict that execute_simulation returns
#   paper_five_bus             the 5-bus system of the manuscript (Fig. 2, Table I)

# ─────────────────────────────────────────────────────────────────────────────
# Settings
# ─────────────────────────────────────────────────────────────────────────────

_setting(settings, key, default) = (v = get(settings, key, nothing); v === nothing || v == "" ? default : v)

function _as_vector(v)
    v isa AbstractVector && return Float64.(v)
    v isa Real && return [Float64(v)]
    s = strip(String(string(v)), ['[', ']', ' '])
    isempty(s) && return Float64[]
    return [parse(Float64, strip(x)) for x in split(s, ',')]
end

_as_symbol(v) = Symbol(lowercase(strip(string(v))))
_as_bool(v) = v isa Bool ? v : v isa Real ? v != 0 : lowercase(strip(string(v))) in ("true", "yes", "1")

"""
    apmp_settings(settings) -> NamedTuple

Reads the APMP keys of LASCOPF_settings.yml (all optional; lists are written
`[a, b, c]`):

| key | meaning | default |
|---|---|---|
| `Algorithm` | `APMP` selects this solver in `execute_simulation` | legacy |
| `ScenarioProbabilities` | pr^sc | `[1.0]` |
| `ScenarioNames` | names, comma separated | sc1, sc2, … |
| `LoadScale`, `VREScale` | per-scenario multipliers (look-ahead intervals when `HereAndNow`) | 1 |
| `HereAndNow` | forthcoming dispatch shared by all weather scenarios | true |
| `ContingencyScreening` | skip flagged lines that cannot be secured (N-1 at τ, N-1-1 at a train's end) | true |
| `LoadProfile` | per-interval load multipliers (τ, τ+1, …) | flat |
| `BetaCVaR`, `AlphaCVaR` | β_CVaR, α_CVaR (tail mass) | 0, 0.05 |
| `PsiMode`, `PsiSplit`, `PsiInitial` | see `CVaRSettings` | dual, equal, 0 |
| `ContingencyProbability` | prob⁽ᶜ⁾ of each outage | 0.01 |
| `ShortTermRatingFactor` | L⁽ᶜ⁾ / L⁽⁰⁾ | 1.2 |
| `AmbientTemperature`, `MaxConductorTemperature` | ψ_amb, ψ_max (°C) | 40, 100 |
| `ThermalTimeConstant`, `IntervalMinutes`, `OutageTimeMinutes` | 1/β', δt, ε (min) | 15, 5, 0 |
| `EnforceTemperature` | line-temperature limits on/off | true |
| `CostUnits` | `MW` (\$/MW²h, \$/MWh) or `pu` (per-unit power) | MW |
| `PowerUnits` | power columns of the tables: `pu` (on the case base), `MW`, or `auto` | auto |
| `APMPLevels` | decomposition depth 1, 2, 3 or `auto` (laptop 2, cluster 3); see `apmp_levels!` | auto |
| `APMPParallel` | `serial`, `threads`, `distributed` or `auto` (laptop serial/threads, cluster distributed) | auto |
| `APMPWorkers` | worker processes for `distributed` (0: Slurm tasks − 1, or half the cores) | 0 |
| `APMPLevel2` | `app` or `joint` (overrides `APMPLevels: auto`) | app |
| `APMPInnerSolver` | `direct` or `pmp` (overrides `APMPLevels: auto`) | direct |
| `APMPMaxIterations`, `APMPTolerance`, `APMPGamma` | Level-1 limits, γ₀ | 3000, 0.01, auto |
| `APMPPMPMaxIterations`, `APMPPMPTolerance` | Level-3 limits (then Ipopt) | 5000, 1e-5 |
| `APMPThreaded` | solve grains on threads (older spelling of `APMPParallel: threads`) | false |

The returned `profile` (see `apmp_execution_profile`) says where the run is going and
how many workers a distributed run wants.
"""
function apmp_settings(settings::AbstractDict)
    prob = _as_vector(_setting(settings, "ScenarioProbabilities", [1.0]))
    names_raw = _setting(settings, "ScenarioNames", nothing)
    names = names_raw === nothing ? nothing : [strip(x) for x in split(strip(string(names_raw), ['[', ']']), ',')]
    cvar = CVaRSettings(beta = Float64(_setting(settings, "BetaCVaR", 0.0)),
                        alpha = Float64(_setting(settings, "AlphaCVaR", 0.05)),
                        psi = Float64(_setting(settings, "PsiInitial", 0.0)),
                        psi_mode = _as_symbol(_setting(settings, "PsiMode", "dual")),
                        psi_split = _as_symbol(_setting(settings, "PsiSplit", "equal")))
    thermal = ThermalParams(psi_amb = Float64(_setting(settings, "AmbientTemperature", 40.0)),
                            psi_max = Float64(_setting(settings, "MaxConductorTemperature", 100.0)),
                            tau_thermal = Float64(_setting(settings, "ThermalTimeConstant", 15.0)),
                            dt = Float64(_setting(settings, "IntervalMinutes", 5.0)),
                            eps = Float64(_setting(settings, "OutageTimeMinutes", 0.0)),
                            enforce = _as_bool(_setting(settings, "EnforceTemperature", true)))
    gamma = _setting(settings, "APMPGamma", 0.0)
    cfg = APMPConfig(level2 = _as_symbol(_setting(settings, "APMPLevel2", "app")),
                     inner_solver = _as_symbol(_setting(settings, "APMPInnerSolver", "direct")),
                     max_iter = Int(_setting(settings, "APMPMaxIterations", 3000)),
                     tol = Float64(_setting(settings, "APMPTolerance", 1e-2)),
                     gamma = gamma isa Real ? Float64(gamma) : 0.0,
                     pmp_max_iter = Int(_setting(settings, "APMPPMPMaxIterations", 5000)),
                     pmp_tol = Float64(_setting(settings, "APMPPMPTolerance", 1e-5)),
                     threaded = _as_bool(_setting(settings, "APMPThreaded", false)))
    profile = apmp_execution_profile(settings)
    explicit_split = haskey(settings, "APMPLevel2") || haskey(settings, "APMPInnerSolver")
    (profile.explicit_levels || !explicit_split) && apmp_levels!(cfg, profile.levels)
    cfg.parallel = cfg.threaded && profile.parallel == :serial ? :threads : profile.parallel
    return (prob = prob, names = names,
            load_scale = _as_vector(_setting(settings, "LoadScale", fill(1.0, length(prob)))),
            vre_scale = _as_vector(_setting(settings, "VREScale", fill(1.0, length(prob)))),
            load_profile = _as_vector(_setting(settings, "LoadProfile", Float64[])),
            cont_prob = Float64(_setting(settings, "ContingencyProbability", 0.01)),
            short_factor = Float64(_setting(settings, "ShortTermRatingFactor", 1.2)),
            cost_units = _as_symbol(_setting(settings, "CostUnits", "MW")),
            power_units = _as_symbol(_setting(settings, "PowerUnits", "auto")),
            here_and_now = _as_bool(_setting(settings, "HereAndNow", true)),
            screen = _as_bool(_setting(settings, "ContingencyScreening", true)),
            cvar = cvar, thermal = thermal, config = cfg, profile = profile)
end

# ─────────────────────────────────────────────────────────────────────────────
# DataFrames (SAHAR and other formats read by load_case_data)
# ─────────────────────────────────────────────────────────────────────────────

_hascol(df, c::Symbol) = df !== nothing && c in propertynames(df)
_nrows(df) = df === nothing ? 0 : size(df, 1)
function _num(df, c::Symbol, i::Int, default::Float64)
    _hascol(df, c) || return default
    v = df[i, c]
    (v === missing || v === nothing) && return default
    v isa AbstractString && (isempty(strip(v)) && return default; v = tryparse(Float64, v); v === nothing && return default)
    x = Float64(v)
    return isfinite(x) ? x : default
end
_str(df, c::Symbol, i::Int, default::String) =
    _hascol(df, c) && df[i, c] !== missing ? string(df[i, c]) : default
_available(df, i) = !_hascol(df, :Available) || _as_bool(coalesce(df[i, :Available], true))

# MW per table unit.  The SAHAR files are per unit on base_mva for some cases (IEEE 5,
# 14) and MW for others (IEEE 30, 48, 57, 118, 300).  `:auto` reads MW when any single
# load or unit exceeds 20 per unit (2 GW at 100 MVA), which the per-unit files never do.
function _power_scale(tables::AbstractDict, units::Symbol, base_mva::Float64)
    units === :pu && return base_mva
    units === :mw && return 1.0
    units === :auto || throw(ArgumentError("APMP: PowerUnits must be auto, pu or MW (got $units)"))
    largest = 0.0
    for (key, col) in (("loads", :ActivePower), ("thermal_generators", :ActivePowerMax),
                       ("renewable_generators", :Rating), ("hydro_generators", :ActivePowerMax))
        df = get(tables, key, nothing)
        for i in 1:_nrows(df)
            largest = max(largest, abs(_num(df, col, i, 0.0)))
        end
    end
    return largest > 20.0 ? 1.0 : base_mva
end

"""
    lascopf_data_from_tables(tables; settings = Dict(), n_contingencies = 2,
                             gamma_rnd = 2, gamma_rsd = 1, base_mva = 100.0) -> LASCOPFData

`tables` is the `system_data` Dict built in `run_case` (keys "nodes", "branches",
"thermal_generators", "renewable_generators", "hydro_generators", "loads"), with the
SAHAR column names.  Power columns are per unit on `base_mva` or MW (setting
`PowerUnits`, detected when `auto`); RampUp is in the same unit per minute.  Thermal
costs follow the Sienna FuelCurve the data loaders build (and `sienna_cost_coefficients`
reads): `FuelCost·(CostCurve_a·P² + CostCurve_b·P + CostCurve_c) + VOM_Cost·P + FixedCost`
(\$/h, P in MW; FuelCost 1 and VOM/fixed 0 when absent).  Renewable and hydro units cost
`VariableCost·P` (+ `FixedCost` for hydro).  DC lines and storage are not part of the DC-LASCOPF formulation and are
skipped (reported in the returned name tag).

Contingencies: AC lines flagged `ContingencyMarked = 1` (all AC lines if the column is
absent), in file order, keeping the first `n_contingencies` that do not island the
network.  The realised dispatch before τ (`p_prev`) is the economic dispatch of the
forthcoming interval.
"""
function lascopf_data_from_tables(tables::AbstractDict; settings::AbstractDict = Dict{String, Any}(),
                                  n_contingencies::Int = 2, gamma_rnd::Int = 2, gamma_rsd::Int = 1,
                                  base_mva::Float64 = 100.0, name::String = string(get(tables, "name", "case")))
    st = apmp_settings(settings)
    T = gamma_rnd + gamma_rsd + 1
    nodes = get(tables, "nodes", nothing)
    _nrows(nodes) > 0 || throw(ArgumentError("APMP: no bus table"))
    bus_ids = [Int(_num(nodes, :BusNumber, i, Float64(i))) for i in 1:_nrows(nodes)]
    bidx = Dict(b => i for (i, b) in enumerate(bus_ids))
    ref = 1
    pscale = _power_scale(tables, st.power_units, base_mva)
    @info "APMP: table power columns read in $(pscale == 1.0 ? "MW" : "per unit on $(base_mva) MVA") (PowerUnits = $(st.power_units))"
    if _hascol(nodes, :BusType)
        k = findfirst(i -> uppercase(_str(nodes, :BusType, i, "")) in ("REF", "SLACK", "3"), 1:_nrows(nodes))
        k === nothing || (ref = k)
    end

    br = get(tables, "branches", nothing)
    lf, lt, lx, lr, ln, lcont = Int[], Int[], Float64[], Float64[], String[], Bool[]
    skipped_dc = 0
    for i in 1:_nrows(br)
        typ = uppercase(_str(br, :LineType, i, "AC"))
        x = _num(br, :Reactance, i, NaN)
        if occursin("DC", typ) || !(x > 0)
            skipped_dc += 1
            continue
        end
        f, t = Int(_num(br, :fromNode, i, NaN)), Int(_num(br, :toNode, i, NaN))
        (haskey(bidx, f) && haskey(bidx, t)) || throw(ArgumentError("APMP: line $(i) ends on an unknown bus"))
        push!(lf, bidx[f]); push!(lt, bidx[t]); push!(lx, x)
        rate = _num(br, :RateLimit, i, 0.0) * pscale
        push!(lr, rate > 0 ? rate : 1e4)
        push!(ln, _str(br, :LineName, i, "L$(i)"))
        push!(lcont, !_hascol(br, :ContingencyMarked) || _num(br, :ContingencyMarked, i, 1.0) != 0)
    end

    G_bus, G_name, G_kind, c2, c1, c0, pmin, pmaxv, ramp = Int[], String[], Symbol[], Float64[], Float64[],
                                                           Float64[], Float64[], Float64[], Float64[]
    costscale = st.cost_units == :pu ? 1.0 / base_mva : 1.0
    function addgen!(bus, nm, kind, a2, a1, a0, lo, hi, r)
        haskey(bidx, bus) || throw(ArgumentError("APMP: unit $nm sits on unknown bus $bus"))
        push!(G_bus, bidx[bus]); push!(G_name, nm); push!(G_kind, kind)
        push!(c2, a2 * costscale^2); push!(c1, a1 * costscale); push!(c0, a0)
        push!(pmin, lo); push!(pmaxv, hi); push!(ramp, r)
    end
    dt = st.thermal.dt
    th = get(tables, "thermal_generators", nothing)
    for i in 1:_nrows(th)
        _available(th, i) || continue
        hi = _num(th, :ActivePowerMax, i, 0.0) * pscale
        lo = _num(th, :ActivePowerMin, i, 0.0) * pscale
        r = _num(th, :RampUp, i, NaN)
        # CostCurve_a/b/c = quadratic/linear/constant, the argument order of IS.QuadraticCurve
        # (data_reader.jl, convert_to_sahar.jl, data_reader_generic.jl); × FuelCost as in
        # the FuelCurve, plus VOM and the fixed cost
        fuel = _num(th, :FuelCost, i, 1.0)
        addgen!(Int(_num(th, :BusNumber, i, NaN)), _str(th, :GeneratorName, i, "T$(i)"), :thermal,
                fuel * _num(th, :CostCurve_a, i, 0.0), fuel * _num(th, :CostCurve_b, i, 0.0) + _num(th, :VOM_Cost, i, 0.0),
                fuel * _num(th, :CostCurve_c, i, 0.0) + _num(th, :FixedCost, i, 0.0),
                lo, hi, isnan(r) || r <= 0 ? max(hi, 1.0) : r * pscale * dt)
    end
    rn = get(tables, "renewable_generators", nothing)
    for i in 1:_nrows(rn)
        _available(rn, i) || continue
        pm = uppercase(_str(rn, :PrimeMover, i, "WT"))
        hi = _num(rn, :Rating, i, 0.0) * pscale
        addgen!(Int(_num(rn, :BusNumber, i, NaN)), _str(rn, :GeneratorName, i, "R$(i)"),
                pm in ("PV", "RTPV", "CSP") ? :solar : :wind, 0.0, _num(rn, :VariableCost, i, 0.0), 0.0,
                0.0, hi, max(hi, 1.0))
    end
    hy = get(tables, "hydro_generators", nothing)
    for i in 1:_nrows(hy)
        _available(hy, i) || continue
        hi = _num(hy, :ActivePowerMax, i, 0.0) * pscale
        r = _num(hy, :RampUp, i, NaN)
        hf = _num(hy, :FuelCost, i, 0.0)                 # as the loader: FuelCurve only with a fuel price
        addgen!(Int(_num(hy, :BusNumber, i, NaN)), _str(hy, :GeneratorName, i, "H$(i)"), :hydro,
                0.0, _num(hy, :VariableCost, i, 0.0) * (hf > 0 ? hf : 1.0), _num(hy, :FixedCost, i, 0.0), _num(hy, :ActivePowerMin, i, 0.0) * pscale,
                hi, isnan(r) || r <= 0 ? max(hi, 1.0) : r * pscale * dt)
    end
    isempty(G_bus) && throw(ArgumentError("APMP: no generators"))

    ld = get(tables, "loads", nothing)
    base_load = zeros(length(bus_ids))
    for i in 1:_nrows(ld)
        _available(ld, i) || continue
        b = Int(_num(ld, :BusNumber, i, NaN))
        haskey(bidx, b) || throw(ArgumentError("APMP: load $(i) sits on unknown bus $b"))
        base_load[bidx[b]] += abs(_num(ld, :ActivePower, i, 0.0)) * pscale
    end
    load = base_load * permutedims(_load_profile(st, T))
    scen = _scenario_set(st, T)
    d = LASCOPFData(name = name, base_mva = base_mva, bus_ids = bus_ids, ref_bus = ref,
                    line_from = lf, line_to = lt, line_x = lx, rate_long = lr,
                    rate_short = lr .* max(st.short_factor, 1.0), line_names = ln,
                    gen_bus = G_bus, gen_names = G_name, gen_kind = G_kind, c2 = c2, c1 = c1, c0 = c0,
                    pmin = pmin, pmax = repeat(pmaxv, 1, T), ramp = ramp, p_prev = copy(pmin),
                    load = load, contingencies = Int[], prob_cont = [1.0],
                    gamma_rnd = gamma_rnd, gamma_rsd = gamma_rsd, scenarios = scen, cvar = st.cvar,
                    thermal = st.thermal, here_and_now = st.here_and_now)
    return _finish_data!(d, lcont, st.cont_prob, n_contingencies; screen = st.screen)
end

# Contingencies (flagged lines that keep the network connected, first n in file order),
# their probabilities, and the realised dispatch before τ.  With `screen`, a candidate is
# kept only if, together with the ones already kept, it passes `_screen_feasible`.
function _finish_data!(d::LASCOPFData, flagged::AbstractVector{Bool}, cont_prob::Float64, n_contingencies::Int;
                       screen::Bool = true)
    d.p_prev = economic_dispatch(d, 1)
    cands = [l for l in eachindex(flagged) if flagged[l] && is_connected(d, [l])]
    n = max(n_contingencies, 0)
    cont, skipped = Int[], Int[]
    net = NetworkCache(d)
    for l in cands
        length(cont) == n && break
        if !screen || _screen_feasible(d, net, vcat(cont, l))
            push!(cont, l)
        else
            push!(skipped, l)
        end
    end
    isempty(skipped) || @info "APMP: skipped contingency lines that cannot be secured (N-1 at τ or N-1-1 at the end of a train)" lines = d.line_names[skipped]
    length(cont) * cont_prob < 1.0 ||
        throw(ArgumentError("APMP: ContingencyProbability × number of contingencies must be < 1"))
    d.contingencies = cont
    d.prob_cont = vcat(1.0 - length(cont) * cont_prob, fill(cont_prob, length(cont)))
    return validate(d)
end

# One dispatch for interval t, optionally within ramp of p_prev, that keeps the flows of
# every (outage, limit) pair within the limit.  Islanding topologies are skipped.
function _dispatch_feasible(d::LASCOPFData, net::NetworkCache, t::Int, checks; ramp::Bool,
                            optimizer = default_optimizer())
    G = n_gen(d)
    m = Model(optimizer); set_silent(m)
    lo = [ramp ? max(d.pmin[g], d.p_prev[g] - d.ramp[g]) : d.pmin[g] for g in 1:G]
    hi = [ramp ? min(pmax_at(d, g, t, 1), d.p_prev[g] + d.ramp[g]) : pmax_at(d, g, t, 1) for g in 1:G]
    all(lo .<= hi) || return false
    P = @variable(m, [g = 1:G], lower_bound = lo[g], upper_bound = hi[g])
    l = load_at(d, t, 1)
    @constraint(m, sum(P) == sum(l))
    for (outage, lim) in checks
        is_connected(d, outage) || continue
        F = gen_ptdf(net, d, outage) * P .- ptdf(net, d, outage) * l
        for k in 1:n_line(d)
            k in outage && continue
            @constraint(m, -lim[k] <= F[k] <= lim[k])
        end
    end
    @objective(m, Min, sum(d.c1[g] * P[g] for g in 1:G))
    return _optimize_robust!(m)
end

# Necessary conditions for the contingency set `cont`: the forthcoming interval (base
# within L⁽⁰⁾, every single outage within L⁽ᶜ⁾, ramp from p_prev) and the last interval of
# every train (that train's outage within L⁽⁰⁾, each further outage within L⁽ᶜ⁾).  Ramping
# between look-ahead intervals and the temperature limits are not checked.
function _screen_feasible(d::LASCOPFData, net::NetworkCache, cont::Vector{Int})
    _dispatch_feasible(d, net, 1, vcat([(Int[], d.rate_long)], [([c], d.rate_short) for c in cont]); ramp = true) ||
        return false
    T = n_intervals(d)
    for c in vcat(0, cont)
        base = c == 0 ? Int[] : [c]
        checks = vcat([(base, d.rate_long)], [(sort(vcat(base, c2)), d.rate_short) for c2 in cont if c2 != c])
        _dispatch_feasible(d, net, T, checks; ramp = false) || return false
    end
    return true
end

_scenario_set(st, T::Int) = WeatherScenarioSet(st.prob; n_intervals = T, names = st.names,
    load_scale = length(st.load_scale) == length(st.prob) ? st.load_scale : fill(1.0, length(st.prob)),
    vre_scale = length(st.vre_scale) == length(st.prob) ? st.vre_scale : fill(1.0, length(st.prob)),
    lookahead_only = st.here_and_now)

_load_profile(st, T::Int) = isempty(st.load_profile) ? ones(T) :
                            [st.load_profile[min(t, length(st.load_profile))] for t in 1:T]

"""
    lascopf_data_from_powermodels(pm; settings = Dict(), n_contingencies = 2,
                                  gamma_rnd = 2, gamma_rsd = 1, name = "case") -> LASCOPFData

`pm` is a PowerModels network dictionary, e.g. `PowerModels.parse_file("case.m")` or a
PSS/E `.raw` file (per-unit, as parse_file returns it).  In service buses, branches,
generators and loads are used; DC lines are skipped.  Polynomial costs (model 2) are
converted back to MW units; piecewise-linear costs (model 1) become their average
slope.  Ramp rates come from `ramp_10` (per 10 min), else unlimited.  All in-service
branches are contingency candidates.
"""
function lascopf_data_from_powermodels(pm::AbstractDict; settings::AbstractDict = Dict{String, Any}(),
                                       n_contingencies::Int = 2, gamma_rnd::Int = 2, gamma_rsd::Int = 1,
                                       name::String = string(get(pm, "name", "case")))
    st = apmp_settings(settings)
    T = gamma_rnd + gamma_rsd + 1
    base = Float64(get(pm, "baseMVA", 100.0))
    pu = Bool(get(pm, "per_unit", true))
    sc = pu ? base : 1.0                         # MW per stored unit
    buses = sort([b for b in values(pm["bus"]) if get(b, "bus_type", 1) != 4], by = b -> b["bus_i"])
    isempty(buses) && throw(ArgumentError("APMP: no in-service buses"))
    bus_ids = [Int(b["bus_i"]) for b in buses]
    bidx = Dict(b => i for (i, b) in enumerate(bus_ids))
    rk = findfirst(b -> get(b, "bus_type", 1) == 3, buses)
    ref = rk === nothing ? 1 : rk

    lf, lt, lx, lr, ln = Int[], Int[], Float64[], Float64[], String[]
    for key in sort(collect(keys(pm["branch"])), by = k -> parse(Int, k))
        br = pm["branch"][key]
        get(br, "br_status", 1) == 0 && continue
        f, t = Int(br["f_bus"]), Int(br["t_bus"])
        (haskey(bidx, f) && haskey(bidx, t)) || continue
        x = abs(Float64(br["br_x"]))
        x > 0 || continue
        push!(lf, bidx[f]); push!(lt, bidx[t]); push!(lx, x)
        r = Float64(get(br, "rate_a", 0.0)) * sc
        push!(lr, r > 0 ? r : 1e4)
        push!(ln, string(get(br, "name", "L$(key)")))
    end

    gb, gn, c2, c1, c0, pmin, pmaxv, ramp = Int[], String[], Float64[], Float64[], Float64[], Float64[], Float64[], Float64[]
    dt = st.thermal.dt
    for key in sort(collect(keys(pm["gen"])), by = k -> parse(Int, k))
        g = pm["gen"][key]
        get(g, "gen_status", 1) == 0 && continue
        b = Int(g["gen_bus"])
        haskey(bidx, b) || continue
        cost = Float64.(get(g, "cost", Float64[]))
        a2, a1, a0 = 0.0, 0.0, 0.0
        if get(g, "model", 2) == 2
            n = length(cost)
            n ≥ 1 && (a0 = cost[end])
            n ≥ 2 && (a1 = cost[end - 1] / sc)
            n ≥ 3 && (a2 = cost[end - 2] / sc^2)
        elseif length(cost) ≥ 4                  # model 1: points p1, c1, p2, c2, …
            a1 = (cost[end] - cost[2]) / max((cost[end - 1] - cost[1]) * sc, eps())
            a0 = cost[2] - a1 * cost[1] * sc
        end
        hi = Float64(g["pmax"]) * sc
        r10 = Float64(get(g, "ramp_10", 0.0)) * sc
        push!(gb, bidx[b]); push!(gn, "G$(key)@$(b)"); push!(c2, max(a2, 0.0)); push!(c1, a1); push!(c0, a0)
        push!(pmin, max(Float64(g["pmin"]) * sc, 0.0)); push!(pmaxv, hi)
        push!(ramp, r10 > 0 ? r10 * dt / 10.0 : max(hi, 1.0))
    end
    isempty(gb) && throw(ArgumentError("APMP: no in-service generators"))
    base_load = zeros(length(bus_ids))
    for l in values(get(pm, "load", Dict()))
        get(l, "status", 1) == 0 && continue
        b = Int(l["load_bus"])
        haskey(bidx, b) && (base_load[bidx[b]] += Float64(l["pd"]) * sc)
    end
    d = LASCOPFData(name = name, base_mva = base, bus_ids = bus_ids, ref_bus = ref,
                    line_from = lf, line_to = lt, line_x = lx, rate_long = lr,
                    rate_short = lr .* max(st.short_factor, 1.0), line_names = ln,
                    gen_bus = gb, gen_names = gn, gen_kind = fill(:thermal, length(gb)),
                    c2 = c2, c1 = c1, c0 = c0, pmin = pmin, pmax = repeat(pmaxv, 1, T), ramp = ramp,
                    p_prev = copy(pmin), load = base_load * permutedims(_load_profile(st, T)),
                    gamma_rnd = gamma_rnd, gamma_rsd = gamma_rsd, scenarios = _scenario_set(st, T),
                    cvar = st.cvar, thermal = st.thermal, here_and_now = st.here_and_now)
    return _finish_data!(d, fill(true, length(lf)), st.cont_prob, n_contingencies; screen = st.screen)
end

"""
    apmp_results_dict(res; case_name = res.data.name) -> Dict{String, Any}

The result in the format `execute_simulation` returns (status, iterations,
objective_value, generator_dispatch, line_flows, solve_time, convergence_history),
plus an `"apmp"` entry with the risk measures, the forthcoming dispatch per weather
scenario, the dispatch of every coarse grain, and the worst line temperatures.
"""
function apmp_results_dict(res::APMPResult; case_name::AbstractString = res.data.name)
    d = res.data
    net = NetworkCache(d)
    gnames = isempty(d.gen_names) ? ["G$(g)" for g in 1:n_gen(d)] : d.gen_names
    lnames = isempty(d.line_names) ? ["L$(l)" for l in 1:n_line(d)] : d.line_names
    snames = d.scenarios.names
    tidy(x) = abs(x) < 1e-6 ? 0.0 : x                  # solver bound tolerance, e.g. −1e-8 MW
    P1 = tidy.(res.dispatch[1][:, 1])
    F1 = tidy.(line_flows(net, d, Int[], P1, load_at(d, 1, 1)))
    temps = res.temperatures
    worst = [all(isnan, temps[l, :, :]) ? NaN : maximum(filter(!isnan, vec(temps[l, :, :]))) for l in 1:n_line(d)]
    detail = Dict{String, Any}(
        "algorithm" => "APMP (three-level APP/APP/ADMM-PMP)",
        "converged" => res.converged,
        "max_consensus_residual_MW" => res.max_residual,
        "risk" => Dict{String, Any}(
            "beta_cvar" => d.cvar.beta, "alpha_cvar" => d.cvar.alpha, "psi_mode" => string(d.cvar.psi_mode),
            "expected_cost" => res.expected_cost, "VaR" => res.var, "CVaR" => res.cvar,
            "risk_objective_7a" => res.risk_objective, "decomposed_objective" => res.decomposed_objective,
            "psi" => res.psi, "tail_weights" => Dict(snames[s] => res.tail_weights[s] for s in eachindex(snames)),
            "scenario_cost" => Dict(snames[s] => res.total_cost[s] for s in eachindex(snames)),
            "scenario_probability" => Dict(snames[s] => d.scenarios.prob[s] for s in eachindex(snames))),
        "forthcoming_dispatch_by_scenario" => Dict(snames[s] => Dict(gnames[g] => tidy(res.dispatch[1][g, s]) for g in 1:n_gen(d))
                                                   for s in eachindex(snames)),
        "grain_dispatch" => Dict(grain_label(g) => Dict(gnames[i] => tidy(res.dispatch[g.id][i, 1]) for i in 1:n_gen(d))
                                 for g in res.grains),
        "contingencies" => [lnames[l] for l in d.contingencies],
        "dropped_contingencies" => [lnames[l] for l in res.dropped_contingencies],
        "max_line_temperature_C" => Dict(lnames[l] => worst[l] for l in 1:n_line(d) if !isnan(worst[l])),
        "temperature_limit_C" => d.thermal.psi_max)
    return Dict{String, Any}(
        "case_name" => String(case_name),
        "status" => res.converged ? "FEASIBLE" : "MAX_ITERATIONS_REACHED",
        "iterations" => res.iterations,
        "solve_time" => res.solve_time,
        "objective_value" => res.risk_objective,
        "final_residual" => res.max_residual,
        "convergence_history" => [Dict("iteration" => h.iter, "primal_residual" => h.residual,
                                       "step" => h.step, "objective" => h.objective) for h in res.history],
        "generator_dispatch" => Dict(gnames[g] => P1[g] for g in 1:n_gen(d)),
        "line_flows" => Dict(lnames[l] => F1[l] for l in 1:n_line(d)),
        "apmp" => detail)
end

"""
    run_apmp_case(source; settings = Dict(), n_contingencies = 2, gamma_rnd = 2,
                  gamma_rsd = 1, case_name = "case", verbose = true, kwargs...)
        -> (Dict, APMPResult)

The generic runner's entry point.  `source` is either the `system_data` Dict of
DataFrames built in `run_case` or a PowerModels network dictionary (it has a `"bus"`
key).  Solver options come from `settings` (LASCOPF_settings.yml, see `apmp_settings`);
keyword arguments override fields of `APMPConfig` (e.g. `max_iter = 500`).
"""
function run_apmp_case(source::AbstractDict; settings::AbstractDict = Dict{String, Any}(),
                       n_contingencies::Int = 2, gamma_rnd::Int = 2, gamma_rsd::Int = 1,
                       case_name::AbstractString = "case", verbose::Bool = true, kwargs...)
    d = haskey(source, "bus") ?
        lascopf_data_from_powermodels(source; settings, n_contingencies, gamma_rnd, gamma_rsd, name = String(case_name)) :
        lascopf_data_from_tables(source; settings, n_contingencies, gamma_rnd, gamma_rsd, name = String(case_name))
    st = apmp_settings(settings)
    cfg = st.config
    cfg.verbose = verbose
    for (k, v) in kwargs
        setfield!(cfg, k, convert(fieldtype(APMPConfig, k), v))
    end
    # a distributed run needs workers (local ones here; PowerLASCOPF.run_apmp_system also
    # starts them through Slurm)
    cfg.parallel == :distributed && nprocs() - 1 < st.profile.workers && apmp_setup_workers(st.profile.workers)
    if verbose
        @printf("  APMP data: %d buses, %d lines, %d units, %d contingencies, %d weather scenario(s), Γ_RND=%d, Γ_RSD=%d\n",
                n_bus(d), n_line(d), n_gen(d), n_cont(d), n_scenarios(d), d.gamma_rnd, d.gamma_rsd)
        @printf("  risk: β_CVaR=%.3g, α_CVaR=%.3g, Ψ mode %s; here-and-now forthcoming dispatch: %s\n",
                d.cvar.beta, d.cvar.alpha, d.cvar.psi_mode, d.here_and_now)
    end
    res = run_apmp(d; config = cfg)
    return apmp_results_dict(res; case_name), res
end

"""
    economic_dispatch(d, t; scenario = 1) -> MW per unit

Base-case DC OPF (flows ≤ L⁽⁰⁾, no ramping) for interval `t`; used as the realised
dispatch before the forthcoming interval.
"""
function economic_dispatch(d::LASCOPFData, t::Int; scenario::Int = 1, optimizer = default_optimizer())
    net = NetworkCache(d)
    G = n_gen(d)
    m = Model(optimizer); set_silent(m)
    P = @variable(m, [g = 1:G], lower_bound = d.pmin[g], upper_bound = pmax_at(d, g, t, scenario))
    l = load_at(d, t, scenario)
    @constraint(m, sum(P) == sum(l))
    F = gen_ptdf(net, d, Int[]) * P .- ptdf(net, d, Int[]) * l
    @constraint(m, [k = 1:n_line(d)], -d.rate_long[k] <= F[k] <= d.rate_long[k])
    @objective(m, Min, sum(d.c2[g] * P[g]^2 + d.c1[g] * P[g] for g in 1:G))
    _optimize_robust!(m) ||
        throw(ArgumentError("APMP: the base-case DC OPF of interval $t is infeasible (check ratings, limits and load)"))
    return value.(P)
end

# ─────────────────────────────────────────────────────────────────────────────
# The manuscript's 5-bus example (Fig. 2 and Table I)
# ─────────────────────────────────────────────────────────────────────────────

"""
    paper_five_bus(; gamma_rnd = 2, gamma_rsd = 0, rate_long = [110, 110, 100, 100, 100, 100, 100],
                   short_factor = 1.25,
                   ramp = 30.0, p_prev = [135.0, 25.0], scenarios = nothing,
                   cvar = CVaRSettings(), cont_prob = 0.01, thermal = ThermalParams())

Network, costs and limits of Fig. 2 and the three-interval loads of Table I.  The
manuscript gives no line ratings, ramp rates or previous dispatch, so those are
arguments (defaults as listed).  With Γ_RND = 2 and Γ_RSD = 0 the horizon is exactly
the three intervals of Table I; longer horizons repeat the last column.
"""
function paper_five_bus(; gamma_rnd::Int = 2, gamma_rsd::Int = 0,
                        rate_long = [110.0, 110.0, 100.0, 100.0, 100.0, 100.0, 100.0], short_factor = 1.25,
                        ramp = 30.0, p_prev = [135.0, 25.0], scenarios = nothing,
                        cvar::CVaRSettings = CVaRSettings(), cont_prob::Float64 = 0.01,
                        thermal::ThermalParams = ThermalParams(), contingencies = 1:7,
                        here_and_now::Bool = true)
    T = gamma_rnd + gamma_rsd + 1
    table1 = [0.0 0.0 0.0; 20 30 20; 45 40 43; 40 40 45; 60 65 65]
    load = hcat([table1[:, min(t, 3)] for t in 1:T]...)
    from = [1, 1, 2, 2, 2, 3, 4]
    to   = [2, 3, 3, 4, 5, 4, 5]
    x    = [0.06, 0.24, 0.18, 0.18, 0.12, 0.03, 0.24]
    rl = rate_long isa Real ? fill(Float64(rate_long), 7) : Float64.(rate_long)
    cont = collect(contingencies)
    scen = scenarios === nothing ? single_weather_scenario(T) : scenarios
    d = LASCOPFData(name = "paper_5bus", bus_ids = collect(1:5), ref_bus = 1,
                    line_from = from, line_to = to, line_x = x, rate_long = rl, rate_short = rl .* short_factor,
                    line_names = ["$(f)-$(t)" for (f, t) in zip(from, to)],
                    gen_bus = [1, 2], gen_names = ["G1", "G2"], gen_kind = [:thermal, :thermal],
                    c2 = [0.043, 0.25], c1 = [20.0, 20.0], c0 = [0.0, 0.0], pmin = [0.0, 0.0],
                    pmax = repeat([332.4, 140.0], 1, T), ramp = ramp isa Real ? fill(Float64(ramp), 2) : Float64.(ramp),
                    p_prev = Float64.(p_prev), load = load, contingencies = cont,
                    prob_cont = vcat(1.0 - cont_prob * length(cont), fill(cont_prob, length(cont))),
                    gamma_rnd = gamma_rnd, gamma_rsd = gamma_rsd, scenarios = scen, cvar = cvar, thermal = thermal,
                    here_and_now = here_and_now)
    return validate(d)
end
