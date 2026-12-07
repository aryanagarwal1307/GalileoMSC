### A Pluto.jl notebook ###
# v0.20.28

using Markdown
using InteractiveUtils

# This Pluto notebook uses @bind for interactivity. When running this notebook outside of Pluto, the following 'mock version' of @bind gives bound variables a default value (instead of an error).
macro bind(def, element)
    #! format: off
    return quote
        local iv = try Base.loaded_modules[Base.PkgId(Base.UUID("6e696c72-6542-2067-7265-42206c756150"), "AbstractPlutoDingetjes")].Bonds.initial_value catch; b -> missing; end
        local el = $(esc(element))
        global $(esc(def)) = Core.applicable(Base.get, el) ? Base.get(el) : iv(el)
        el
    end
    #! format: on
end

# ╔═╡ 64fdf80d-f580-44ef-9a74-5424dbf57d48
begin
    import Pkg
    Pkg.activate(joinpath(@__DIR__, ".."))
    using GalileoMSC, Gen, PhyBullet, PhySMC
    using PlutoUI, Plots, JSON, Distributions
    using Random, Statistics, LinearAlgebra, Test
    import Accessors
end

# ╔═╡ fda44ad5-e575-44d0-b105-b432b6ba5be3
module ComparisonModels
    import GalileoMSC
    using GalileoMSC: update_latents, observe, MSCState, MSCParams,
        CapsuleDiff, apply_capsule_diffs, initial_msc_state
    using Gen, PhyBullet, PhySMC
    import Accessors

    """Advance exactly one video-frame interval, preserving particle latents."""
    function step_frame(sim::BulletSim, previous::BulletState)
        PhySMC.sync!(sim, previous)
        for _ in 1:4
            pb.stepSimulation(; physicsClientId=sim.client)
        end
        kinematics = BulletElemState[PhyBullet.get_state(e, sim) for e in previous.elements]
        return BulletState(previous.elements, previous.latents, kinematics)
    end

    @gen function sample_mass(previous, settings)
        mass ~ GalileoMSC.log_symmetric_peak(
            settings.low, settings.high, settings.center, settings.log_std)
        return update_latents(previous, mass)
    end

    @gen function appearance_prior(previous, settings)
        latents = copy(previous)
        # Object 1 is the ramp block. The table block stays at mass 1.
        latents[1] = {:obj => 1} ~ sample_mass(previous[1], settings)
        return latents
    end

    @gen (static) function pf_step(t::Int, previous::BulletState, sim::BulletSim)
        next = step_frame(sim, previous)
        positions ~ Gen.Map(observe)(next.kinematics)
        return next
    end
    const pf_chain = Gen.Unfold(pf_step)

    @gen (static) function pf_model(T::Int, sim::BulletSim, template::BulletState, settings)
        latents ~ appearance_prior(template.latents, settings)
        initial = Accessors.setproperties(template; latents=latents)
        states ~ pf_chain(T, initial, sim)
        return states
    end

    @gen (static) function drift_step(t::Int, previous::BulletState, sim::BulletSim, drift_std::Float64)
        drift ~ GalileoMSC.drift_step(previous, drift_std)
        next = step_frame(sim, drift)
        positions ~ Gen.Map(observe)(next.kinematics)
        return next
    end
    const drift_chain = Gen.Unfold(drift_step)

    @gen (static) function drift_model(T::Int, sim::BulletSim, template::BulletState,
                                      drift_std::Float64, settings)
        latents ~ appearance_prior(template.latents, settings)
        initial = Accessors.setproperties(template; latents=latents)
        states ~ drift_chain(T, initial, sim, drift_std)
        return states
    end

    @gen function msc_step(t::Int, previous::MSCState, sim::BulletSim, params::MSCParams)
        # Same capsule logic as the existing MSC transition; only physics differs.
        capsule_update ~ GalileoMSC.capsule_kernel(t, previous, params)
        objects = previous.objects
        checkpoint_t = previous.last_clause_checkpoint_t
        checkpoint_id = previous.last_clause_checkpoint_msc_id
        if capsule_update.stats.born
            cap = capsule_update.capsules[end]
            branch = GalileoMSC.msc_clause_branch(cap)
            diff = {:msc_switch => cap.id => :clause} ~ GalileoMSC.msc_capsule_clause(
                branch, previous.objects, cap, params)
            objects = apply_capsule_diffs(previous.objects, CapsuleDiff[diff])
            checkpoint_t = t
            checkpoint_id = cap.id
        end
        next = step_frame(sim, objects)
        positions ~ Gen.Map(observe)(next.kinematics)
        return MSCState(next, capsule_update.capsules, capsule_update.stats,
                        checkpoint_t, checkpoint_id)
    end
    const msc_chain = Gen.Unfold(msc_step)

    @gen (static) function msc_model(T::Int, sim::BulletSim, template::BulletState,
                                    params::MSCParams, settings)
        latents ~ appearance_prior(template.latents, settings)
        initial = initial_msc_state(Accessors.setproperties(template; latents=latents), params)
        states ~ msc_chain(T, initial, sim, params)
        return states
    end
