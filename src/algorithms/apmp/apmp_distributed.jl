# apmp_distributed.jl — Level 1 on Distributed worker processes, and the execution profile
#
# The grains of one Level-1 iteration are independent (Jacobi APP), so every worker
# keeps the GrainStates of the grains it owns — their JuMP / PMP models, warm starts and
# Level-2 multipliers — for the whole run, and an iteration exchanges only the coupling
# data:
#
#   master → worker   per grain: Level-1 port terms, Ψ_k, CVaR multipliers μ, γ_inner
#   worker → master   per grain: ports (dispatch / flow values), scenario costs, Level-2 stats
#
# Workers load this module on their own (`include` of APMP.jl into their Main), and the
# messages hold Base types only.  The master may therefore run APMP inside PowerLASCOPF
# while the workers never load PowerLASCOPF, PowerSystems or PowerSimulations (and the
# legacy `_broadcast_solver_stack!` path is not involved).

using Distributed

const _APMP_FILE = joinpath(@__DIR__, "APMP.jl")

# ─────────────────────────────────────────────────────────────────────────────
# Worker processes
# ─────────────────────────────────────────────────────────────────────────────

_project_flag() = (p = Base.active_project(); p === nothing ? `` : `--project=$(dirname(p))`)

"""
    apmp_setup_workers(n = 0; manager = nothing, exeflags = --project=<active project>) -> Vector{Int}

Make sure there are `n` worker processes and load APMP on each of them.

* `manager === nothing`: adds local workers (`addprocs`) until there are `n`.
* `manager` = a cluster manager, e.g. `ClusterManagers.SlurmManager(ntasks)` inside a
  Slurm allocation: `addprocs(manager)` (always adds).

Workers that already have `Main.APMP` (or did `using PowerLASCOPF`) are left as they
are.  Returns the worker ids (empty if there are none).
"""
function apmp_setup_workers(n::Integer = 0; manager = nothing, exeflags = _project_flag())
    if manager !== nothing
        addprocs(manager; exeflags = exeflags)
    elseif n > nprocs() - 1
        addprocs(n - (nprocs() - 1); exeflags = exeflags)
    end
    ws = nprocs() == 1 ? Int[] : workers()
    _load_apmp!(ws)
    return ws
end

function _load_apmp!(ws)
    @sync for w in ws
        @async if !remotecall_fetch(isdefined, w, Main, :APMP)
            remotecall_eval(Main, w, :(include($_APMP_FILE)))
        end
    end
    return ws
end

# ─────────────────────────────────────────────────────────────────────────────
# Base-type encoding of the APMP structs (LASCOPFData and its parts, APMPConfig)
# ─────────────────────────────────────────────────────────────────────────────

_is_apmp_struct(x) = isstructtype(typeof(x)) && parentmodule(typeof(x)) === @__MODULE__

_plain(x) = _is_apmp_struct(x) ?
    (:__apmp_struct, nameof(typeof(x)), Any[_plain(getfield(x, i)) for i in 1:fieldcount(typeof(x))]) : x

_unplain(x) = (x isa Tuple && length(x) == 3 && x[1] === :__apmp_struct) ?
    getfield(@__MODULE__, x[2])(map(_unplain, x[3])...) : x

# The optimizer factory stays on the master: workers use default_optimizer().
function _plain_config(cfg::APMPConfig)
    c = deepcopy(cfg)
    c.optimizer = nothing
    c.verbose = false
    c.parallel = :serial
    c.threaded = false
    return _plain(c)
end

# ─────────────────────────────────────────────────────────────────────────────
# Worker side (runs in the worker's Main.APMP)
# ─────────────────────────────────────────────────────────────────────────────

const _WORKER_RUNS = Dict{Int, Any}()

