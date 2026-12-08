#!/usr/bin/env julia
const DRIVER_STARTED_NS = time_ns()
using GalileoMSC, Gen, JSON
using PhyBullet: pb, BulletState
using Base.ScopedValues: with
using Dates, Distributed, LinearAlgebra, Random

# Submit with sbatch scripts/run_model_inference_cluster.sh from the repo root.
# Each batch saves settings.json, <condition>/scene.json and <condition>/<model>/run_NNN.json.
# Edit the comparison here. SCENES is a comma-separated list of material pairs.
const SETTINGS = (
    scenes = strip.(split(get(ENV, "SCENES", "metal_to_wood"), ',')),
    models = (:pf, :msc, :drift),
    runs = parse(Int, get(ENV, "RUNS", "30")),
    particles = parse(Int, get(ENV, "PARTICLES", "30")),
    moves = 1, seed = 11,
    # Set PRIOR_CENTER to override the material-based density peak for every selected condition.
    prior = (low=parse(Float64, get(ENV, "PRIOR_LOW", "0.015625")),
             high=parse(Float64, get(ENV, "PRIOR_HIGH", "64")),
             center=haskey(ENV, "PRIOR_CENTER") ? parse(Float64, ENV["PRIOR_CENTER"]) : nothing,
             log_std=parse(Float64, get(ENV, "PRIOR_LOG_STD", "0.15"))),
    # All four widths are in natural-log mass units. Each can be overridden at submission.
    mass_kernel = "lognormal",
    initial_mh_log_std = parse(Float64, get(ENV, "INITIAL_MH_LOG_STD", "0.12")),
    drift_step_log_std = parse(Float64, get(ENV, "DRIFT_STEP_LOG_STD", "0.05")),
    drift_mh_log_std = parse(Float64, get(ENV, "DRIFT_MH_LOG_STD", "0.03")),
    msc_params = MSCParams(collision_mass_log_std=parse(Float64, get(ENV, "MSC_COLLISION_LOG_STD", "0.12"))),
)
const ROOT = dirname(@__DIR__)
const STIMULI_DIR = joinpath(ROOT, "stimuli", "generated")
const RESULTS_DIR = joinpath(ROOT, "results", "model_inference")

include("model_inference_diagnostics.jl")

mass_widths(cfg) = (; cfg.initial_mh_log_std, cfg.drift_step_log_std, cfg.drift_mh_log_std,
                    cfg.msc_params.collision_mass_log_std)

function condition_prior(cfg, spec)
    p = cfg.prior
    center = something(get(p, :center, nothing), spec.appearance_mass_ratio)
    GalileoMSC._check_log_symmetric_peak_params(p.low, p.high, center, p.log_std)
    return (; p.low, p.high, center, p.log_std)
end

function load_condition(spec, video; stimuli_dir=STIMULI_DIR)
    data = JSON.parsefile(joinpath(stimuli_dir, "trajectories", spec.condition_id * ".json"))
    frames = data["frames"]
    contact = data["collision"]["first_contact_time_seconds"]
    @assert data["stimulus"] == JSON.parse(JSON.json(spec)) "Trajectory/config mismatch"
    @assert video["first_contact_time_seconds"] == contact && video["fps"] == spec.video_fps
    @assert video["trajectory_frame_count"] == length(frames)
    @assert all(f["frame"] == i-1 && f["time_seconds"] ≈ (i-1)/spec.video_fps for (i, f) in enumerate(frames))
    positions = [[Float64.(frame["objects"][key]["position"]) for key in ("ramp_object", "table_object")]
                 for frame in frames]
    # The last stationary frame is the initial prior. The next frame is observation 1.
    onset = findfirst(1:length(frames)-1) do i
        any(norm(positions[i+1][j] - positions[i][j]) > 1e-9 for j in 1:2)
    end
    isnothing(onset) && error("No motion in $(spec.condition_id)")
    probes = [let p = video["probes"][key], frame = frames[p["trajectory_frame"] + 1]
        (; label, frame=frame["frame"], nominal_ms=p["offset_ms"],
           time_ms=1000 * (frame["time_seconds"] - contact))
    end for (key, label) in (("baseline", "Baseline"), ("preCollision", "Pre"),
                             ("collision", "During"), ("postCollision", "Post"))]
    metadata = (; condition=spec.condition_id, spec, contact_seconds=contact, probes,
                frames=[f["frame"] for f in frames[onset:end]],
                time_ms=[1000 * (f["time_seconds"] - contact) for f in frames[onset:end]])
    return (; metadata, initial=frames[onset]["objects"], obs=make_observations(positions[onset+1:end]))