end

# ╔═╡ b8b73fc7-0d29-446f-a32e-5e33cda29e70
md"""
# Mass judgments: msc, pf, and drift

**msc** is our custom model; **pf** is the standard particle filter; **drift**
lets mass change at every update. Each independent inference run is one modeled
subject. Its particles describe beliefs within that subject.

This notebook compares the two **metal→wood** scenes from motion onset onward.
The appearance prior peaks at **8:1 in both scenes**. Physical truth is 8:1 for
congruent and 1:8 for incongruent. The clock correction and prior below apply
only to this notebook; no package methods or existing scripts are changed.

1. Optionally run the clock/replay checks below.
2. Tick **Run inference**, choose the number of runs/particles, and press
   **Run comparison**. Start with a small setting to check runtime.
3. Select any subset of models and adjust either plot's y limits afterward.
   These plotting controls reuse the results in memory and do not rerun inference.

Nothing is exported. Closing the notebook's Julia session discards the results.
The PF/MSC rejuvenation moves replay earlier physics, so the default 20 runs
with 30 particles can be slow. A 2-run/3-particle full-scene validation took
about three minutes on this machine; use that setting for an initial preview.
"""

# ╔═╡ a6c3b794-bbb5-4775-bfd9-d03a46db226f
TableOfContents()

# ╔═╡ 6090be67-7826-4389-9c04-ce1e5b4ea429
@bind run_request PlutoUI.confirm(PlutoUI.combine() do Child
    md"""
    ## Inference settings
    Run inference: $(Child("run", CheckBox(default=false)))

    Independent runs per model/scene: $(Child("runs", NumberField(1:100; default=20)))

    Particles per run: $(Child("particles", NumberField(1:200; default=30)))

    Rejuvenation moves per update: $(Child("moves", NumberField(0:10; default=1)))

    Base seed: $(Child("seed", NumberField(0:100000; default=11)))
    """
end; label="Run comparison")

# ╔═╡ b147a429-3dcc-4d80-bb1f-1f0aa760c54e
begin
    # These model settings are explicit so we do not inherit changing script defaults.
    prior_settings = (center=8.0, log_std=0.15, low=1/64, high=64.0)
    model_settings = (drift_std=GalileoMSC.DEFAULT_MASS_LOG_STD.drift_step,
                      proposal_std=GalileoMSC.DEFAULT_MASS_LOG_STD.drift_mh, msc=MSCParams())
    model_keys = (:msc, :pf, :drift)
    repository_root = normpath(joinpath(@__DIR__, ".."))
end

# ╔═╡ 362815cb-ae89-4187-99f8-543ab5348d6a
md"""
## Local models and the corrected clock

The existing transition advances five ticks because of an inclusive stepping
loop. Here, `step_frame` explicitly advances **four ticks at 240 Hz = 1/60 s**.
Update *f* therefore predicts action frame *f*, with no resampling of the video.

The small model definitions below preserve the original drift/capsule update
order and choice addresses, so they can reuse the original MH proposals. The
local module keeps their names separate from the package's models.
"""