function _worker_build!(run::Int, data_plain, cfg_plain, psi0::Vector{Float64}, kappa::Vector{Float64},
                        ks::Vector{Int}, P_init::Vector{Matrix{Float64}}, n_grains::Int, labels::Vector{String})
    d = _unplain(data_plain)
    cfg = _unplain(cfg_plain)
    cfg.optimizer = default_optimizer()
    net = NetworkCache(d)
    grains = build_grains(d)
    length(grains) == n_grains && all(grain_label(grains[k]) == labels[j] for (j, k) in enumerate(ks)) ||
        error("APMP worker $(myid()): the grains built here differ from the master's")
    states = Dict{Int, GrainState}()
    for (j, k) in enumerate(ks)
        states[k] = _build_state(d, net, grains[k], cfg, psi0, kappa, P_init[j])
    end
    _WORKER_RUNS[run] = (d = d, cfg = cfg, states = states)
    return length(ks)
end

function _worker_solve!(run::Int, jobs::Vector)
    ctx = _WORKER_RUNS[run]
    out = Vector{Any}(undef, length(jobs))
    for (i, (k, terms_plain, psi_k, mu, γ)) in enumerate(jobs)
        st = ctx.states[k]
        st.psi_k = psi_k
        st.mu .= mu
        terms = Dict{Tuple, PortTerms}(key => PortTerms(c, b, l) for (key, (c, b, l)) in terms_plain)
        solve_grain!(st, terms, ctx.d, ctx.cfg, γ)
        out[i] = (k, st.ports, st.cost_sc, st.inner_iters, st.inner_residual,
                  count(m -> m isa PMPSubModel && m.direct !== nothing, st.models))
    end
    return out
end

_worker_release!(run::Int) = (delete!(_WORKER_RUNS, run); nothing)

# ─────────────────────────────────────────────────────────────────────────────
# Master side
# ─────────────────────────────────────────────────────────────────────────────

mutable struct DistributedGrains
    run::Int
    assignment::Dict{Int, Vector{Int}}       # worker id → grains it owns
    fallbacks::Vector{Int}                   # PMP sub-problems now solved directly, per grain
end

const _RUN_COUNTER = Ref(0)

"""
    DistributedGrains(d, grains, cfg, psi0, kappa, P_init)

Builds the grain states on the workers.  Grains go to workers by the
longest-processing-time rule, with the number of sub-problems as the work estimate.
"""
function DistributedGrains(d::LASCOPFData, grains::Vector{Grain}, cfg::APMPConfig,
                           psi0::Vector{Float64}, kappa::Vector{Float64}, P_init::Vector{Matrix{Float64}})
    nprocs() > 1 || throw(ArgumentError("APMP: parallel = :distributed needs worker processes; " *
                                        "call APMP.apmp_setup_workers(n) (or addprocs) first"))
    ws = _load_apmp!(workers())
    load = Dict(w => 0 for w in ws)
    assignment = Dict(w => Int[] for w in ws)
    for k in sortperm([length(g.subs) for g in grains]; rev = true)
        w = ws[argmin([load[w] for w in ws])]
        push!(assignment[w], k)
        load[w] += length(grains[k].subs)
    end
    run = (_RUN_COUNTER[] += 1)
    dp, cp = _plain(d), _plain_config(cfg)
    @sync for (w, ks) in assignment
        isempty(ks) && continue
        labels = [grain_label(grains[k]) for k in ks]
        @async remotecall_eval(Main, w, :(APMP._worker_build!($run, $(QuoteNode(dp)), $(QuoteNode(cp)),
                                                                $psi0, $kappa, $ks, $(QuoteNode(P_init[ks])),
                                                                $(length(grains)), $labels)))
    end
    return DistributedGrains(run, assignment, zeros(Int, length(grains)))
end