end

function initial_state(scene, data)
    spec = data.metadata.spec
    @assert scene.sim.step_dur == 1/spec.video_fps && scene.sim.pb_timestep == 1/spec.physics_hz
    pb.setRealTimeSimulation(0; physicsClientId=scene.client)
    pb.setTimeStep(1/spec.physics_hz; physicsClientId=scene.client)
    pb.setPhysicsEngineParameter(; numSubSteps=0, numSolverIterations=50,
        deterministicOverlappingPairs=1, physicsClientId=scene.client)
    first(data.metadata.frames) == 0 && return scene.init_state
    for (body, key) in ((scene.obj_1, "ramp_object"), (scene.obj_2, "table_object"))
        s = data.initial[key]
        pb.resetBasePositionAndOrientation(body, s["position"], s["quaternion_xyzw"]; physicsClientId=scene.client)
        pb.resetBaseVelocity(body; linearVelocity=s["linear_velocity"], angularVelocity=s["angular_velocity"],
                             physicsClientId=scene.client)
    end
    return BulletState(scene.sim, scene.init_state.elements)
end

function run_subject(data, model, run, cfg; diagnostics_path=nothing)
    spec = data.metadata.spec
    # Pair the seeds across conditions as in the reference notebook.
    seed = cfg.seed + 10_000 * (msc=1, pf=2, drift=3)[model] + run
    id = (; condition=spec.condition_id, model, run, seed, cfg.mass_kernel, mass_widths(cfg)...)
    prior = condition_prior(cfg, spec)
    frames, resampling = NamedTuple[], NamedTuple[]
    function record_resampling!(t, before, parents)
        _, logw = Gen.normalize_weights(before)
        push!(resampling, (; t, log_weight_before=before, ess_before=Gen.effective_sample_size(logw),
                            resampled=!isnothing(parents), parents))
    end
    scene = nothing
    try
        # Bullet needs a dynamic body. The model replaces its ramp mass with each particle's prior draw.
        scene = create_ramp_simulation(; stimulus_scene_kwargs(spec)..., mass_ratio=spec.appearance_mass_ratio)
        template = initial_state(scene, data)
        filter = timing_spec(model; drift_std=cfg.drift_step_log_std,
                             proposal_drift_std=cfg.drift_mh_log_std, cfg.msc_params)
        args = filter.gm_args_builder(length(data.obs), scene.sim, template)
        engine = pb.getPhysicsEngineParameters(; physicsClientId=scene.client)
        Random.seed!(seed)
        elapsed_s = @elapsed with(GalileoMSC.MASS_PRIOR => prior,
                                  GalileoMSC.INITIAL_MH_LOG_STD => cfg.initial_mh_log_std) do
            GalileoMSC.run_filter_pass(filter, args, data.obs; cfg.particles,
                rejuv_moves=cfg.moves, ess_threshold=cfg.particles/2, measure=false, record_resampling!,
                record! = (state, t, accepted) -> push!(frames, posterior_frame(state, t, accepted)))
        end
        if !isnothing(diagnostics_path)
            save_json(diagnostics_path, (; id..., status="complete", engine, frames, resampling))
        end
        return (; id..., elapsed_s, accepted=sum(f.accepted for f in frames),
                proposals=length(data.obs)*cfg.particles*cfg.moves, judgment_log2=[f.judgment_log2 for f in frames])
    catch err
        if !isnothing(diagnostics_path)
            save_json(diagnostics_path, (; id..., status="failed", error=sprint(showerror, err, catch_backtrace()),
                                         frames, resampling))
        end
        rethrow()
    finally
        isnothing(scene) || pb.disconnect(; physicsClientId=scene.client)
    end