# ╔═╡ ad106a12-0d41-4821-a765-3c82ce10fb21
begin
    """Keep the last stationary frame as the initial state, then start updating at motion."""
    function motion_start_index(positions; tolerance=1e-9)
        # Index i is the initial state for the first moving interval i -> i+1.
        for i in 1:length(positions)-1
            any(norm(positions[i+1][j]-positions[i][j]) > tolerance for j in 1:2) && return i
        end
        error("The trajectory contains no object motion.")
    end

    """Load the two saved trajectories and check their frame/manifest agreement."""
    function load_comparison_scenes(root)
        manifest = JSON.parsefile(joinpath(root, "stimuli/generated/videos/video_manifest.json"))
        specs = load_stimuli(joinpath(root, "stimuli/config/stimuli.toml"))
        scenes = NamedTuple[]
        for condition in ("metal_to_wood_congruent", "metal_to_wood_violation")
            path = joinpath(root, "stimuli/generated/trajectories", condition * ".json")
            data = JSON.parsefile(path)
            spec = only(filter(s -> s.condition_id == condition, specs))
            video = only(filter(v -> v["condition_id"] == condition, manifest["conditions"]))
            frames = data["frames"]
            @assert data["stimulus"] == JSON.parse(JSON.json(spec)) "Trajectory/config mismatch"
            @assert data["timing"]["physics_hz"] == spec.physics_hz == 240
            @assert data["timing"]["video_fps"] == video["fps"] == spec.video_fps == 60
            @assert video["trajectory_frame_count"] == length(frames) == 270
            contact = data["collision"]["first_contact_time_seconds"]
            @assert contact == video["first_contact_time_seconds"]
            @assert contact == data["collision"]["first_contact_substep"] / spec.physics_hz
            @assert all(f["frame"] == i-1 && f["physics_substep"] == 4*(i-1) &&
                        isapprox(f["time_seconds"], (i-1)/60) for (i, f) in enumerate(frames))
            positions = [[Float64[f["objects"][key]["position"]...] for key in
                          ("ramp_object", "table_object")] for f in frames]
            start_index = motion_start_index(positions)
            motion_frame = frames[start_index]["frame"]
            initial_objects = frames[start_index]["objects"]
            action_times = [f["time_seconds"] for f in frames[start_index:end]]
            probes = [let p = video["probes"][key]
                @assert p["frame"] == p["trajectory_frame"] + video["trajectory_frame_offset"]
                @assert p["time_seconds"] == p["frame"] / video["fps"]
                (; label, key, nominal_ms=p["offset_ms"], frame=p["trajectory_frame"],
                   video_frame=p["frame"], time_ms=1000*(p["trajectory_frame"]/60-contact))
            end for (key, label) in (("baseline", "Baseline"), ("preCollision", "Pre"),
                                     ("collision", "During"), ("postCollision", "Post"))]
            push!(scenes, (; condition, spec, positions=positions[start_index:end], video, probes, contact,
                           motion_frame, initial_objects, motion_seconds=first(action_times),
                           time_ms=1000 .* (action_times .- contact)))
        end
        # Both scenes have the same visible motion until the collision frame.
        @assert scenes[1].motion_frame == scenes[2].motion_frame
        prefix_end = 197-scenes[1].motion_frame
        @assert scenes[1].positions[1:prefix_end] == scenes[2].positions[1:prefix_end]
        return scenes
    end

    """Construct the saved geometry with the exporter's explicit engine settings."""
    function comparison_scene(scene_data; mass=8.0)
        kwargs = merge(stimulus_scene_kwargs(scene_data.spec), (; mass_ratio=Float64(mass)))
        scene = create_ramp_simulation(; kwargs...)
        try
            pb.setRealTimeSimulation(0; physicsClientId=scene.client)
            pb.setTimeStep(1/240; physicsClientId=scene.client)
            pb.setPhysicsEngineParameter(; numSubSteps=0, numSolverIterations=50,
                deterministicOverlappingPairs=1, physicsClientId=scene.client)
            if scene_data.motion_frame > 0
                # If a trajectory had a stationary lead-in, restore its onset state.
                # Keep the appearance-based mass; only poses and velocities come from the file.
                for (body, key) in ((scene.obj_1, "ramp_object"), (scene.obj_2, "table_object"))
                    initial = scene_data.initial_objects[key]
                    pb.resetBasePositionAndOrientation(body, initial["position"], initial["quaternion_xyzw"];
                        physicsClientId=scene.client)
                    pb.resetBaseVelocity(body; linearVelocity=initial["linear_velocity"],
                        angularVelocity=initial["angular_velocity"], physicsClientId=scene.client)
                end
                state = BulletState(scene.sim, scene.init_state.elements)
                scene = Accessors.setproperties(scene; init_state=state)
            end
            return scene
        catch
            pb.disconnect(; physicsClientId=scene.client)
            rethrow()
        end
    end
