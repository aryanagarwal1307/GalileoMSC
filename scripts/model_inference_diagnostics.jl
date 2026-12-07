using PyCall: pyimport
using SHA: sha256
using TOML

# A trace is one particle after the observation, resampling and MH moves.
function particle_snapshot(tr, t)
    current = t == 0 ? Gen.get_args(tr)[3] : Gen.get_retval(tr)[t]
    objects = current isa MSCState ? current.objects : current
    ramp_mass = t == 0 ? tr[:latents => :obj => 1 => :mass] : object_mass(objects.latents[1])
    mass_ratio = ramp_mass / object_mass(objects.latents[2])
    positions = (; ramp=objects.kinematics[1].position, table=objects.kinematics[2].position)
    particle = (; mass_ratio, positions)
    current isa MSCState || return particle
    return (; particle..., capsules=current.capsules, events=current.event_stats)
end

function posterior_frame(state, t, accepted)
    particles = [particle_snapshot(tr, t) for tr in Gen.get_traces(state)]
    lw = Gen.get_log_weights(state)
    w = exp.(lw .- maximum(lw))
    judgment_log2 = dot(w, [log2(p.mass_ratio) for p in particles]) / sum(w)
    isfinite(judgment_log2) || error("Nonfinite posterior judgment at update $t")
    return (; t, judgment_log2, particles, weight=w ./ sum(w), accepted,
            log_evidence=Gen.log_ml_estimate(state))
end

# A local Pkg.develop checkout has no immutable tree hash in the manifest.
function save_manifest(replay, file)
    lock = TOML.parsefile(file)
    dest = joinpath(replay, "Manifest.toml")
    cp(file, dest)
    for (name, entries) in lock["deps"], entry in entries
        haskey(entry, "path") || continue
        source = realpath(joinpath(dirname(file), entry["path"]))
        source == realpath(ROOT) && continue
        relative = joinpath("vendor", name * "-" * entry["uuid"])
        package = mkpath(joinpath(replay, relative))
        for item in readdir(source)
            startswith(item, ".") && continue
            cp(joinpath(source, item), joinpath(package, item); follow_symlinks=true)
        end
        entry["path"] = relative
    end
    if isdir(joinpath(replay, "vendor"))
        cp(file, joinpath(replay, "Manifest.original.toml"))
        open(io -> TOML.print(io, lock), dest, "w")
    end
end

# Preserve working-tree source as well as generated inputs, which Git may not track.
function save_replay(batch, conditions)
    replay = mkdir(joinpath(batch, "replay"))
    manifest = Base.project_file_manifest_path(Base.active_project())
    files = ["src", "assets/ramp.obj", "stimuli/config/stimuli.toml",
             "scripts/model_inference_cluster.jl", "scripts/model_inference_diagnostics.jl",
             "scripts/run_model_inference_cluster.sh", "scripts/model_inference_outputs.md",
             "stimuli/generated/videos/video_manifest.json"]
    append!(files, ["stimuli/generated/trajectories/$id.json" for id in conditions])
    for file in files
        dest = joinpath(replay, file)
        mkpath(dirname(dest))
        cp(joinpath(ROOT, file), dest)
    end
    cp(Base.active_project(), joinpath(replay, "Project.toml"))
    save_manifest(replay, manifest)
    cp(joinpath(replay, "scripts/model_inference_outputs.md"), joinpath(batch, "README.md"))

    checksum(path) = bytes2hex(open(sha256, path))
    hashes = Dict(relpath(joinpath(dir, f), replay) => checksum(joinpath(dir, f))
                  for (dir, _, files) in walkdir(replay) for f in files)
    python = pyimport("sys")
    revision = ispath(joinpath(ROOT, ".git")) && !isnothing(Sys.which("git")) ?
               readchomp(`git -C $ROOT rev-parse HEAD`) : nothing
    runtime = (; git_commit=revision, julia=string(VERSION), julia_commit=Base.GIT_VERSION_INFO.commit,
               rng=string(typeof(Random.default_rng())), platform=Sys.MACHINE, cpu=Sys.CPU_NAME,
               hostname=pyimport("platform").node(), julia_processes=nprocs(), threads=Threads.nthreads(),
               blas_threads=BLAS.get_num_threads(), slurm_job_id=get(ENV, "SLURM_JOB_ID", nothing),
               python=python.version, python_executable=python.executable,
               pybullet=pyimport("importlib.metadata").version("pybullet"), pybullet_api=pb.getAPIVersion(),
               pybullet_binary_sha256=checksum(pb.__file__))
    save_json(joinpath(batch, "provenance.json"), (; format_version=3, runtime, sha256=hashes))
    return replay
end

# A saved settings file takes precedence over the submitting shell's environment.
function read_settings(path)
    as_tuple(d) = (; (Symbol(k) => v for (k, v) in d)...)
    cfg = as_tuple(JSON.parsefile(path))
    get(cfg, :mass_kernel, nothing) == "lognormal" ||
        error("Replay earlier mass kernels with the code saved with that batch.")
    return (; cfg..., models=Symbol.(cfg.models), prior=as_tuple(cfg.prior),
            msc_params=MSCParams(; as_tuple(cfg.msc_params)...))
end
