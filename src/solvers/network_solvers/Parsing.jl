function _as_dict(x)
    if x isa AbstractDict
        return Dict{String, Any}((string(k) => _as_dict(v) for (k, v) in pairs(x)))
    elseif x isa AbstractVector
        return Any[_as_dict(v) for v in x]
    else
        return x
    end
end

_numvec(x) = Float64[Float64(v) for v in x]
_intvec(x) = Int[round(Int, v) for v in x]
_strvec(x) = String[string(v) for v in x]

function parse_scenario(path::AbstractString)
    raw = _as_dict(JSON3.read(read(path, String)))
    net = raw["network"]
    ts = raw["time_series_input"]
    rel = raw["reliability"]
    base_mva = Float64(net["general"]["base_norm_mva"])
    vio = get(net, "violation_costs", Dict{String, Any}())