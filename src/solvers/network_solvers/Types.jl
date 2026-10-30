Base.@kwdef mutable struct DeviceData
    uid::String
    bus::String
    device_type::String
    startup_cost::Float64
    startup_states::Vector{Vector{Float64}}
    shutdown_cost::Float64
    startups_ub::Vector{Vector{Float64}}
    energy_req_ub::Vector{Vector{Float64}}
    energy_req_lb::Vector{Vector{Float64}}
    on_cost::Float64
    in_service_time_lb::Float64
    down_time_lb::Float64
    p_ramp_up_ub::Float64
    p_ramp_down_ub::Float64
    p_startup_ramp_ub::Float64
    p_shutdown_ramp_ub::Float64
    q_linear_cap::Int
    q_bound_cap::Int
    p_reg_res_up_ub::Float64
    p_reg_res_down_ub::Float64
    p_syn_res_ub::Float64
    p_nsyn_res_ub::Float64
    p_ramp_res_up_online_ub::Float64
    p_ramp_res_down_online_ub::Float64
    p_ramp_res_up_offline_ub::Float64
    p_ramp_res_down_offline_ub::Float64
    initial_on::Int
    initial_p::Float64
    initial_q::Float64
    accu_down_time::Float64
    accu_up_time::Float64
    q0::Union{Nothing, Float64}= nothing
    beta::Union{Nothing, Float64}= nothing
    q0_ub::Union{Nothing, Float64}= nothing
    q0_lb::Union{Nothing, Float64}= nothing
    beta_ub::Union{Nothing, Float64}= nothing
    beta_lb::Union{Nothing, Float64}= nothing
    on_status_ub::Vector{Int}= Int[]
    on_status_lb::Vector{Int}= Int[]
    p_ub::Vector{Float64}= Float64[]
    p_lb::Vector{Float64}= Float64[]
    q_ub::Vector{Float64}= Float64[]
    q_lb::Vector{Float64}= Float64[]
    cost::Vector{Vector{Vector{Float64}}}= Vector{Vector{Vector{Float64}}}()
    p_reg_res_up_cost::Vector{Float64}= Float64[]
    p_reg_res_down_cost::Vector{Float64}= Float64[]
    p_syn_res_cost::Vector{Float64}= Float64[]
    p_nsyn_res_cost::Vector{Float64}= Float64[]
    p_ramp_res_up_online_cost::Vector{Float64}= Float64[]
    p_ramp_res_down_online_cost::Vector{Float64}= Float64[]
    p_ramp_res_up_offline_cost::Vector{Float64}= Float64[]
    p_ramp_res_down_offline_cost::Vector{Float64}= Float64[]
    q_res_up_cost::Vector{Float64}= Float64[]
    q_res_down_cost::Vector{Float64}= Float64[]
end

Base.@kwdef mutable struct BranchData
    uid::String
    fr_bus::String
    to_bus::String
    r::Float64
    x::Float64
    b::Float64
    mva_ub_nom::Float64
    mva_ub_em::Float64
    connection_cost::Float64
    disconnection_cost::Float64
    initial_on::Int
    additional_shunt::Int
    g_fr::Float64=0.0
    b_fr::Float64=0.0
    g_to::Float64=0.0
    b_to::Float64=0.0
    is_transformer::Bool=false
    tm_lb::Union{Nothing, Float64}= nothing
    tm_ub::Union{Nothing, Float64}= nothing
    ta_lb::Union{Nothing, Float64}= nothing
    ta_ub::Union{Nothing, Float64}= nothing
    initial_tm::Union{Nothing, Float64}= nothing
    initial_ta::Union{Nothing, Float64}= nothing
end

Base.@kwdef mutable struct ShuntData
    uid::String
    bus::String
    gs::Float64
    bs::Float64
    step_lb::Int
    step_ub::Int
    initial_step::Int
end

Base.@kwdef mutable struct DCLineData
    uid::String
    fr_bus::String
    to_bus::String
    pdc_ub::Float64
    qdc_fr_lb::Float64
    qdc_fr_ub::Float64
    qdc_to_lb::Float64
    qdc_to_ub::Float64
    initial_pdc_fr::Float64
    initial_qdc_fr::Float64
    initial_qdc_to::Float64
end

Base.@kwdef mutable struct ReserveZoneData
    iud::String
    REG_UP::Union{Nothing, Float64}= nothing
    REG_DOWN::Union{Nothing, Float64}= nothing
    SYN::Union{Nothing, Float64}= nothing
    NSYN::Union{Nothing, Float64}= nothing
    REG_UP_vio_cost::Union{Nothing, Float64}= nothing
    REG_DOWN_vio_cost::Union{Nothing, Float64}= nothing
    SYN_vio_cost::Union{Nothing, Float64}= nothing
    NSYN_vio_cost::Union{Nothing, Float64}= nothing
    RAMPING_RESERVE_UP_vio_cost::Union{Nothing, Float64}= nothing
    RAMPING_RESERVE_DOWN_vio_cost::Union{Nothing, Float64}= nothing
    RAMPING_RESERVE_UP::Union{Nothing, Vector{Float64}}= nothing
    RAMPING_RESERVE_DOWN::Union{Nothing, Vector{Float64}}= nothing
    REACT_UP_vio_cost::Union{Nothing, Float64}= nothing
    REACT_DOWN_vio_cost::Union{Nothing, Float64}= nothing
    REACT_UP::Union{Nothing, Vector{Float64}}= nothing
    REACT_DOWN::Union{Nothing, Vector{Float64}}= nothing
