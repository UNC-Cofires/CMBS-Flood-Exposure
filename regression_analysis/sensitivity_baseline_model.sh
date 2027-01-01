#!/bin/bash

#SBATCH -p general
#SBATCH -N 1
#SBATCH -n 1
#SBATCH --mem=180g
#SBATCH -t 11-00:00:00
#SBATCH --mail-type=all
#SBATCH --job-name=baseline_model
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

# Lower threshold
Rscript baseline_model.R \
--name "sensitivity_lower_threshold" \
--treatment_scenario "zipcode_lower_threshold" \
--att_strata "floodzone" \
--fixed_effects "loanid,region_time,floodzone_time" \
--proptype $PROPTYPE \
--nboots $NBOOTS

# Higher threshold
Rscript baseline_model.R \
--name "sensitivity_higher_threshold" \
--treatment_scenario "zipcode_higher_threshold" \
--att_strata "floodzone" \
--fixed_effects "loanid,region_time,floodzone_time" \
--proptype $PROPTYPE \
--nboots $NBOOTS

# Shorter duration
Rscript baseline_model.R \
--name "sensitivity_shorter_duration" \
--treatment_scenario "zipcode_shorter_duration" \
--att_strata "floodzone" \
--fixed_effects "loanid,region_time,floodzone_time" \
--proptype $PROPTYPE \
--nboots $NBOOTS

# Longer duration
Rscript baseline_model.R \
--name "sensitivity_longer_duration" \
--treatment_scenario "zipcode_longer_duration" \
--att_strata "floodzone" \
--fixed_effects "loanid,region_time,floodzone_time" \
--proptype $PROPTYPE \
--nboots $NBOOTS
