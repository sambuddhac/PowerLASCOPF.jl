#!/bin/bash
# Full three-level APMP on a Slurm cluster:
#   Level 1  APP across coarse grains          → one or more grains per Distributed worker
#   Level 2  APP across base / N-1 copies       → inside each worker
#   Level 3  ADMM-PMP across devices and nets   → inside each copy (Ipopt if PMP stalls)
#
# Inside a Slurm job the runner resolves `APMPLevels: auto` to 3 and `APMPParallel: auto`
# to distributed, and starts SLURM_NTASKS − 1 workers with ClusterManagers.SlurmManager
# (srun inside this allocation).  Each worker loads only the APMP module (JuMP + Ipopt),
# not PowerLASCOPF, and keeps its grains' models between iterations.
#
#   sbatch examples/slurm/run_apmp.sbatch                  # 57-bus, 4 contingencies
#   CASE=30bus NCONT=4 sbatch examples/slurm/run_apmp.sbatch
#
# Grain count = 1 + (contingencies + 1)·(RNDIntervals + RSDIntervals); with 4 contingencies
# and 2 + 1 intervals that is 16 grains, so more than 16 workers leaves some idle.
#SBATCH --job-name=lascopf-apmp
#SBATCH --nodes=1
#SBATCH --ntasks=17
#SBATCH --cpus-per-task=1
#SBATCH --mem-per-cpu=4G
#SBATCH --time=02:00:00
#SBATCH --output=lascopf_apmp_%j.out

set -euo pipefail
cd "${SLURM_SUBMIT_DIR}"            # submit from the PowerLASCOPF.jl folder
# module load julia                 # site specific
export JULIA_NUM_THREADS=1          # one grain at a time per worker; Ipopt runs single threaded

CASE="${CASE:-57bus}"
NCONT="${NCONT:-4}"

# Precompile once in the shared depot, so the workers do not all compile at the same time
julia --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'

julia --project=. examples/run_reader_generic.jl case="${CASE}" contingencies="${NCONT}" \
      output="${CASE}_apmp_${SLURM_JOB_ID}.json"
