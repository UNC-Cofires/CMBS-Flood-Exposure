library(glue)
library(here)
library(yaml)
library(optparse)
library(jsonlite)
library(arrow)
library(parallelly)
library(dplyr)
library(tibble)

# Load user-defined functions for imputing potential outcomes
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
  #make_option("--name", type = "character", default = format(Sys.time(), "%Y-%m-%d_model_run")),
  make_option("--name", type = "character", default = "base_case"),
  make_option("--proptype", type = "character", default = "GSE-MF")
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

### *** CATT on occupancy given flood zone *** ###

# Get data on flood zone
floodzone <- panel_data[c("loanid","floodzone")] %>% rename(id=loanid)
floodzone <- floodzone %>% distinct()

# Get imputed potential outcomes
res <- occ_res
imputed.po.est <- res$imputed.po.est
imputed.po.rep <- res$imputed.po.rep

# Merge data
imputed.po.est <- left_join(imputed.po.est,floodzone,by="id")
imputed.po.rep <- left_join(imputed.po.rep,floodzone,by="id")

# Calculate conditional treatment effects
catt.est <- catt_categorical(imputed.po.est,
                             imputed.po.rep,
                             outcome="Y_delta",
                             covariate="floodzone")


### *** CATT on occupancy given flood intensity *** ###

# Get data on flood treatment intensity
flood_intensity <- panel_data[c("loanid","year","treatment_intensity")] %>% rename(id=loanid,g=year)

# Get imputed potential outcomes
res <- occ_res
imputed.po.est <- res$imputed.po.est
imputed.po.rep <- res$imputed.po.rep

# Get year of flood exposure
imputed.po.est$g <- imputed.po.est$t - imputed.po.est$r
imputed.po.rep$g <- imputed.po.rep$t - imputed.po.rep$r

# Merge with flood intensity data
imputed.po.est <- left_join(imputed.po.est,flood_intensity,by=c("id","g"))
imputed.po.rep <- left_join(imputed.po.rep,flood_intensity,by=c("id","g"))

# Calculate conditional treatment effects
catt.est <- catt_continuous(imputed.po.est,
                            imputed.po.rep,
                            outcome="Y_delta",
                            covariate="treatment_intensity",
                            included_periods=c(0),
                            ticks=seq(0.1,0.5,by=0.01))

plot_catt_continuous(catt.est,xlabel="Flood Intensity")

### *** CATT on occupancy given year built *** ###

# Get data on year built
year_built <- panel_data[c("loanid","propyear")] %>% rename(id=loanid)
year_built$propyear <- pmax(year_built$propyear,1950) # Clip at 1950
year_built <- year_built %>% distinct()

# Get imputed potential outcomes
res <- occ_res
imputed.po.est <- res$imputed.po.est
imputed.po.rep <- res$imputed.po.rep

# Merge data
imputed.po.est <- left_join(imputed.po.est,year_built,by="id")
imputed.po.rep <- left_join(imputed.po.rep,year_built,by="id")

# Calculate conditional treatment effects
catt.est <- catt_continuous(imputed.po.est,
                            imputed.po.rep,
                            outcome="Y_delta",
                            covariate="propyear",
                            included_periods=c(0),
                            ticks=seq(1950,2020,by=1))

plot_catt_continuous(catt.est,xlabel="Year Built")

### *** CATT on occupancy given floodplain building share *** ###

# Get data on year built
floodplain_share <- panel_data[c("loanid","structure_floodplain_share")] %>% rename(id=loanid)
floodplain_share <- floodplain_share %>% distinct()

# Get imputed potential outcomes
res <- occ_res
imputed.po.est <- res$imputed.po.est
imputed.po.rep <- res$imputed.po.rep

# Merge data
imputed.po.est <- left_join(imputed.po.est,floodplain_share,by="id")
imputed.po.rep <- left_join(imputed.po.rep,floodplain_share,by="id")

# Calculate conditional treatment effects
catt.est <- catt_continuous(imputed.po.est,
                           imputed.po.rep,
                           outcome="Y_delta",
                           covariate="structure_floodplain_share",
                           included_periods=c(0),
                           ticks=seq(0.0,1.0,by=0.01))

plot_catt_continuous(catt.est,xlabel="Share of floodplain structures")

### *** CATT on occupancy given number of units *** ###

# Get data on year built
numunits <- panel_data[c("loanid","units")] %>% rename(id=loanid)
numunits <- numunits %>% distinct()

# Get imputed potential outcomes
res <- occ_res
imputed.po.est <- res$imputed.po.est
imputed.po.rep <- res$imputed.po.rep

# Merge data
imputed.po.est <- left_join(imputed.po.est,numunits,by="id")
imputed.po.rep <- left_join(imputed.po.rep,numunits,by="id")

# Calculate conditional treatment effects
catt.est <- catt_continuous(imputed.po.est,
                            imputed.po.rep,
                            outcome="Y_delta",
                            covariate="units",
                            included_periods=c(0),
                            ticks=seq(1,300,by=5))

plot_catt_continuous(catt.est,xlabel="Number of units")