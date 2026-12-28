library(glue)
library(here)
library(yaml)
library(optparse)
library(jsonlite)
library(arrow)
library(parallelly)
library(dplyr)
library(tidyr)
library(fixest)

# Load user-defined functions
source("imputation_estimators.R")

### *** HELPER FUNCTIONS *** ###

# Function to execute user-defined filtering operation

apply_filter <- function(df, var, op, val) {
  if (!var %in% names(df)) stop("Filter variable not found in data: ", var)
  if (!op %in% c("eq", "lt", "gt", "in")) {
    stop("--filter_op must be one of: eq, lt, gt, in")
  }
  
  col <- df[[var]]
  v <- trimws(strsplit(val, ",", fixed = TRUE)[[1]])
  
  # Convert the value(s) to numeric if the column is numeric
  if (is.numeric(col)) {
    v <- suppressWarnings(as.numeric(v))
    if (anyNA(v)) stop("Non-numeric value supplied for numeric variable '", var, "'")
  }
  
  if (op != "in" && length(v) != 1) {
    stop("Operator '", op, "' takes exactly one value; use 'in' for several.")
  }
  
  keep <- switch(op,
                 eq   = col == v,
                 lt   = col <  v,
                 gt   = col >  v,
                 "in" = col %in% v
  )
  keep <- keep & !is.na(keep)   # drop rows with NA, as dplyr::filter() does
  
  message(sprintf("Filter (%s %s %s): kept %d of %d rows",
                  var, op, val, sum(keep), nrow(df)))
  
  return(df[keep, , drop = FALSE])
}

### *** INITIAL SETUP *** ###

# Set random seed for reproducibility
set.seed(42)

# Get current working directory and project root
pwd <- here::here()
project_root <- dirname(pwd)

# Load configuration file
config_path <- file.path(project_root,"config.yaml")
config <- read_yaml(config_path)

# Get number of available cores
num_cores <- availableCores()

### *** PARSE COMMAND-LINE ARGUMENTS *** ###

option_list <- list(
  make_option("--name", type = "character", default = format(Sys.time(), "%Y-%m-%d_attributable_fraction")),
  make_option("--treatment_scenario", type = "character", default = "zipcode_base_case"),
  make_option("--treatment_variable", type = "character", default = "under_treatment"),
  make_option("--treatment_event", type = "character", default = "treatment_event"),
  make_option("--event_time", type = "character", default = "time_since_treatment_event"),
  make_option("--floodzones", type = "character", default = "FEMA_100y_floodplain,FEMA_500y_floodplain,outside_FEMA_floodplains"),
  make_option("--covariates", type = "character", default = "securltv,securdscr,floodzone"),
  make_option("--filter_var", type = "character", default = NULL),
  make_option("--filter_op", type = "character", default = "eq"),
  make_option("--filter_val", type = "character", default = NULL),
  make_option("--proptype", type = "character", default = "MF"),
  make_option("--nboots",    type = "integer",   default = 200)
)

params <- parse_args(OptionParser(option_list = option_list))

# Convert comma-separated values to arrays
params$floodzones <- I(strsplit(params$floodzones,",")[[1]])

if (!is.null(params$covariates)){
  params$covariates <- I(strsplit(params$covariates,",")[[1]])
}

# Create folder for output
outfolder <- file.path(pwd,glue("fitted_models/{params$name}/{params$proptype}"))
dir.create(outfolder,recursive=TRUE)

### *** LOAD DATA *** ###

# Longitudinal data on property financial outcomes
panel_data_path <- file.path(project_root,"create_panel/panel_outcome_data_combined.parquet")
panel_data <- read_parquet(panel_data_path)

# Neighborhood-level treatment status
treatment_status_dir <- file.path(project_root,"exposure_measures/treatment_status")
treatment_status_filename <- glue("{params$treatment_scenario}_treatment_status.parquet")
treatment_status_path <- file.path(treatment_status_dir,treatment_status_filename)
treatment_status <- read_parquet(treatment_status_path)
treatment_status <- treatment_status %>% rename(year = calendar_time)

# Get geographic unit at which treatment is assigned
geog_unit <- colnames(treatment_status)[1]
params$cluster_var <- geog_unit

# Merge outcome and treatment status data
panel_data <- left_join(panel_data, treatment_status, by = c(geog_unit,"year"))

### *** CREATE VINTAGE AND LOAN TERM VARIABLES *** ###

# Loan term in years
panel_data$loan_term <- round(as.integer(panel_data$maturitydate - panel_data$origdate)/365)

# Vintage x Term
panel_data$vintage_term <- interaction(panel_data$vintage,panel_data$loan_term)

# Small number of loans have missing vintage or loan term data -- drop them
panel_data <- panel_data[complete.cases(panel_data[,c("vintage","loan_term","vintage_term")]),]