end

# ╔═╡ 9af57b2a-7611-4f78-9de9-154ce6da55e6
scene_data = load_comparison_scenes(repository_root)

# ╔═╡ 84807238-634c-42c2-8269-f0a494b36fdc
md"""
## Where the data and vertical lines come from

**Model observations:** saved 3D positions in `stimuli/generated/trajectories/`.
All models receive the same positions, without adding another noise sample.
The observation likelihood still has its existing standard deviation of 0.25 m.

**Contact:** the trajectory's exact first object-to-object contact, tick 786 at
**3.275 s** of action, supplies the black vertical line at **0 ms**. We do not
estimate this line from particles, noisy positions, or a distance threshold.

**Probes:** the manifest supplies action frames 137, 185, 209, and 257. Their
actual offsets are **−991.7, −191.7, +208.3, +1008.3 ms**, respectively. Labels
retain the nominal −1000/−200/+200/+1000 ms targets. The manifest's `collision`
probe is the **+200 ms During probe**, not physical contact.

The 60-frame video introduction is excluded. Any stationary action samples are
also skipped: the initial prior is placed immediately before the first moving
interval. In these files that is action frame zero, and updates use frames 1–269.
Motion starts 3.275 s before contact, so the negative x values include moving
pre-collision frames. Baseline already includes 2.28 s of motion.
"""

# ╔═╡ 5e1029ab-856c-4eac-8b62-76b442aee851
[(; scene=s.condition, physical_ratio=s.spec.mass_ratio, prior_peak=prior_settings.center,
    frames=length(s.positions), motion_start_frame=s.motion_frame,
    motion_start_seconds=s.motion_seconds, contact_seconds=s.contact,
    probes=[(; p.label, p.frame, p.time_ms) for p in s.probes]) for s in scene_data]

