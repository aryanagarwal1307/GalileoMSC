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

# ╔═╡ 9f5b47fc-1f86-4e7d-8fd0-1600866ef6d5
begin
    import Pkg
    Pkg.activate(joinpath(@__DIR__, ".."))

    using Revise
    using GalileoMSC
    using Plots
    using PlutoUI
    using Gen
    using Statistics
    using PhyBullet: pb
end

# ╔═╡ 763a2ee7-568f-43c4-91ee-3eeae67896cb
md"""
# Metal→wood model diagnostics

Choose `metal_to_wood_congruent` (physical ratio 8:1) or
`metal_to_wood_violation` (physical ratio 1:8) in the parameter cell below.
Geometry, object dimensions, friction, placement, and restitution come from
`stimuli/config/stimuli.toml`.

This notebook generates a fresh synthetic trajectory and noisy observations
using that scene. Keeping the generating trace makes the existing particle
debugger and Bullet camera work. The debugger retains its own object colors.

**The model clock is unchanged.** Time on these plots is a model-step index;
it should not be read as the stimulus video's 60 fps timeline. The 269 updates
cover collision and its aftermath, but advance more physical time than the
recorded action under the current stepping loop.
"""

# ╔═╡ a62867f7-cad0-443b-9135-58cdd6561e06
begin
    selected_models = [:particle_filter, :msc]
    condition_id = "metal_to_wood_congruent" # Or "metal_to_wood_violation".
    stimulus = only(filter(s -> s.condition_id == condition_id, load_stimuli()))
    true_mass_ratio = stimulus.mass_ratio
    # The saved action has 270 frames, including the initial frame zero.
    T = round(Int, stimulus.action_duration * stimulus.video_fps) - 1
    particles = 20
    rejuv_moves = 1
    time_bin_size = 3
    collision_window_radius = 20
    rng_seed = 11
end

# ╔═╡ 9e1c1b78-3aad-49b5-9522-b7a02142b5c9
md"""
## Where to edit the initial prior

Edit the **Initial prior** section of `src/common.jl`:

- `MASS_PRIOR_LOW`: lower mass-ratio bound.
- `MASS_PRIOR_CENTER`: density peak, currently $(GalileoMSC.MASS_PRIOR_CENTER).
- `MASS_PRIOR_HIGH`: upper bound.
- `MASS_PRIOR_LOG_STD`: width in natural-log units.

To center on appearance at 8:1, the center would be 8 and the upper bound must
be greater than 8. To include physical 1:8 in the support as well, choose a lower
bound below 0.125. Bounds must satisfy `0 < low < center < high`.
The appearance-based center would stay 8 for both conditions.

These are shared package settings; restart the notebook's Julia process after
editing the constants. The current prior is shown in the scene summary below.
No prior values are changed by this notebook. The separate behavioural comparison
notebook has its own local prior, which does not configure this notebook.
"""

# ╔═╡ 109177a5-67d9-42b4-8db0-23c9c929894f
scene = let built = create_ramp_simulation(; stimulus_scene_kwargs(stimulus)...)
    try
        # Match the exporter's engine settings without changing PhySMC's stepping loop.
        pb.setRealTimeSimulation(0; physicsClientId=built.client)
        pb.setTimeStep(1 / stimulus.physics_hz; physicsClientId=built.client)
        pb.setPhysicsEngineParameter(; numSubSteps=0, numSolverIterations=50,
            deterministicOverlappingPairs=1, physicsClientId=built.client)
        built
    catch
        pb.disconnect(; physicsClientId=built.client)
        rethrow()
    end
end;

