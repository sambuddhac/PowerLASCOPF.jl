# APMP.jl — Auxiliary Proximal Message Passing for the risk-averse,
# line-temperature-constrained LASCOPF (manuscript Sections III–VI, eqs. 6–13)
#
#   Level 1  APP across coarse grains (dispatch intervals × contingency trains)
#            apmp_coordinator.jl: run_apmp, _port_terms, multiplier updates
#   Level 2  APP across the base/contingency sub-problems of a security-constrained grain
#            apmp_coordinator.jl: solve_grain!
#   Level 3  ADMM proximal message passing across generators, lines, loads and nets
#            apmp_pmp.jl: pmp_solve!  (APMPConfig(inner_solver = :pmp))
#
#   Risk     weather scenarios and CVaR, cvar_risk.jl
#   Check    the whole problem as one model, apmp_centralized.jl
#
# Self-contained (JuMP + Ipopt + LinearAlgebra) so it can be loaded on its own, e.g. in
# tests or on Distributed workers, and is also included as PowerLASCOPF.APMP.

module APMP

using JuMP
using Ipopt
using LinearAlgebra
using Printf

# The line-temperature formulation (eq. 9a) is shared with LineSolverBase
include(joinpath(@__DIR__, "..", "..", "solvers", "line_solvers", "line_temperature.jl"))
include("cvar_risk.jl")
include("apmp_data.jl")
include("apmp_grains.jl")
include("apmp_pmp.jl")
include("apmp_coordinator.jl")
include("apmp_distributed.jl")
include("apmp_centralized.jl")
include("apmp_adapters.jl")

export WeatherScenarioSet, single_weather_scenario, CVaRSettings
export expected_cost, value_at_risk, conditional_value_at_risk, risk_adjusted_cost
export cvar_tail_weights, risk_weights, split_psi, add_cvar_objective!, project_tail_weights, tail_weight_step
export ThermalParams, LASCOPFData, validate, compute_ptdf, is_connected, temperature_coefficients
export line_temperature_path, initial_line_temperatures, thermal_kappa
export thermal_coefficients, temperature_rhs, line_temperature_values, add_line_temperature_constraints!,
       thermal_line_prox!
export Grain, SubProblem, build_grains, build_pairs, grain_label
export APMPConfig, APMPResult, run_apmp, solve_centralized, decomposed_risk_objective
export apmp_setup_workers, apmp_levels!, apmp_execution_profile, on_cluster
export forthcoming_dispatch, evaluate_temperatures
export PMPNetwork, PMPState, GenDevice, pmp_solve!
export lascopf_data_from_tables, lascopf_data_from_powermodels, apmp_settings, economic_dispatch, paper_five_bus
export run_apmp_case, apmp_results_dict

end # module APMP