# ╔═╡ b7240501-294d-4bec-a06b-89d4c55c7061
begin
    function weighted_judgment(log_weights, judgments)
        @assert all(isfinite, log_weights) "Nonfinite filter weights"
        weights = exp.(log_weights .- maximum(log_weights))
        weights ./= sum(weights)
        return dot(weights, judgments)
    end

    """One weighted posterior average, not one subject per particle."""
    function run_judgment(state, t)
        log_weights = Gen.get_log_weights(state)
        judgments = map(Gen.get_traces(state)) do trace
            if t == 0
                mass = Gen.get_choices(trace)[:latents => :obj => 1 => :mass]
                table_mass = object_mass(Gen.get_args(trace)[3].latents[2])
                return log2(mass/table_mass)
            end
            current = Gen.get_retval(trace)[t]
            objects = current isa MSCState ? current.objects : current
            return log2(object_mass(objects.latents[1])/object_mass(objects.latents[2]))
        end
        return weighted_judgment(log_weights, judgments)
    end

    """Run one independent subject and retain only its numerical time course."""
    function run_subject(key, data, settings, prior, model; seed)
        # Always initialize the inference scene at the appearance mass, including violations.
        scene = comparison_scene(data; mass=prior.center)
        try
            args = if key == :pf
                (0, scene.sim, scene.init_state, prior)
            elseif key == :drift
                (0, scene.sim, scene.init_state, model.drift_std, prior)
            elseif key == :msc
                (0, scene.sim, scene.init_state, model.msc, prior)
            else
                error("Unknown model: $key")
            end
            generative_model = getproperty(ComparisonModels, Symbol(key, "_model"))
            Random.seed!(seed)
            state = Gen.initialize_particle_filter(generative_model, args, Gen.choicemap(), settings.particles)
            observations = make_observations(data.positions[2:end])
            argdiffs = (Gen.UnknownChange(), ntuple(_ -> Gen.NoChange(), length(args)-1)...)
            judgments = Vector{Float64}(undef, length(data.positions))
            judgments[1] = run_judgment(state, 0)
            accepted = 0
            proposals = 0
            for (t, observation) in enumerate(observations)
                Gen.particle_filter_step!(state, (t, args[2:end]...), argdiffs, observation)
                Gen.maybe_resample!(state; ess_threshold=settings.particles/2)
                for i in 1:settings.particles, _ in 1:settings.moves
                    trace = state.traces[i]
                    next, accept = if key == :pf
                        Gen.mh(trace, particle_filter_proposal, ())
                    elseif key == :drift
                        Gen.mh(trace, drift_proposal, (t, model.proposal_std))
                    else
                        checkpoint = GalileoMSC.msc_last_clause_checkpoint(trace, t)
                        msc_proposal(trace, checkpoint...)
                    end
                    state.traces[i] = next
                    accepted += accept
                    proposals += 1
                end
                judgments[t+1] = run_judgment(state, t)
            end
            @assert all(isfinite, judgments)
            return (; judgments, acceptance=proposals > 0 ? accepted/proposals : NaN)
        finally
            pb.disconnect(; physicsClientId=scene.client)
        end
    end

    """Runs occupy rows; time points occupy columns. Never pool particles across runs."""
    function summarize_subjects(subjects)
        n = size(subjects, 1)
        means = vec(mean(subjects; dims=1))
        variances = n > 1 ? vec(var(subjects; dims=1)) : fill(NaN, size(subjects, 2))
        ci = n > 1 ? quantile(TDist(n-1), 0.975).*sqrt.(variances/n) : fill(NaN, length(means))
        return (; n, mean=means, variance=variances, ci)
    end

    function run_comparison(scenes, settings, prior, model; keys=(:msc, :pf, :drift))
        @assert settings.runs >= 1 && settings.particles >= 1 && settings.moves >= 0
        results = NamedTuple[]
        started = time()
        total = length(keys)*length(scenes)*settings.runs
        completed = 0
        for data in scenes, key in keys
            subjects = Matrix{Float64}(undef, settings.runs, length(data.positions))
            acceptance = Float64[]
            for run in 1:settings.runs
                # Fixed model IDs make seeds independent of model-list order.
                model_id = key == :msc ? 1 : key == :pf ? 2 : 3
                seed = settings.seed + 10000*model_id + run
                subject = run_subject(key, data, settings, prior, model; seed)
                subjects[run, :] = subject.judgments
                push!(acceptance, subject.acceptance)
                completed += 1
                @info "$(data.condition) / $key / run $run of $(settings.runs)" progress=completed/total
            end
            push!(results, (; condition=data.condition, key, subjects, acceptance,
                             summary=summarize_subjects(subjects)))
        end
        return (; results, settings, elapsed_seconds=time()-started)
    end
end

# ╔═╡ b7df401c-41eb-40d3-b35c-e6a565c59dc8
comparison_results = run_request.run ?
    run_comparison(scene_data, run_request, prior_settings, model_settings; keys=model_keys) : nothing

# ╔═╡ f04adf97-8c36-4f8d-ab62-c6279d9c5298
md"""
## Plot: posterior average per run, then average across runs

For each particle, form `log₂(ramp mass / table mass)`. Average these values
using its run's normalized filter weights. Average those **run judgments** to
draw each model curve. Do not take a logarithm after averaging raw masses.

Shaded bands are pointwise **95% confidence intervals for the mean**.
The second plot shows **sample variance across run judgments**.
Neither is the posterior variance among particles. With one run, no interval
or sample variance is shown. Every action frame is included; there is no time binning.

The controls below affect plotting only. Automatic y limits fit the selected
model curves and enabled confidence bands, without forcing symmetry around zero.
Use manual bounds to zoom in, or turn off bands if they dominate the range.
"""

# ╔═╡ e1bb987a-036f-4e73-b2c2-d70f8000757f
md"""
### Models to display
$(@bind plotted_models MultiCheckBox(["msc", "pf", "drift"];
    default=["msc", "pf", "drift"], select_all=true))
"""

# ╔═╡ 68c6a1be-faf4-471d-a8e1-28ba239a214e
md"Show model 95% confidence bands: $(@bind show_intervals CheckBox(default=true))"

