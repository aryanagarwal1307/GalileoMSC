################################################################################
# Observation model
################################################################################

const POSITION_OBSERVATION_STD = 0.30

@gen function observe(state::RigidBodyState)
    position ~ broadcasted_normal(state.position, POSITION_OBSERVATION_STD)
    return position
end

################################################################################
# Latent update helpers
################################################################################

# Standard deviations of natural-log mass increments. The Gen choice itself is a mass.
const DEFAULT_MASS_LOG_STD = (initial_mh=3.0, drift_step=0.04, drift_mh=0.04, collision=3.0)
const INITIAL_MH_LOG_STD = Base.ScopedValues.ScopedValue(DEFAULT_MASS_LOG_STD.initial_mh)
@dist mass_step(previous_mass, log_std) = exp(normal(log(previous_mass), log_std))

function update_latents(ls::RigidBodyLatents, mass::Float64)
    RigidBodyLatents(setproperties(ls.data; mass=mass))
end

function object_mass(ls::RigidBodyLatents)
    return Float64(ls.data.mass)
end

function is_static_object(ls::RigidBodyLatents)
    return object_mass(ls) == 0.0
end

function is_dynamic_object(ls::RigidBodyLatents)
    return object_mass(ls) > 0.0
end

dynamic_object_indices(latents::AbstractVector) =
    [i for i in eachindex(latents) if latents[i] isa RigidBodyLatents && is_dynamic_object(latents[i])]

dynamic_object_indices(state::BulletState) = dynamic_object_indices(state.latents)

static_object_indices(latents::AbstractVector) =
    [i for i in eachindex(latents) if latents[i] isa RigidBodyLatents && is_static_object(latents[i])]

static_object_indices(state::BulletState) = static_object_indices(state.latents)

function tracked_mass_object(latents::AbstractVector, object_id::Int=1)
    object_id in eachindex(latents) || error("Tracked mass object index $object_id is out of bounds.")
    latents[object_id] isa RigidBodyLatents || error("Tracked mass object $object_id is not a rigid body.")
    is_dynamic_object(latents[object_id]) || error("Tracked mass object $object_id must have positive mass.")
    return object_id
end

tracked_mass_object(state::BulletState, object_id::Int=1) = tracked_mass_object(state.latents, object_id)

################################################################################
# Initial prior
################################################################################

# Defaults for callers that do not supply a scene-specific appearance prior.
const MASS_PRIOR_LOW = 0.015625
const MASS_PRIOR_CENTER = 8.0
const MASS_PRIOR_HIGH = 64.0
const MASS_PRIOR_LOG_STD = 0.15
const MASS_PRIOR = Base.ScopedValues.ScopedValue((
    low=MASS_PRIOR_LOW, high=MASS_PRIOR_HIGH, center=MASS_PRIOR_CENTER, log_std=MASS_PRIOR_LOG_STD))

@gen function sample_object(ls::RigidBodyLatents)
    p = MASS_PRIOR[]
    mass ~ log_symmetric_peak(p.low, p.high, p.center, p.log_std)
    return update_latents(ls, mass)
end

@gen function prior(old_latents::Vector{BulletElemLatents})
    target_object = tracked_mass_object(old_latents)
    new_latents = Vector{BulletElemLatents}(undef, length(old_latents))

    for i in eachindex(old_latents) #TODO: this would need to change to sample more than one object
        if i == target_object
            new_latents[i] = {:obj => i} ~ sample_object(old_latents[i])
        else
            new_latents[i] = old_latents[i]
        end
    end

    return new_latents
end

################################################################################
# Truncated normal #TODO: at some point move this to distributions
################################################################################

"""
A truncated normal distribution for random-walk proposals.
"""
struct TruncNorm <: Gen.Distribution{Float64} end

const trunc_norm = TruncNorm()

function Gen.random(::TruncNorm, mu::U, noise::T, low::T, high::T) where {U<:Real,T<:Real}
    d = Distributions.Truncated(Distributions.Normal(mu, noise), low, high)
    return Distributions.rand(d)
end

function Gen.logpdf(::TruncNorm, x::Float64, mu::U, noise::T, low::T, high::T) where {U<:Real,T<:Real}
    d = Distributions.Truncated(Distributions.Normal(mu, noise), low, high)
    return Distributions.logpdf(d, x)
end

################################################################################
# Observation construction
################################################################################

function make_observations(observed_positions; chain_addr::Symbol=:states, object_indices=nothing)
    T = length(observed_positions)
    obs = Vector{Gen.ChoiceMap}(undef, T)

    for t in 1:T
        cm = Gen.choicemap()
        positions_t = observed_positions[t]
        indices = object_indices === nothing ? eachindex(positions_t) : object_indices
        for (j, object_id) in enumerate(indices)
            cm[chain_addr => t => :positions => object_id => :position] = positions_t[j]
        end
        obs[t] = cm
    end

    return obs
end

function template_mass_ratio(template::BulletState)
    return object_mass(template.latents[tracked_mass_object(template)])
end

function mass_constraint(mass::Real; object_id::Int=1)
    isfinite(mass) || error("mass ratio must be finite")
    mass > 0 || error("mass ratio must be positive")
    constraints = Gen.choicemap()
    constraints[:latents => :obj => object_id => :mass] = Float64(mass)
    return constraints
end

mass_constraint(mass::Real, template::BulletState) = mass_constraint(mass; object_id=tracked_mass_object(template))

function observations_from_trace(tr::Gen.Trace; chain_addr::Symbol=:states, object_indices=nothing)
    choices = get_choices(tr)
    T = get_args(tr)[1]
    states = get_retval(tr)
    index_state = hasproperty(states[1], :objects) ? states[1].objects : states[1]
    indices = object_indices === nothing ? dynamic_object_indices(index_state) : object_indices
    out = Vector{Any}(undef, T)

    for t in 1:T
        out[t] = [choices[chain_addr => t => :positions => object_id => :position] for object_id in indices]
    end

    return out
end

"""
    true_positions_from_trace(tr; object_indices=nothing)

Extract noise-free object positions from the simulator states returned by a
trace. This is distinct from `observations_from_trace`, which extracts the
noisy position choices sampled by `observe`.
"""
function true_positions_from_trace(tr::Gen.Trace; object_indices=nothing)
    states = get_retval(tr)
    isempty(states) && return Any[]

    first_objects = hasproperty(states[1], :objects) ? states[1].objects : states[1]
    indices = object_indices === nothing ? dynamic_object_indices(first_objects) : object_indices
    out = Vector{Any}(undef, length(states))

    for t in eachindex(states)
        objects = hasproperty(states[t], :objects) ? states[t].objects : states[t]
        out[t] = [copy(objects.kinematics[object_id].position) for object_id in indices]
    end

    return out
end

################################################################################
# Shared summaries
################################################################################

function detect_collision_time(positions; threshold=0.25)
    T = length(positions)
    for t in 1:T
        p1 = positions[t][1]
        p2 = positions[t][2]
        d = norm(p1 .- p2)
        if d < threshold
            return t
        end
    end
    return nothing
end