### *** CREATE ADDITIONAL FIXED EFFECTS *** ###

# Region x Time
panel_data$region_time <- interaction(panel_data$cbsa_title, panel_data$year)

# Floodzone x Time
panel_data$floodzone_time <- interaction(panel_data$floodzone, panel_data$year)

### *** CAST FLOODZONE VARIABLE AS FACTOR *** ###

panel_data$floodzone <- factor(panel_data$floodzone,
                               levels=c("outside_FEMA_floodplains",
                                        "FEMA_100y_floodplain",
                                        "FEMA_500y_floodplain"))

### *** CREATE VACANCY VARIABLE *** ###

panel_data$vacancy <- 100 - panel_data$occ

### *** FILTER AND SUBSET DATA *** ###

# Flood zone
floodzone_mask <- (panel_data$floodzone %in% params$floodzones)
panel_data <- panel_data[floodzone_mask,]

# Property type
proptype_mask <- (panel_data$proptype == params$proptype)
panel_data <- panel_data[proptype_mask,]

# Additional filters
if (!is.null(params$filter_var) & !is.null(params$filter_val)) {
  panel_data <- apply_filter(panel_data, params$filter_var, params$filter_op, params$filter_val)
}

### ** SPECIFY WEIGHTS *** ###

# Winsorize extreme weights at 99th percentile
weight_cap <- 0.99

# Delinquency: inflation-adjusted loan balance
panel_data$weight_D60 <- panel_data$obal*panel_data$inflation_multiplier
UB <- quantile(panel_data$weight_D60,weight_cap,na.rm=TRUE)
panel_data$weight_D60 <- pmin(panel_data$weight_D60,UB)

# Vancancy: number of units (multifamily) or square footage (retail and office)
if(params$proptype %in% c("GSE-MF","MF")){
  panel_data$weight_vacancy <- panel_data$units
}else{
  panel_data$weight_vacancy <- panel_data$rentarea
}
UB <- quantile(panel_data$weight_vacancy,weight_cap,na.rm=TRUE)
panel_data$weight_vacancy <- pmin(panel_data$weight_vacancy,UB)

### *** SAVE DATA AND COMMAND-LINE ARGUMENTS *** ###

# Save input data
saveRDS(panel_data, file=file.path(outfolder,glue("{params$proptype}_data.rds")))
write_parquet(panel_data, sink=file.path(outfolder,glue("{params$proptype}_data.parquet")))

# Save command-line arguments as JSON
write(
  toJSON(params, pretty = TRUE, auto_unbox = TRUE),
  file.path(outfolder, "params.json")
)

### *** ESTIMATE FLOOD-ATTRIBUTABLE FRACTION OF VACANCIES / DELINQUENCIES *** ###

## Vacancy

# Unweighted, by flood zone
vacancy_floodzone_uw <- estimate_paf_did(panel_data,
                                         event_time_col=params$event_time,
                                         under_treatment_col=params$treatment_variable,
                                         weight_col=NULL,
                                         outcome_col="vacancy",
                                         fixed_effects=c("loanid","region_time","floodzone_time"),
                                         paf_strata=c("floodzone"),
                                         cluster_var=geog_unit,
                                         nboot=params$nboots)

write_parquet(vacancy_floodzone_uw$paf.est, sink=file.path(outfolder,glue("{params$proptype}_vacancy_floodzone_uw_paf_est.parquet")))
write_parquet(vacancy_floodzone_uw$paf.rep, sink=file.path(outfolder,glue("{params$proptype}_vacancy_floodzone_uw_paf_rep.parquet")))


# Weighted, by flood zone
vacancy_floodzone_w <- estimate_paf_did(panel_data,
                                        event_time_col=params$event_time,
                                        under_treatment_col=params$treatment_variable,
                                        weight_col="weight_vacancy",
                                        outcome_col="vacancy",
                                        fixed_effects=c("loanid","region_time","floodzone_time"),
                                        paf_strata=c("floodzone"),
                                        cluster_var=geog_unit,
                                        nboot=params$nboots)

write_parquet(vacancy_floodzone_w$paf.est, sink=file.path(outfolder,glue("{params$proptype}_vacancy_floodzone_w_paf_est.parquet")))
write_parquet(vacancy_floodzone_w$paf.rep, sink=file.path(outfolder,glue("{params$proptype}_vacancy_floodzone_w_paf_rep.parquet")))

# Unweighted, overall
vacancy_overall_uw <- estimate_paf_did(panel_data,
                                       event_time_col=params$event_time,
                                       under_treatment_col=params$treatment_variable,
                                       weight_col=NULL,
                                       outcome_col="vacancy",
                                       fixed_effects=c("loanid","region_time","floodzone_time"),
                                       paf_strata=NULL,
                                       cluster_var=geog_unit,
                                       nboot=params$nboots)