# ╔═╡ 4a1a9a03-6e00-4e8c-8d52-fd8277af218e
begin
    Revise.revise()

    (
        package = pathof(GalileoMSC),
        condition = condition_id,
        mass_ratio = scene.metadata.mass_ratio,
        appearance_mass_ratio = stimulus.appearance_mass_ratio,
        frictions = scene.metadata.obj_frictions,
        surface_frictions = scene.metadata.surface_frictions,
        ramp_dimensions = scene.metadata.obj_ramp_dims,
        table_dimensions = scene.metadata.obj_table_dims,
        positions = scene.metadata.obj_positions,
        slope = scene.metadata.slope,
        restitution = scene.metadata.restitution,
        model_updates = T,
        initial_prior = (
            low = GalileoMSC.MASS_PRIOR_LOW,
            center = GalileoMSC.MASS_PRIOR_CENTER,
            high = GalileoMSC.MASS_PRIOR_HIGH,
            log_std = GalileoMSC.MASS_PRIOR_LOG_STD,
        ),
    )
end

# ╔═╡ b9a22540-5d70-47dd-8398-1c8878eef1fb
mass_and_msc_cmp = run_mass_ratio_history_comparison(
    selected_models;
    T = T,
    sim = scene.sim,
    template = scene.init_state,
    scene_model = :particle_filter,
    ground_truth_mass = true_mass_ratio,
    particles = particles,
    rejuv_moves = rejuv_moves,
    seed = rng_seed
);

# ╔═╡ b81746d1-128a-418d-826a-694d1e9d4cc9
begin
    collision_time = mass_and_msc_cmp.collision_time
    collision_time
end

# ╔═╡ 2f029d12-2c25-42ec-b089-db8a6733165c
begin
    # Center the diagnostic on this scene's collision, rather than the old 50:70 window.
    time_window = collision_time === nothing ? (1:T) :
        (max(1, collision_time-collision_window_radius):min(T, collision_time+collision_window_radius))

    msc_result = only(filter(r -> r.key == :msc, mass_and_msc_cmp.results))

    ts = Int[]
    active_mean_scores = Float64[]
    inactive_mean_scores = Float64[]

    for h in msc_result.history
        t = Int(h.t)
        t in time_window || continue

        active_scores = Float64[]
        inactive_scores = Float64[]

        for tr in h.traces
            score = Gen.get_score(tr)
            capsules = get_retval(tr)[t].capsules

            if isempty(capsules)
                push!(inactive_scores, score)
            else
                push!(active_scores, score)
            end
        end

        push!(ts, t)
        push!(active_mean_scores, isempty(active_scores) ? NaN : mean(active_scores))
        push!(inactive_mean_scores, isempty(inactive_scores) ? NaN : mean(inactive_scores))
    end

    plot(
        ts,
        active_mean_scores;
        label = "active capsule",
        xlabel = "model step",
        ylabel = "mean particle log score",
        lw = 3,
        marker = :circle
    )
    plot!(
        ts,
        inactive_mean_scores;
        label = "no active capsule",
        lw = 3,
        marker = :circle
    )
end

# ╔═╡ 091847d1-a86d-4664-9262-f85436e67886
plot_mass_ratio_history_comparison(
    mass_and_msc_cmp;
    time_bin_size = time_bin_size,
    title = "PF vs MSC mass ratio — $(condition_id)"
)

# ╔═╡ 74e366ec-8f05-4235-a4e7-b4e17725ee21
plot_capsule_activation_history(
    mass_and_msc_cmp;
    title = "MSC capsule activation — $(condition_id)"
)

# ╔═╡ d5995f77-6cf6-4867-b21d-72febed2fb8e
plot_capsule_flame_graph(
    mass_and_msc_cmp;
    title = "MSC capsule flame graph — $(condition_id)"
)

# ╔═╡ 8678d0a3-f37e-4391-937e-058a3e794052
plot_mass_ratio_variance_comparison(
    mass_and_msc_cmp;
    time_bin_size = time_bin_size,
    title = "PF vs MSC posterior variance — $(condition_id)"
)

