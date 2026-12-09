library(glue)
library(here)
library(yaml)
library(optparse)
library(jsonlite)
library(arrow)
library(parallelly)
library(dplyr)
library(tidyr)
library(tibble)

# Load user-defined functions
source("imputation_estimators.R")

### *** INITIAL SETUP *** ###

# Get current working directory and project root
pwd <- here::here()
project_root <- dirname(pwd)

# Load configuration file
config_path <- file.path(project_root,"config.yaml")
config <- read_yaml(config_path)

### *** PARSE COMMAND-LINE ARGUMENTS *** ###

# Get name of scenario and property type
option_list <- list(
 make_option("--name", type = "character", default = format(Sys.time(), "%Y-%m-%d_model_run")),
 make_option("--proptype", type = "character", default = "MF")
)

# Load full set of user-defined parameters used in model run
params <- parse_args(OptionParser(option_list = option_list))
fitted_dir <- file.path(pwd,glue("fitted_models/{params$name}/{params$proptype}"))
params <- fromJSON(file.path(fitted_dir,"params.json"))

### *** LOAD DATA *** ###

# Data used in estimation sample
panel_data <- readRDS(file.path(fitted_dir,glue("{params$proptype}_data.rds")))

# Postprocessed ATT estimates and bootstrap replicates
D60_res <- readRDS(file.path(fitted_dir,glue("{params$proptype}_D60_did.rds")))
occ_res <- readRDS(file.path(fitted_dir,glue("{params$proptype}_occ_did.rds")))
noi_res <- readRDS(file.path(fitted_dir,glue("{params$proptype}_noi_did.rds")))
rev_res <- readRDS(file.path(fitted_dir,glue("{params$proptype}_rev_did.rds")))
exp_res <- readRDS(file.path(fitted_dir,glue("{params$proptype}_exp_did.rds")))
dscr_below_one_res <- readRDS(file.path(fitted_dir,glue("{params$proptype}_dscr_below_one_did.rds")))
missing_noi_res <- readRDS(file.path(fitted_dir,glue("{params$proptype}_missing_noi_did.rds")))

### *** CONDUCT IN-TIME PLACEBO TESTS FOR PRE-TRENDS / CARRYOVER EFFECTS *** ###

# Initialize empty list
placebo_test_results <- list()

# Conduct in-time placebo tests for each outcome
placebo_test_results$D60 <- grouped_placebo_test(D60_res,panel_data,params$cluster_var,params$att_strata)
placebo_test_results$occ <- grouped_placebo_test(occ_res,panel_data,params$cluster_var,params$att_strata)
placebo_test_results$noi <- grouped_placebo_test(noi_res,panel_data,params$cluster_var,params$att_strata)
placebo_test_results$rev <- grouped_placebo_test(rev_res,panel_data,params$cluster_var,params$att_strata)
placebo_test_results$exp <- grouped_placebo_test(exp_res,panel_data,params$cluster_var,params$att_strata)
placebo_test_results$dscr_below_one <- grouped_placebo_test(dscr_below_one_res,panel_data,params$cluster_var,params$att_strata)
placebo_test_results$missing_noi <- grouped_placebo_test(missing_noi_res,panel_data,params$cluster_var,params$att_strata)

# Concatenate results
placebo_test_results <- bind_rows(placebo_test_results,.id="outcome")

### *** SAVE RESULTS *** ###

outname <- file.path(fitted_dir, "placebo_test_in_time.parquet")
write_parquet(placebo_test_results,outname)




