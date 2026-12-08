# Reading and replaying this inference batch

`settings.json` contains the batch configuration. A null prior center selects each condition's appearance ratio. Each `<condition>/scene.json` gives the resolved prior, physical truth, Bullet template mass, fixed table mass, observation noise, resampling threshold, frame indices, contact and probe times. The initial prior is a bounded `log_symmetric_peak` density on ramp mass. Its center is the density peak and its width is in natural-log units. The prior draw replaces the template ramp mass before the particle's first step.

## Mass updates

For `mass_kernel="lognormal"`, a change draws `log(new_mass) - log(previous_mass)` from a zero-mean normal distribution. All four widths below are natural-log standard deviations. The batch settings, condition metadata, run summary and diagnostics record the configured values.

| Setting | Used for |
| --- | --- |
| `initial_mh_log_std` | PF and MSC proposals that revisit the initial mass |
| `drift_step_log_std` | Drift model transition once per video frame |
| `drift_mh_log_std` | Drift MH proposal for the current frame |
| `collision_mass_log_std` | MSC mass revision when a collision capsule is born, also used when its clause is regenerated |

The initial appearance prior has its own `prior.log_std`. Replay earlier batches with their archived scripts to retain their original mass kernels.

## Inspect a run

- A completed batch saves total wall-clock seconds in `timing.json` as `elapsed_s`. The command-line timer starts when the driver script begins and ends after all workers have written their run files.
- `<condition>/<model>/run_NNN.json` is the compact file Pluto reads. It contains the seed, elapsed seconds for the filter and recording, the MH totals, and one weighted judgment per frame.
- The neighboring `run_NNN.diagnostics.json` contains the corresponding particle history. In `frames`, update `t=0` is the prior. Entry `t+1` in Julia corresponds to entry `t+1` of the condition's frame and time arrays. For each particle, `mass_ratio` is ramp mass divided by table mass, and `positions` are its fitted world-space XYZ positions in meters. The recorded trajectory under `replay/stimuli/generated/trajectories/` supplies the observed positions for comparison. At updates after onset, MSC particles also carry their active capsules and birth/persistence/death statistics.
- Frame weights are normalized **after** the update, resampling and MH. The dot product of these weights with the log₂ particle ratios recovers the judgment (up to rounding). `accepted` counts accepted MH proposals at that update. At each update after onset the number attempted is particles × moves. `log_evidence` is Gen's cumulative particle-filter estimate of log marginal likelihood.
- The `resampling` array starts at update 1. It stores unnormalized log weights and effective sample size **before** resampling, and the actual resampling decision. When resampling occurs, `parents[i]` is the one-based source index chosen for output particle `i`. A null parent list means particle indices carried through in order. A JSON null in a pre-resampling log-weight vector represents zero weight (negative infinity).
- A completed run has a summary and diagnostics with `status="complete"`. On a caught inference error, the diagnostics file records the exception, stack trace and available frames. A killed worker may leave no completed file. Compare the run IDs with `settings.json` and consult the Slurm log for the job ID in `provenance.json`.

## Replay

The `replay/` directory contains the working model and driver source from this batch, the Julia project and resolved manifest, the ramp mesh, the stimulus configuration, the video manifest and the original trajectory files. Local path dependencies, if present, are copied under `vendor/` and the replay manifest points to those copies. `provenance.json` identifies the archived files by SHA-256 and records Julia, Python, the loaded PyBullet binary, CPU/platform and process settings. The trajectory files also include the settings used to generate the original stimulus.

Use the recorded Julia and PyBullet builds and a matching platform for numerical comparisons. From the batch directory, with PyCall configured for that Python environment, run

```bash
cd replay
julia --project=. -e 'using Pkg; Pkg.instantiate()'
sbatch scripts/run_model_inference_cluster.sh ../settings.json
```

For a local serial replay, the last command is `julia --startup-file=no --project=. scripts/model_inference_cluster.jl ../settings.json`. Both commands write a new batch under the replay directory's `results/model_inference/`. The saved settings take precedence over shell overrides. Compare scientific fields across replays. Timings and job identifiers vary.