# ╔═╡ 73b9f4f8-2820-4d75-ad41-4e31a23f58e6
begin
    function variance_rate_history(history, bin_size::Int)
        sorted_history = sort(collect(history); by=h -> h.t)
        isempty(sorted_history) && return NamedTuple[]

        variance_history = if bin_size <= 1
            [(t = Float64(h.t), variance = h.std^2) for h in sorted_history]
        else
            binned = NamedTuple[]
            first_t = minimum([h.t for h in sorted_history])
            last_t = maximum([h.t for h in sorted_history])

            for bin_start in first_t:bin_size:last_t
                bin_stop = bin_start + bin_size - 1
                rows = [h for h in sorted_history if bin_start <= h.t <= bin_stop]
                isempty(rows) && continue

                push!(binned, (
                    t = Float64(mean([h.t for h in rows])),
                    variance = mean([h.std^2 for h in rows])
                ))
            end

            binned
        end

        rates = NamedTuple[]
        for i in 2:length(variance_history)
            prev = variance_history[i - 1]
            curr = variance_history[i]
            dt = curr.t - prev.t
            dt == 0 && continue

            push!(rates, (
                t = (prev.t + curr.t) / 2,
                rate = (curr.variance - prev.variance) / dt
            ))
        end

        return rates
    end

    p = plot(
        xlabel = "model step",
        ylabel = "variance change per step",
        title = "Posterior variance rate — $(condition_id)",
        legend = :topright
    )

    for item in mass_and_msc_cmp.results
        rates = variance_rate_history(item.history, time_bin_size)
        isempty(rates) && continue

        plot!(
            p,
            [r.t for r in rates],
            [r.rate for r in rates];
            label = item.label,
            lw = 3,
            marker = :circle,
            ms = 3
        )
    end

    hline!(p, [0.0]; label = "", color = :black, ls = :dot, lw = 1)

    if collision_time !== nothing
        vline!(p, [collision_time]; label = "collision time", lw = 2, ls = :dash)
    end

    p
end

# ╔═╡ ce9ce75e-9b12-4a98-a85a-e89ec3722d98
begin
    trace_inspection_t = clamp(
        collision_time === nothing ? length(msc_result.history) : collision_time,
        1,
        length(msc_result.history)
    )
    trace_inspection_particle = 1
    trace_to_inspect = msc_result.history[trace_inspection_t].traces[trace_inspection_particle]
    trace_inspection_state = Gen.get_retval(trace_to_inspect)[trace_inspection_t]

    (
        t = trace_inspection_t,
        particle = trace_inspection_particle,
        score = Gen.get_score(trace_to_inspect),
        checkpoint = (
            trace_inspection_state.last_clause_checkpoint_t,
            trace_inspection_state.last_clause_checkpoint_msc_id
        ),
        trace = trace_to_inspect,
        choices = Gen.get_choices(trace_to_inspect)
    )
end

# ╔═╡ de13c5a2-f8c7-4eb0-a218-d990718fc9a6
md"""
## Particle trajectory debugger

The x-z side view now uses the same static scene geometry as the collision
diagnostics. Dark blue and orange mark the two true object centres; light blue
and light orange are their respective MSC particle inferences. Before collision
the inferences usually overlap because the candidate masses have not yet
produced different collision outcomes.
"""

# ╔═╡ f3808d50-4d33-4f8a-8aa7-f55093072774
begin
    true_trajectory = mass_and_msc_cmp.true_trace
    particle_trajectories = msc_result.history
    particle_scene_T = length(particle_trajectories)
    particle_scene_default_t = collision_time === nothing ? 1 : collision_time
    particle_scene_axes = particle_scene_limits(
        true_trajectory,
        particle_trajectories;
        scene=scene,
    )
end

# ╔═╡ 5fdedfff-8c7e-42e7-b64e-55ad4b261578
md"""
Time: $(@bind particle_scene_t Slider(1:particle_scene_T; default=particle_scene_default_t, show_value=true))

Show particle predictions: $(@bind show_particles CheckBox(default=true))
"""

