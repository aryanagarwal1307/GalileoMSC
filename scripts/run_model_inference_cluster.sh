#!/usr/bin/env bash
#SBATCH --job-name=model-inference
#SBATCH --partition=day
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=32
#SBATCH --mem=128G
#SBATCH --time=00:45:00
#SBATCH --output=model_inference_%j.out

set -euo pipefail

# Submit from the repository root. The Julia script holds the comparison settings.
PROJECT_ROOT="${PROJECT_ROOT:-${SLURM_SUBMIT_DIR:-$(cd "$(dirname "$0")/.." && pwd)}}"
cd "${PROJECT_ROOT}"
cpus="${SLURM_CPUS_PER_TASK:-1}"
export JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1
export GKSwstype=100
julia_options=(--startup-file=no --project=.)
if (( cpus > 1 )); then
  julia_options+=(-p "$((cpus - 1))")
fi

echo "Job ${SLURM_JOB_ID:-local} on ${SLURM_JOB_NODELIST:-localhost}, ${cpus} CPUs"
exec julia "${julia_options[@]}" scripts/model_inference_cluster.jl "$@"