# ╔═╡ 25fe3a62-b85f-48a7-a1dc-c78c558d78d1
@bind plot_axes PlutoUI.combine() do Child
    md"""
    ### Y-axis limits (plotting only)
    **Mass plot** — automatic: $(Child("mass_auto", CheckBox(default=true)))

    Manual minimum: $(Child("mass_min", NumberField(-1000.0:0.1:1000.0; default=-4.0)))
    maximum: $(Child("mass_max", NumberField(-1000.0:0.1:1000.0; default=4.0)))

    **Variance plot** — automatic: $(Child("variance_auto", CheckBox(default=true)))

    Manual minimum: $(Child("variance_min", NumberField(-1000.0:0.1:1000.0; default=0.0)))
    maximum: $(Child("variance_max", NumberField(-1000.0:0.1:1000.0; default=1.0)))

    Uncheck automatic to apply that plot's manual bounds. Both condition panels
    use the same bounds for comparison.
    """
end

# ╔═╡ 9b2abe9e-73e9-4618-b4a8-079638d719b4
begin
    """Fit the displayed model values/bands; return nothing for invalid manual bounds."""
    function model_y_limits(results; measure=:mean, intervals=true, limits=nothing)
        if limits !== nothing
            all(isfinite, limits) && limits[1] < limits[2] || return nothing
            return Float64.(limits)
        end
        values = Float64[]
        for result in results
            y = getproperty(result.summary, measure)
            if measure == :mean && intervals && result.summary.n > 1
                append!(values, y .- result.summary.ci)
                append!(values, y .+ result.summary.ci)
            else
                append!(values, y)
            end
        end
        filter!(isfinite, values)
        isempty(values) && return (0.0, 1.0)
        low, high = extrema(values)
        padding = high > low ? 0.05*(high-low) : max(0.05*abs(low), 0.05)
        lower = measure == :variance ? max(0.0, low-padding) : low-padding
        return (lower, high+padding)
    end

function comparison_plot(comparison, scenes; models=(:msc, :pf, :drift),
                         measure=:mean, intervals=true, limits=nothing)
    selected_keys = Symbol.(models)
    displayed = filter(r -> r.key in selected_keys, comparison.results)
    isempty(displayed) && return md"Select at least one model to display."
    bounds = model_y_limits(displayed; measure, intervals, limits)
    bounds === nothing && return md"Y-axis minimum must be smaller than maximum; both must be finite."
    colors = Dict(:msc => :seagreen4, :pf => :steelblue4, :drift => :darkorange3)
    panels = Plots.Plot[]
    variance_plot = measure == :variance
    for (panel_index, data) in enumerate(scenes)
        congruent = data.spec.congruent
        p = plot(; title=congruent ? "Congruent: physical 8:1" : "Incongruent: physical 1:8",
                 xlabel="Time relative to physical contact (ms)",
                 ylabel=panel_index == 1 ? (variance_plot ? "Sample variance of log₂ judgments" :
                     "Mean log₂(ramp / table)") : "",
                 legend=:bottomleft, xlims=extrema(data.time_ms), gridalpha=0.12,
                 left_margin=8Plots.mm, right_margin=4Plots.mm,
                 bottom_margin=14Plots.mm, top_margin=5Plots.mm, xtickfontsize=9)
        for result in filter(r -> r.condition == data.condition, displayed)
            y = getproperty(result.summary, measure)
            if !variance_plot && intervals && result.summary.n > 1
                plot!(p, data.time_ms, y; ribbon=result.summary.ci, fillalpha=0.14,
                      color=colors[result.key], lw=2, label=string(result.key))
            else
                plot!(p, data.time_ms, y; color=colors[result.key], lw=2, label=string(result.key))
            end
        end
        # The collision line is simulator contact metadata, never the +200 ms probe.
        vline!(p, [0.0]; color=:black, ls=:dash, lw=2, label="Physical contact")
        for probe in data.probes
            vline!(p, [probe.time_ms]; color=:gray45, ls=:dot, lw=1.5, label="")
        end
        tick_positions = [p.time_ms for p in data.probes]
        tick_labels = ["$(p.label)\n$(p.nominal_ms)" for p in data.probes]
        insert!(tick_positions, 3, 0.0)
        insert!(tick_labels, 3, "Contact\n0")
        # Stagger these two labels so Pre / Contact / During remain readable.
        tick_labels[2] = "\n\n" * tick_labels[2]
        tick_labels[4] = "\n\n" * tick_labels[4]
        xticks!(p, tick_positions, tick_labels)
        if !variance_plot
            # Reference lines do not force extra empty space in automatic limits.
            hline!(p, [log2(data.spec.mass_ratio)]; color=:black, ls=:dashdot, lw=1.5, label="Physical ratio")
        end
        push!(panels, p)
    end
    figure = plot(panels...; layout=(1, 2), link=:y, size=(1400, 620),
                  plot_title=variance_plot ? "Between-run variability — not particle uncertainty" :
                      "Posterior mass judgments — $(comparison.settings.runs) runs per model/scene")
    plot!(figure; ylims=bounds)
    return figure