# ╔═╡ c5e8d9ec-e79f-49f0-85d1-50c0cd671a90
draw_scene_svg(
    true_trajectory,
    particle_trajectories,
    particle_scene_t;
    show_particles=show_particles,
    limits=particle_scene_axes,
    collision_time=collision_time,
    scene=scene,
)

# ╔═╡ 8026dd8e-18d8-4bbb-bd4e-05501378eb51
md"""
### Bullet 3D camera

This uses the same off-screen Bullet camera and playback control as the
collision-geometry notebook. The dark markers are the true object centres;
the lighter dots are the MSC particles projected through the same camera
matrices, so they remain registered while the camera moves.

3D timeline: $(@bind bullet_particle_scene_t ScenePlaybackSlider(particle_scene_T; default=particle_scene_default_t, fps=6))

Camera yaw: $(@bind bullet_particle_camera_yaw Slider(-45:5:45; default=0, show_value=true))

Camera pitch: $(@bind bullet_particle_camera_pitch Slider(-60:5:-20; default=-35, show_value=true))
"""

# ╔═╡ e38e9943-9f08-4106-9ab0-c3f309e52e21
begin
    bullet_particle_positions = particle_object_positions(
        particle_trajectories,
        bullet_particle_scene_t,
    )
    bullet_camera_plot(
        scene,
        get_retval(true_trajectory)[bullet_particle_scene_t];
        frame=bullet_particle_scene_t,
        particle_positions=bullet_particle_positions,
        show_particles=show_particles,
        yaw=bullet_particle_camera_yaw,
        pitch=bullet_particle_camera_pitch,
    )
end

# ╔═╡ 77374e9f-b4fd-4b74-8b76-d6a7ba5a8ed2
# ╠═╡ disabled = true
#=╠═╡
save_particle_scene_gif(
    "/tmp/msc_particle_scene.gif", # replace with your output path
    true_trajectory,
    particle_trajectories;
    fps=10,
    show_particles=true,
    limits=particle_scene_axes,
    collision_time=collision_time,
    scene=scene,
)
  ╠═╡ =#

# ╔═╡ Cell order:
# ╠═9f5b47fc-1f86-4e7d-8fd0-1600866ef6d5
# ╟─763a2ee7-568f-43c4-91ee-3eeae67896cb
# ╠═a62867f7-cad0-443b-9135-58cdd6561e06
# ╟─9e1c1b78-3aad-49b5-9522-b7a02142b5c9
# ╠═109177a5-67d9-42b4-8db0-23c9c929894f
# ╠═4a1a9a03-6e00-4e8c-8d52-fd8277af218e
# ╠═b9a22540-5d70-47dd-8398-1c8878eef1fb
# ╠═b81746d1-128a-418d-826a-694d1e9d4cc9
# ╠═2f029d12-2c25-42ec-b089-db8a6733165c
# ╠═091847d1-a86d-4664-9262-f85436e67886
# ╠═74e366ec-8f05-4235-a4e7-b4e17725ee21
# ╠═d5995f77-6cf6-4867-b21d-72febed2fb8e
# ╠═8678d0a3-f37e-4391-937e-058a3e794052
# ╠═73b9f4f8-2820-4d75-ad41-4e31a23f58e6
# ╠═ce9ce75e-9b12-4a98-a85a-e89ec3722d98
# ╟─de13c5a2-f8c7-4eb0-a218-d990718fc9a6
# ╠═f3808d50-4d33-4f8a-8aa7-f55093072774
# ╟─5fdedfff-8c7e-42e7-b64e-55ad4b261578
# ╠═c5e8d9ec-e79f-49f0-85d1-50c0cd671a90
# ╟─8026dd8e-18d8-4bbb-bd4e-05501378eb51
# ╠═e38e9943-9f08-4106-9ab0-c3f309e52e21
# ╠═77374e9f-b4fd-4b74-8b76-d6a7ba5a8ed2