"""Solve every grain once on its worker and copy the replies into the master's `states`."""
function solve_grains_distributed!(pool::DistributedGrains, states::Vector{GrainState},
                                   terms::Vector{Dict{Tuple, PortTerms}}, γ_inner::Vector{Float64})
    replies = Dict{Int, Any}()
    @sync for (w, ks) in pool.assignment
        isempty(ks) && continue
        jobs = Any[(k, Dict{Tuple, Any}(key => (t.center, t.beta, t.lin) for (key, t) in terms[k]),
                    states[k].psi_k, copy(states[k].mu), γ_inner[k]) for k in ks]
        @async replies[w] = remotecall_eval(Main, w, :(APMP._worker_solve!($(pool.run), $(QuoteNode(jobs)))))
    end
    for (_, outs) in replies, (k, ports, cost, it, res, fb) in outs
        st = states[k]
        st.ports, st.cost_sc, st.inner_iters, st.inner_residual = ports, cost, it, res
        pool.fallbacks[k] = fb
    end
    return states
end

function release!(pool::DistributedGrains)
    @sync for w in keys(pool.assignment)
        w in workers() && @async remotecall_eval(Main, w, :(APMP._worker_release!($(pool.run))))
    end
    return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Execution profile: laptop or cluster
# ─────────────────────────────────────────────────────────────────────────────

"""Whether this Julia session runs under a batch scheduler or already has worker processes."""
on_cluster() = haskey(ENV, "SLURM_JOB_ID") || haskey(ENV, "PBS_JOBID") || nprocs() > 1

"""
    apmp_levels!(cfg, levels) -> cfg

The decomposition depth:

| levels | Level 1 (grains) | Level 2 (base / N-1 copies) | Level 3 (devices) | config |
|---|---|---|---|---|
| 1 | APP | one model per grain | Ipopt | `level2 = :joint`, `inner_solver = :direct` |
| 2 | APP | APP | Ipopt per copy | `level2 = :app`, `inner_solver = :direct` |
| 3 | APP | APP | ADMM-PMP | `level2 = :app`, `inner_solver = :pmp` |
"""
function apmp_levels!(cfg::APMPConfig, levels::Integer)
    levels in (1, 2, 3) || throw(ArgumentError("APMP: APMPLevels must be 1, 2 or 3 (got $levels)"))
    cfg.level2 = levels == 1 ? :joint : :app
    cfg.inner_solver = levels == 3 ? :pmp : :direct
    return cfg
end

"""
    apmp_execution_profile(settings) -> NamedTuple (levels, parallel, workers, cluster)

Reads `APMPLevels` (auto, 1, 2, 3), `APMPParallel` (auto, serial, threads, distributed)
and `APMPWorkers` (0 = automatic).  `auto` gives

* on a cluster (Slurm/PBS job, or worker processes already added): 3 levels, Level 1
  distributed over the workers (`SLURM_NTASKS − 1` of them when none exist yet);
* on a laptop: 2 levels (APP over grains and over N-1 copies, Ipopt for each copy),
  grains solved one after another (or on threads when Julia runs with `-t N`).

An explicit `APMPLevel2` / `APMPInnerSolver` overrides `APMPLevels: auto`.
"""
function apmp_execution_profile(settings::AbstractDict)
    cluster = on_cluster()
    lv = lowercase(strip(string(_setting(settings, "APMPLevels", "auto"))))
    levels = lv == "auto" ? (cluster ? 3 : 2) : parse(Int, lv)
    pv = _as_symbol(_setting(settings, "APMPParallel", "auto"))
    pv in (:auto, :serial, :threads, :distributed) ||
        throw(ArgumentError("APMP: APMPParallel must be auto, serial, threads or distributed (got $pv)"))
    parallel = pv != :auto ? pv : cluster ? :distributed : Threads.nthreads() > 1 ? :threads : :serial
    nw = Int(_setting(settings, "APMPWorkers", 0))
    if nw <= 0 && parallel == :distributed
        nw = nprocs() > 1 ? nprocs() - 1 :
             haskey(ENV, "SLURM_NTASKS") ? max(parse(Int, ENV["SLURM_NTASKS"]) - 1, 1) :
             max(min(Sys.CPU_THREADS ÷ 2, 8), 1)
    end
    return (levels = levels, parallel = parallel, workers = nw, cluster = cluster,
            explicit_levels = lv != "auto")
end