end
end

# ╔═╡ d36f25e3-6405-4e6c-a216-8e512698bb62
mass_plot = comparison_results === nothing ? md"Enable **Run inference**, then press **Run comparison** above." :
    comparison_plot(comparison_results, scene_data; models=plotted_models,
                    intervals=show_intervals,
                    limits=plot_axes.mass_auto ? nothing : (plot_axes.mass_min, plot_axes.mass_max))

# ╔═╡ 274de75d-5998-439e-9c0f-13542200dfbf
variance_plot = comparison_results === nothing ? nothing :
    comparison_plot(comparison_results, scene_data; models=plotted_models,
                    measure=:variance, intervals=false,
                    limits=plot_axes.variance_auto ? nothing : (plot_axes.variance_min, plot_axes.variance_max))

# ╔═╡ d866b58c-09a2-4b6a-ad1a-60da32b09cd9
comparison_results === nothing ? nothing :
    [(; r.condition, r.key, runs=r.summary.n, frames=length(r.summary.mean),
        mean_MH_acceptance=mean(r.acceptance)) for r in comparison_results.results]

# ╔═╡ 294d8445-e383-49af-a9a7-dc094bf41796
md"""
## Checks and interpretation limits

The corrected clock removes the roughly 658 ms collision shift. It does not
make state-reset simulation identical to the continuous stimulus exporter;
the replay check measures that remaining discrepancy at the true fixed mass.

The prior width is intentionally kept narrow. Although 1:8 is now inside its
support, its initial density is about **10⁻¹⁶⁷** of the density at 8:1. A strongly
anchored `pf` curve can therefore be a consequence of the chosen prior. The
center parameter is the **density peak**, so an average log judgment can start
slightly above log₂(8), rather than exactly at 3.

Between-run variance measures computational variability at this particle
budget. These model-only plots use recorded 3D positions, without parameter fitting.
"""

# ╔═╡ 311e1934-aeab-40ce-8e7b-112c94692e78
# ╠═╡ disabled = true
#=╠═╡
basic_checks = @testset "Input and summary checks" begin
    @test all(length(s.positions) == 270-s.motion_frame for s in scene_data)
    @test prior_settings.low < 0.125 < prior_settings.center < prior_settings.high
    @test isfinite(Gen.logpdf(GalileoMSC.log_symmetric_peak, 0.125,
        prior_settings.low, prior_settings.high, prior_settings.center, prior_settings.log_std))
    # Equal belief in ratios 8 and 2 gives average log2=2, or ratio 4.
    @test weighted_judgment(log.([0.5, 0.5]), log2.([8.0, 2.0])) == 2
    @test weighted_judgment(1000 .+ log.([0.25, 0.75]), [3.0, 1.0]) ≈ 1.5
    example = summarize_subjects([1.0 2.0; 3.0 4.0])
    @test example.mean == [2.0, 3.0]
    @test example.variance == [2.0, 2.0]
    @test all(isnan, summarize_subjects(ones(1, 2)).ci)
end
  ╠═╡ =#

