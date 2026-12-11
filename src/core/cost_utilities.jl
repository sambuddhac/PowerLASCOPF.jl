"""
Common utility functions for extended cost models.
"""

"""
    update_regularization_parameters_generic!(cost, new_params::Dict, ::Type{T}) where {T<:GenIntervals}

Generic function to update regularization parameters for any extended cost model.
"""
function update_regularization_parameters_generic!(cost, new_params::Dict, ::Type{T}) where {T<:GenIntervals}
    if !isa(cost.regularization_term, Float64)
        # Update interval parameters
        for (key, value) in new_params
            if hasfield(T, Symbol(key))
                setfield!(cost.regularization_term, Symbol(key), value)
            end
        end
    end
end

"""
    create_regularization_interval(interval_type::Type{T}, params::Dict) where {T<:GenIntervals}

Factory function to create regularization intervals of different types.
"""
function create_regularization_interval(interval_type::Type{T}, params::Dict) where {T<:GenIntervals}
    if interval_type == GenFirstBaseInterval
        return GenFirstBaseInterval(; params...)
    elseif interval_type == GenFirstBaseIntervalDZ
        return GenFirstBaseIntervalDZ(; params...)
    elseif interval_type == GenFirstContInterval
        return GenFirstContInterval(; params...)
    elseif interval_type == GenFirstContIntervalDZ
        return GenFirstContIntervalDZ(; params...)
    elseif interval_type == GenLastBaseInterval
        return GenLastBaseInterval(; params...)
    elseif interval_type == GenLastContInterval
        return GenLastContInterval(; params...)
    elseif interval_type == GenInterRNDInterval
        return GenInterRNDInterval(; params...)
    elseif interval_type == GenInterRSDInterval
        return GenInterRSDInterval(; params...)
    else
        error("Unknown interval type: $interval_type")
    end
end

"""
    switch_regularization_type!(cost, new_interval_type::Type{T}, params::Dict) where {T<:GenIntervals}

Switch the regularization interval type for an extended cost model.
"""
function switch_regularization_type!(cost, new_interval_type::Type{T}, params::Dict) where {T<:GenIntervals}
    new_interval = create_regularization_interval(new_interval_type, params)
    cost.regularization_term = new_interval
end

"""
    get_regularization_parameters(cost)

Extract current regularization parameters from an extended cost model.
"""
function get_regularization_parameters(cost)
    if isa(cost.regularization_term, Float64)
        return Dict("simple_regularization" => cost.regularization_term)
    else
        params = Dict()
        for field in fieldnames(typeof(cost.regularization_term))
            params[string(field)] = getfield(cost.regularization_term, field)
        end
        return params
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Quadratic coefficients of a Sienna operating cost
# ─────────────────────────────────────────────────────────────────────────────

# (c2, c1, c0) of a value curve y(P) = c2·P² + c1·P + c0.  Piecewise curves are fitted by
# least squares through their points (incremental / average-rate curves are first
# converted to input-output form).
_curve_coefficients(vc::IS.QuadraticCurve) =
    (IS.get_quadratic_term(vc), IS.get_proportional_term(vc), IS.get_constant_term(vc))
_curve_coefficients(vc::IS.LinearCurve) = (0.0, IS.get_proportional_term(vc), IS.get_constant_term(vc))
function _curve_coefficients(vc::IS.PiecewisePointCurve)
    pts = IS.get_points(vc)
    x = [Float64(p.x) for p in pts]
    y = [Float64(p.y) for p in pts]
    if length(x) < 3                       # a straight line
        slope = (y[end] - y[1]) / max(x[end] - x[1], eps())
        return (0.0, slope, y[1] - slope * x[1])
    end
    c = hcat(x .^ 2, x, ones(length(x))) \ y
    return (max(c[1], 0.0), c[2], c[3])
end
_curve_coefficients(vc::IS.ValueCurve) = _curve_coefficients(IS.InputOutputCurve(vc))

# MW per unit of the curve's power axis
function _curve_power_unit(curve, system_base::Float64, device_base::Float64)
    u = IS.get_power_units(curve)
    u == IS.UnitSystem.NATURAL_UNITS && return 1.0
    u == IS.UnitSystem.SYSTEM_BASE && return system_base
    return device_base
end

"""
    sienna_cost_coefficients(cost; system_base = 100.0, device_base = 100.0,
                             include_fixed = true) -> (c2, c1, c0)

Production cost of a Sienna operating cost as c2·P² + c1·P + c0 (\$/h, P in MW):

* `CostCurve`: the value curve (\$/h) plus the VOM term;
* `FuelCurve`: fuel_cost × the fuel curve, plus the VOM term (a fuel-cost time series
  is not resolved here and counts as 1, with a warning);
* `ThermalGenerationCost` / `HydroGenerationCost`: the variable cost, plus `fixed` in c0
  when `include_fixed`; `RenewableGenerationCost`: the variable cost (the curtailment
  cost is not part of the dispatch cost);
* `ExtendedThermalGenerationCost`, `ExtendedRenewableGenerationCost`,
  `ExtendedHydroGenerationCost`: their Sienna cost core (the regularization term is
  the solver's, not a production cost).

Curves in `SYSTEM_BASE` or `DEVICE_BASE` units are rescaled to MW with `system_base`
or `device_base`.  Used by the legacy GenSolver objective
(`build_thermal_cost_expression`) and by the APMP system bridge, so both read the
same numbers.
"""
function sienna_cost_coefficients(curve::Union{IS.CostCurve, IS.FuelCurve}; system_base::Float64 = 100.0,
                                  device_base::Float64 = 100.0, include_fixed::Bool = true)
    a2, a1, a0 = _curve_coefficients(IS.get_value_curve(curve))
    scale = 1.0
    if curve isa IS.FuelCurve
        fc = IS.get_fuel_cost(curve)
        if fc isa Real
            scale = Float64(fc)
        else
            @warn "sienna_cost_coefficients: fuel cost is a time series; using a fuel price of 1" maxlog = 1
        end
    end
    vom = IS.get_vom_cost(curve)
    v1, v0 = vom === nothing ? (0.0, 0.0) : (IS.get_proportional_term(vom), IS.get_constant_term(vom))
    mw = _curve_power_unit(curve, system_base, device_base)
    return (scale * a2 / mw^2, (scale * a1 + v1) / mw, scale * a0 + v0)
end

function sienna_cost_coefficients(cost::Union{PSY.ThermalGenerationCost, PSY.HydroGenerationCost};
                                  include_fixed::Bool = true, kwargs...)
    c2, c1, c0 = sienna_cost_coefficients(PSY.get_variable(cost); kwargs...)
    fixed = include_fixed ? Float64(PSY.get_fixed(cost)) : 0.0
    return (c2, c1, c0 + fixed)
end

sienna_cost_coefficients(cost::PSY.RenewableGenerationCost; include_fixed::Bool = true, kwargs...) =
    sienna_cost_coefficients(PSY.get_variable(cost); kwargs...)

# Extended*Cost (defined after this file): use their Sienna cost core
function sienna_cost_coefficients(cost; kwargs...)
    for core in (:thermal_cost_core, :hydro_cost_core, :renewable_cost_core)
        hasproperty(cost, core) && return sienna_cost_coefficients(getproperty(cost, core); kwargs...)
    end
    throw(ArgumentError("sienna_cost_coefficients: unsupported cost type $(typeof(cost))"))
end
