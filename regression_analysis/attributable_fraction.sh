#!/bin/bash

#SBATCH -p general
#SBATCH -N 1
#SBATCH -n 1
#SBATCH --mem=64gg
#SBATCH -t 5-00:00:00
#SBATCH --mail-type=all
#SBATCH --job-name=attributable_fraction
#SBATCH --mail-user=kieranf@email.unc.edu
#SBATCH --array=0,1,2,3

module purge
module load r/4.5.0

# List of property types
PROPTYPES=("GSE-MF" "MF" "RT" "OF")

# Specific property type to run
PROPTYPE=${PROPTYPES[$SLURM_ARRAY_TASK_ID]}

# Number of bootstrap replicates drawn when computing SEs
NBOOTS=2000

# Share of flood-attributable delinquenices
Rscript attributable_fraction.R \
--name "attributable_fraction" \
--treatment_scenario "zipcode_base_case" \
--att_strata "floodzone" \
--proptype $PROPTYPE \
--nboots $NBOOTS