end

# Rename after closing so Pluto can read completed runs while a batch is running.
function save_json(path, value)
    open(io -> JSON.print(io, value), path * ".tmp", "w")
    mv(path * ".tmp", path)
end

function main(cfg=SETTINGS; output_root=RESULTS_DIR, started_ns=time_ns())
    cfg.runs > 0 && cfg.particles > 0 && cfg.moves >= 0 || error("Invalid run, particle or move count")
    cfg.mass_kernel == "lognormal" || error("This runner uses the lognormal mass kernel")
    all(s -> isfinite(s) && s > 0, mass_widths(cfg)) || error("Log-mass widths must be finite and positive")
    conditions = [pair * "_" * suffix for pair in cfg.scenes for suffix in ("congruent", "violation")]
    stamp = Dates.format(now(), "yyyymmdd_HHMMSS")
    batch = mkdir(joinpath(mkpath(output_root), stamp * "_" * get(ENV, "SLURM_JOB_ID", string(getpid()))))
    save_json(joinpath(batch, "settings.json"), cfg)
    replay = save_replay(batch, conditions)
    stimuli = joinpath(replay, "stimuli")
    specs = load_stimuli(joinpath(stimuli, "config", "stimuli.toml"))
    generated = joinpath(stimuli, "generated")
    videos = JSON.parsefile(joinpath(generated, "videos", "video_manifest.json"))["conditions"]
    scenes = map(conditions) do id
        load_condition(only(s for s in specs if s.condition_id == id),
                       only(v for v in videos if v["condition_id"] == id); stimuli_dir=generated)
    end
    for (id, data) in zip(conditions, scenes)
        for model in cfg.models
            mkpath(joinpath(batch, id, string(model)))
        end
        spec = data.metadata.spec
        save_json(joinpath(batch, id, "scene.json"), (; data.metadata..., prior=condition_prior(cfg, spec),
            template_ramp_mass=spec.appearance_mass_ratio, table_mass=1.0, ess_threshold=cfg.particles/2,
            observation_std_m=GalileoMSC.POSITION_OBSERVATION_STD,
            cfg.mass_kernel, mass_widths(cfg)...))
    end
    println("Saving $(cfg.runs) runs per model and condition to $batch")
    # Dispatch the replay-heavy models first. Each worker owns its Bullet client.
    jobs = [(i, model, run) for model in cfg.models for i in eachindex(scenes) for run in 1:cfg.runs]
    pmap(jobs) do (i, model, run)
        prefix = joinpath(batch, conditions[i], string(model), "run_" * lpad(run, 3, '0'))
        result = run_subject(scenes[i], model, run, cfg; diagnostics_path=prefix * ".diagnostics.json")
        save_json(prefix * ".json", result)
        println("$(conditions[i])/$model/$run finished in $(round(result.elapsed_s; digits=1)) s")
    end
    elapsed_s = (time_ns() - started_ns) / 1e9
    save_json(joinpath(batch, "timing.json"), (; elapsed_s))
    println("Batch completed in $(round(elapsed_s; digits=1)) s")
    return batch
end

if myid() == 1 && abspath(PROGRAM_FILE) == @__FILE__
    if nprocs() > 1
        @everywhere workers() include($(@__FILE__))
    end
    main(isempty(ARGS) ? SETTINGS : read_settings(only(ARGS)); started_ns=DRIVER_STARTED_NS)
end