end

Base.@kwdef mutable struct ContingencyData
    uid::String
    components::Vector{String}
end

Base.@kwdef mutable struct BusData
    uid::String
    base_nom_volt::Float64
    v_m_ub::Float64
    v_m_lb::Float64
    active_reserve_uids::Vector{String}
    reactive_reserve_uids::Vector{String}
    initial_vm::Float64
    initial_va::Float64
end

Base.@kwdef mutable struct ParsedScenario
    base_mva::Float64
    p_bus_vio_cost::Float64
    q_bus_vio_cost::Float64
    s_vio_cost::Float64
    e_vio_cost::Float64
    time_periods::Int
    interval_duration::Vector{Float64}
    buses::Dict{String, BusData}
    devices::Dict{String, DeviceData}
    shunts::Dict{String, ShuntData}
    ac_lines::Dict{String, BranchData}
    dc_lines::Dict{String, DCLineData}
    transformers::Dict{String, BranchData}
    active_reserves::Dict{String, ReserveZoneData}
    reactive_reserves::Dict{String, ReserveZoneData}
    contingencies::Dict{String, ContingencyData}
end

Basel.@kwdef mutable struct DerivedData
    T::Vector{Int}
    T_start::Int
    T_end::Int
    a_start::Dict{Int, Float64}
    a_end::Dict{Int, Float64}
    a_mid::Dict{Int, Float64}
    I::Vector{String}
    J_sh::Vector{String}
    J_dc::Vector{String}
    J_pr::Vector{String}
    J_cs::Vector{String}
    J_prcs::Vector{String}
    J_xf::Vector{String}
    J_acline::Vector{String}
    J_ac::Vector{String}
    J_prcsac::Vector{String}
    J_br::Vector{String}
    Np::Vector{String}
    Nq::Vector{String}
    N_all::Vector{String}
    I_np::Dict{String, Vector{String}}
    I_nq::Dict{String, Vector{String}}
    J_pr_np::Dict{String, Vector{String}}
    J_cs_np::Dict{String, Vector{String}}
    J_prcs_np::Dict{String, Vector{String}}
    J_prcs_nq::Dict{String, Vector{String}}
    K::Vector{String}
    i_of_dev::Dict{String, String}
    fr_of_br::Dict{String, String}
    to_of_br::Dict{String, String}
    F_j::Dict{String, Vector{Int}}
    W_su_max_j::Dict{String, Vector{Int}}
    W_en_max_j::Dict{String, Vector{Int}}
    W_en_min_j::Dict{String, Vector{Int}}
    su_limit_w::Dict{Int, Int}
    emax_w::Dict{Int, Float64}
    emin_w::Dict{Int, Float64}
    M_jt::Dict{Tuuple{String, Int}, Vector{Int}}
    J_pr_i::Dict{String, Vector{String}}
    J_cs_i::Dict{String, Vector{String}}
    J_sh_i::Dict{String, Vector{String}}
    J_fr_i::Dict{String, Vector{String}}
    J_to_i::Dict{String, Vector{String}}
    J_i::Dict{String, Vector{String}}
    I_n::Dict{String, Vector{String}}
    J_pr_n::Dict{String, Vector{String}}
    J_cs_n::Dict{String, Vector{String}}
    J_prcs_n::Dict{String, Vector{String}}
    J_out_k::Dict{String, Vector{String}}
    j_out_K::Dict{String, Union{Nothing, String}}
    J_k::Dict{String, Vector{String}}
    J_ac_k::Dict{String, Vector{String}}
    J_dc_k::Dict{String, Vector{String}}
    T_out_j::Dict{String, Vector{Int}}
    T_mr_j::Dict{String, Vector{Int}}
    T_dn_min_jt::Dict{Tuple{String, Int}, Vector{Int}}
    T_up_min_jt::Dict{Tuple{String, Int}, Vector{Int}}
    p_supc_jtt::Dict{Tuple{String, Int, Int}, Float64}
    p_sdpc_jtt::Dict{Tuple{String, Int, Int}, Float64}
    T_supc_jt::Dict{Tuple{String, Int}, Vector{Int}}
    T_sdpc_jt::Dict{Tuple{String, Int}, Vector{Int}}
    T_sus_jft::Dict{Tuple{String, Int, Int}, Vector{Int}}
    T_sus_jf::Dict{Tuple{String, Int}, Vector{Int}}
    T_su_max_w::Dict{Int, Vector{Int}}
    T_en_max_w::Dict{Int, Vector{Int}}
    T_en_min_w::Dict{Int, Vector{Int}}
    g_sr::Dict{String, Float64}
    b_sr::Dict{String, Float64}
    alpha_i::Dict{String, Float64}
    c_en::Dict{Tuple{String, Int, Int}, Float64}
    pmax_jtm::Dict{Tuple{String, Int, Int}, Float64}
    J_pqe::Vector{String}
    J_pqmax::Vector{String}
    J_pqmin::Vector{String}
    J_vpd::Vector{String}
    J_vwr::Vector{String}
    J_fpd::Vector{String}
    J_fwr::Vector{String}
    base_arcs::Vector{Tuple{String, String, String}}
    ctg_arcs::Vector{Tuple{String, String, String, String}}
    u_sus_index::Vector{Tuple{String, Int, Int}}
    p_jtm_index::Vector{Tuple{String, Int, Int}}
    p_ctg_index::Vector{Tuple{String, Int, String}}
    s_ctg_index::Vector{Tuple{String, Int, String}}
    e_pos_index::Vector{Tuple{String, Int}}
end