# ╔═╡ 9f36786e-aa62-4632-b01f-f1aa8fd493f2
function clock_and_replay_checks(scenes)
    # Known-motion check: 60 frames of a body moving at 1 m/s must travel 1 m.
    scene = comparison_scene(first(scenes))
    displacement = try
        pb.setGravity(0, 0, 0; physicsClientId=scene.client)
        pb.resetBasePositionAndOrientation(scene.obj_1, [0, 0, 3], [0, 0, 0, 1]; physicsClientId=scene.client)
        pb.resetBaseVelocity(scene.obj_1; linearVelocity=[1, 0, 0], angularVelocity=[0, 0, 0], physicsClientId=scene.client)
        pb.changeDynamics(scene.obj_1, -1; linearDamping=0, angularDamping=0, physicsClientId=scene.client)
        state = BulletState(scene.sim, [scene.obj_r])
        for _ in 1:60
            state = ComparisonModels.step_frame(scene.sim, state)
        end
        state.kinematics[1].position[1]
    finally
        pb.disconnect(; physicsClientId=scene.client)
    end
    @test displacement ≈ 1.0 atol=1e-12
    replay = NamedTuple[]
    for data in scenes
        scene = comparison_scene(data; mass=data.spec.mass_ratio)
        errors = Float64[]
        first_contact_frame = nothing
        try
            state = scene.init_state
            for frame in 1:length(data.positions)-1
                state = ComparisonModels.step_frame(scene.sim, state)
                append!(errors, [norm(state.kinematics[i].position-data.positions[frame+1][i]) for i in 1:2])
                if first_contact_frame === nothing && !isempty(pb.getContactPoints(;
                    bodyA=scene.obj_1, bodyB=scene.obj_2, physicsClientId=scene.client))
                    first_contact_frame = data.motion_frame+frame
                end
            end
        finally
            pb.disconnect(; physicsClientId=scene.client)
        end
        @test first_contact_frame !== nothing
        contact_ms = 1000*(first_contact_frame/60-data.contact)
        @test abs(contact_ms) <= 1000/60
        push!(replay, (; condition=data.condition, displacement_after_60_frames=displacement,
                        first_contact_frame, contact_offset_ms=contact_ms,
                        position_RMS_m=sqrt(mean(abs2, errors)), position_max_m=maximum(errors)))
    end
    return replay
end

# ╔═╡ 9076bc65-68a4-492a-98c1-d351a48bb98e
# ╠═╡ disabled = true
#=╠═╡
@bind check_request CounterButton("Run clock and replay checks")
  ╠═╡ =#

# ╔═╡ 12bc17b1-8553-4fbf-b07f-0db7b8086740
#=╠═╡
replay_checks = check_request == 0 ? nothing : clock_and_replay_checks(scene_data)
  ╠═╡ =#

# ╔═╡ Cell order:
# ╠═64fdf80d-f580-44ef-9a74-5424dbf57d48
# ╟─b8b73fc7-0d29-446f-a32e-5e33cda29e70
# ╠═a6c3b794-bbb5-4775-bfd9-d03a46db226f
# ╠═6090be67-7826-4389-9c04-ce1e5b4ea429
# ╠═b147a429-3dcc-4d80-bb1f-1f0aa760c54e
# ╟─362815cb-ae89-4187-99f8-543ab5348d6a
# ╠═fda44ad5-e575-44d0-b105-b432b6ba5be3
# ╠═ad106a12-0d41-4821-a765-3c82ce10fb21
# ╠═9af57b2a-7611-4f78-9de9-154ce6da55e6
# ╟─84807238-634c-42c2-8269-f0a494b36fdc
# ╠═5e1029ab-856c-4eac-8b62-76b442aee851
# ╠═b7240501-294d-4bec-a06b-89d4c55c7061
# ╠═b7df401c-41eb-40d3-b35c-e6a565c59dc8
# ╟─f04adf97-8c36-4f8d-ab62-c6279d9c5298
# ╠═e1bb987a-036f-4e73-b2c2-d70f8000757f
# ╠═68c6a1be-faf4-471d-a8e1-28ba239a214e
# ╠═25fe3a62-b85f-48a7-a1dc-c78c558d78d1
# ╠═9b2abe9e-73e9-4618-b4a8-079638d719b4
# ╠═d36f25e3-6405-4e6c-a216-8e512698bb62
# ╠═274de75d-5998-439e-9c0f-13542200dfbf
# ╠═d866b58c-09a2-4b6a-ad1a-60da32b09cd9
# ╟─294d8445-e383-49af-a9a7-dc094bf41796
# ╠═311e1934-aeab-40ce-8e7b-112c94692e78
# ╠═9f36786e-aa62-4632-b01f-f1aa8fd493f2
# ╠═9076bc65-68a4-492a-98c1-d351a48bb98e
# ╠═12bc17b1-8553-4fbf-b07f-0db7b8086740