write_parquet(vacancy_overall_uw$paf.est, sink=file.path(outfolder,glue("{params$proptype}_vacancy_overall_uw_paf_est.parquet")))
write_parquet(vacancy_overall_uw$paf.rep, sink=file.path(outfolder,glue("{params$proptype}_vacancy_overall_uw_paf_rep.parquet")))

# Weighted, overall
vacancy_overall_w <- estimate_paf_did(panel_data,
                                      event_time_col=params$event_time,
                                      under_treatment_col=params$treatment_variable,
                                      weight_col="weight_vacancy",
                                      outcome_col="vacancy",
                                      fixed_effects=c("loanid","region_time","floodzone_time"),
                                      paf_strata=NULL,
                                      cluster_var=geog_unit,
                                      nboot=params$nboots)

write_parquet(vacancy_overall_w$paf.est, sink=file.path(outfolder,glue("{params$proptype}_vacancy_overall_w_paf_est.parquet")))
write_parquet(vacancy_overall_w$paf.rep, sink=file.path(outfolder,glue("{params$proptype}_vacancy_overall_w_paf_rep.parquet")))

## Delinquency

# Unweighted, by flood zone
D60_floodzone_uw <- estimate_paf_surv(panel_data,
                                      event_time_col=params$event_time,
                                      treatment_event_col=params$treatment_event,
                                      under_treatment_col=params$treatment_variable,
                                      weight_col=NULL,
                                      target_outcome="D60",
                                      competing_outcomes=c("zero_balance_flag","defeased_released_flag"),
                                      covariates=params$covariates,
                                      paf_strata=c("floodzone"),
                                      cluster_var=geog_unit,
                                      nboot=params$nboots)

write_parquet(D60_floodzone_uw$paf.est, sink=file.path(outfolder,glue("{params$proptype}_D60_floodzone_uw_paf_est.parquet")))
write_parquet(D60_floodzone_uw$paf.rep, sink=file.path(outfolder,glue("{params$proptype}_D60_floodzone_uw_paf_rep.parquet")))

# Weighted, by flood zone
D60_floodzone_w <- estimate_paf_surv(panel_data,
                                     event_time_col=params$event_time,
                                     treatment_event_col=params$treatment_event,
                                     under_treatment_col=params$treatment_variable,
                                     weight_col="weight_D60",
                                     target_outcome="D60",
                                     competing_outcomes=c("zero_balance_flag","defeased_released_flag"),
                                     covariates=params$covariates,
                                     paf_strata=c("floodzone"),
                                     cluster_var=geog_unit,
                                     nboot=params$nboots)

write_parquet(D60_floodzone_w$paf.est, sink=file.path(outfolder,glue("{params$proptype}_D60_floodzone_w_paf_est.parquet")))
write_parquet(D60_floodzone_w$paf.rep, sink=file.path(outfolder,glue("{params$proptype}_D60_floodzone_w_paf_rep.parquet")))


# Unweighted, overall
D60_overall_uw <- estimate_paf_surv(panel_data,
                                    event_time_col=params$event_time,
                                    treatment_event_col=params$treatment_event,
                                    under_treatment_col=params$treatment_variable,
                                    weight_col=NULL,
                                    target_outcome="D60",
                                    competing_outcomes=c("zero_balance_flag","defeased_released_flag"),
                                    covariates=params$covariates,
                                    paf_strata=NULL,
                                    cluster_var=geog_unit,
                                    nboot=params$nboots)

write_parquet(D60_overall_uw$paf.est, sink=file.path(outfolder,glue("{params$proptype}_D60_overall_uw_paf_est.parquet")))
write_parquet(D60_overall_uw$paf.rep, sink=file.path(outfolder,glue("{params$proptype}_D60_overall_uw_paf_rep.parquet")))

# Weighted, overall
D60_overall_w <- estimate_paf_surv(panel_data,
                                   event_time_col=params$event_time,
                                   treatment_event_col=params$treatment_event,
                                   under_treatment_col=params$treatment_variable,
                                   weight_col="weight_D60",
                                   target_outcome="D60",
                                   competing_outcomes=c("zero_balance_flag","defeased_released_flag"),
                                   covariates=params$covariates,
                                   paf_strata=NULL,
                                   cluster_var=geog_unit,
                                   nboot=params$nboots)

write_parquet(D60_overall_w$paf.est, sink=file.path(outfolder,glue("{params$proptype}_D60_overall_w_paf_est.parquet")))
write_parquet(D60_overall_w$paf.rep, sink=file.path(outfolder,glue("{params$proptype}_D60_overall_w_paf_rep.parquet")))