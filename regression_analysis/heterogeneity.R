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

# Create folder for output
outfolder <- file.path(pwd,"heterogeneity_analysis")
dir.create(outfolder,recursive=TRUE)

### *** LOAD DATA *** ###

# Main dataset
panel_data <- read_parquet(file.path(project_root,"create_panel/panel_outcome_data_combined.parquet"))
panel_data <- panel_data %>% rename(id=loanid,t=year)

relevant_cols <- c("id",
                   "t",
                   "vintage",
                   "propyear",
                   "units",
                   "rentarea",
                   "num_structures",
                   "structure_footprint_sqmeters",
                   "structure_floodplain_share",
                   "pctrollnext2years",
                   "remainingterm")

panel_data <- panel_data[,relevant_cols]

# Property attributes across which to examine heterogeneity in treatment effects
hte_attributes <- read_parquet(file.path(project_root,"create_panel/heterogeneity_property_attributes.parquet"))
hte_attributes <- hte_attributes %>% rename(id=loanid,t=year)
hte_attributes <- left_join(panel_data,hte_attributes,by=c("id","t"))

# Information on which properties have additional evidence of direct physical damage
hte_direct_damage <- read_parquet(file.path(project_root,"create_panel/heterogeneity_direct_damage.parquet"))
hte_direct_damage <- hte_direct_damage %>% rename(id=loanid,g=year)

### *** CALCULATE DERIVED ATTRIBUTES *** ###

## Implied number of floors

# Convert combined footprint of all structures to square feet
sqft_per_sqmeter <- 10.7639
structure_footprint_sqft <- sqft_per_sqmeter*hte_attributes$structure_footprint_sqmeters

# Load factor to account for non-rentable areas like common spaces, hallways, and stairwells
load_factor <- 1.25

# Average size of apartment units in the United States
# Source: Table HC10.9 of EIA residential energy consumption survey
# (average among apartments with 5+ units in 2024)
average_sqft_per_unit <- 918

# Calculate implied number of floors for multifamily properties
num_units <- hte_attributes$units
implied_num_floors_units <- load_factor*average_sqft_per_unit*num_units/structure_footprint_sqft
hte_attributes$implied_num_floors_units <- implied_num_floors_units

# Calculate implied number of floors for retail and office properties
rentarea <- hte_attributes$rentarea
implied_num_floors_rentarea <- load_factor*rentarea/structure_footprint_sqft
hte_attributes$implied_num_floors_rentarea <- implied_num_floors_rentarea

## Clean outliers in selected property attributes

# Clip year built at 1900
hte_attributes$propyear <- pmax(hte_attributes$propyear,1900)

# Clip number of floors at 20
hte_attributes$implied_num_floors_units <- pmin(hte_attributes$implied_num_floors_units,50)
hte_attributes$implied_num_floors_rentarea <- pmin(hte_attributes$implied_num_floors_rentarea,50)

# Clip number of units at 500
hte_attributes$units <- pmin(hte_attributes$units,500)

# Clip population density at 20,000/km2
hte_attributes$population_per_km2 <- pmin(hte_attributes$population_per_km2,20000)


### *** ANALYZE HETEROGENEITY IN TREATMENT EFFECTS *** ###

## List of analyses to perform:

## Flood intensity
# - NFIP claim rate
# - Evidence of direct exposure
# - Repetitive / non-repetitive

## Building physical attributes 
# - Year built
# - Number of stories
# - Flood zone

## Local housing market attributes
# - Rent-to-income ratios
# - Share of renters vs. owners
# - Population density

## Loan financial attributes
# - UW LTV
# - UW DSCR
# - Vintage (pre/post GFC)

## For office/retail:
# - WA Lease Maturity

### *** AGENCY MULTIFAMILY / OCCUPANCY *** ###

# Load data
scenario <- "base_case"
proptype <- "GSE-MF"
outcome <- "occ"
data_folder <- file.path(pwd,glue("fitted_models/{scenario}/{proptype}"))
data <- readRDS(file.path(data_folder,glue("{proptype}_data.rds")))
res <- readRDS(file.path(data_folder,glue("{proptype}_{outcome}_did.rds")))
imputed.po.est <- res$imputed.po.est
imputed.po.rep <- res$imputed.po.rep

# Filter for properties inside FEMA 100-year floodplain
imputed.po.est <- imputed.po.est %>% filter(floodzone == "FEMA_100y_floodplain")
imputed.po.rep <- imputed.po.rep %>% filter(floodzone == "FEMA_100y_floodplain")

# Filter for post-flood observations
imputed.po.est <- imputed.po.est %>% filter(r >= 0)
imputed.po.rep <- imputed.po.rep %>% filter(r >= 0)

# Attach data on property attributes
imputed.po.est <- left_join(imputed.po.est,hte_attributes,by=c("id","t"))
imputed.po.rep <- left_join(imputed.po.rep,hte_attributes,by=c("id","t"))

# Attach data on flood treatment intensity
flood_intensity <- data[,c("loanid","year","treatment_intensity")] %>% rename(id=loanid,g=year)
imputed.po.est$g <- imputed.po.est$t - imputed.po.est$r
imputed.po.rep$g <- imputed.po.rep$t - imputed.po.rep$r
imputed.po.est <- left_join(imputed.po.est,flood_intensity,by=c("id","g"))
imputed.po.rep <- left_join(imputed.po.rep,flood_intensity,by=c("id","g"))

# Attach data on evidence of direct physical damage
imputed.po.est <- left_join(imputed.po.est,hte_direct_damage,by=c("id","g"))
imputed.po.rep <- left_join(imputed.po.rep,hte_direct_damage,by=c("id","g"))

# Attach data on repetitive treatment
repeat_treatment <- data[,c("loanid","year","under_repeat_treatment")] %>% rename(id=loanid,t=year)
imputed.po.est <- left_join(imputed.po.est,repeat_treatment,by=c("id","t"))
imputed.po.rep <- left_join(imputed.po.rep,repeat_treatment,by=c("id","t"))

write_parquet(imputed.po.est, sink=file.path(outfolder,glue("{proptype}_{outcome}_imputed_po_with_hte_attributes.parquet")))


## --- FLOOD TREATMENT INTENSITY --- ##

## CATT by flood intensity
catt_by_flood_intensity <- catt_continuous(imputed.po.est,
                                           imputed.po.rep,
                                           outcome="Y_delta",
                                           covariate="treatment_intensity",
                                           included_periods=c(0),
                                           ticks=seq(0.1,0.5,by=0.01))

plot_catt_continuous(catt_by_flood_intensity,xlabel="NFIP claim rate")
write_parquet(catt_by_flood_intensity, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_flood_intensity.parquet")))

## CATT by repeat treatment
catt_by_repeat_treatment <- catt_categorical(imputed.po.est,
                                             imputed.po.rep,
                                             outcome="Y_delta",
                                             covariate="under_repeat_treatment")

write_parquet(catt_by_repeat_treatment, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_repeat_treatment.parquet")))


## CATT by external evidence of direct damage
catt_by_direct_damage <- catt_categorical(imputed.po.est,
                                          imputed.po.rep,
                                          outcome="Y_delta",
                                          covariate="any_assessed_damage")
# Save data
write_parquet(catt_by_direct_damage, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_direct_damage.parquet")))

## --- PROPERTY STRUCTURAL ATTRIBUTES --- ##

## CATT by number of units
catt_by_num_units <- catt_continuous(imputed.po.est,
                                      imputed.po.rep,
                                      outcome="Y_delta",
                                      covariate="units",
                                      included_periods=c(0),
                                      ticks=seq(0,300,by=5))

plot_catt_continuous(catt_by_num_units,xlabel="Number of units")
write_parquet(catt_by_num_units, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_num_units.parquet")))

## CATT by structure floodplain share
catt_by_floodplain_share <- catt_continuous(imputed.po.est,
                                            imputed.po.rep,
                                            outcome="Y_delta",
                                            covariate="structure_floodplain_share",
                                            included_periods=c(0),
                                            ticks=seq(0,1,by=0.01))

plot_catt_continuous(catt_by_floodplain_share,xlabel="Share of buildings inside floodplains")
write_parquet(catt_by_floodplain_share, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_floodplain_share.parquet")))

## CATT by number of stories
catt_by_num_stories <- catt_continuous(imputed.po.est,
                                       imputed.po.rep,
                                       outcome="Y_delta",
                                       covariate="implied_num_floors_units",
                                       included_periods=c(0),
                                       ticks=seq(0,10,by=0.1))

plot_catt_continuous(catt_by_num_stories,xlabel="Number of stories")
write_parquet(catt_by_num_stories, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_num_stories.parquet")))

## CATT by year built
catt_by_year_built <- catt_continuous(imputed.po.est,
                                       imputed.po.rep,
                                       outcome="Y_delta",
                                       covariate="propyear",
                                       included_periods=c(0),
                                       ticks=seq(1950,2020,by=1))

plot_catt_continuous(catt_by_year_built,xlabel="Year built")
write_parquet(catt_by_year_built, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_year_built.parquet")))

## --- HOUSING MARKET ATTRIBUTES --- ##

## CATT by rent to income ratio
catt_by_rent_to_income <- catt_continuous(imputed.po.est,
                                          imputed.po.rep,
                                          outcome="Y_delta",
                                          covariate="median_rent_to_income",
                                          included_periods=c(0),
                                          ticks=seq(25,35,by=0.1))

plot_catt_continuous(catt_by_rent_to_income,xlabel="Median rent as a percentage of household income")
write_parquet(catt_by_rent_to_income, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_rent_to_income.parquet")))


## CATT by renter share
catt_by_renter_share <- catt_continuous(imputed.po.est,
                                          imputed.po.rep,
                                          outcome="Y_delta",
                                          covariate="share_renter_occupied",
                                          included_periods=c(0),
                                          ticks=seq(0.2,0.5,by=0.01))

plot_catt_continuous(catt_by_renter_share,xlabel="Share of renter-occupied housing units")
write_parquet(catt_by_renter_share, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_renter_share.parquet")))

## CATT by population density
catt_by_population_density <- catt_continuous(imputed.po.est,
                                              imputed.po.rep,
                                              outcome="Y_delta",
                                              covariate="population_per_km2",
                                              included_periods=c(0),
                                              ticks=seq(100,10000,by=5))

plot_catt_continuous(catt_by_population_density,xlabel="Population density [people/km2]")
write_parquet(catt_by_population_density, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_population_density.parquet")))


### *** NON-AGENCY MULTIFAMILY / DELINQUENCY *** ###

# Load data
scenario <- "surv_base_case"
proptype <- "MF"
outcome <- "D60"
data_folder <- file.path(pwd,glue("fitted_models/{scenario}/{proptype}"))
data <- readRDS(file.path(data_folder,glue("{proptype}_data.rds")))
res <- readRDS(file.path(data_folder,glue("{proptype}_{outcome}_survival.rds")))
imputed.po.est <- res$imputed.po.est
imputed.po.rep <- res$imputed.po.rep

# Filter for properties inside FEMA 100-year floodplain
imputed.po.est <- imputed.po.est %>% filter(floodzone == "FEMA_100y_floodplain")
imputed.po.rep <- imputed.po.rep %>% filter(floodzone == "FEMA_100y_floodplain")

# Filter for post-flood observations
imputed.po.est <- imputed.po.est %>% filter(r >= 0)
imputed.po.rep <- imputed.po.rep %>% filter(r >= 0)

# Attach data on property attributes
imputed.po.est <- left_join(imputed.po.est,hte_attributes,by=c("id","t"))
imputed.po.rep <- left_join(imputed.po.rep,hte_attributes,by=c("id","t"))

# Attach data on flood treatment intensity
flood_intensity <- data[,c("loanid","year","treatment_intensity")] %>% rename(id=loanid,g=year)
imputed.po.est$g <- imputed.po.est$t - imputed.po.est$r
imputed.po.rep$g <- imputed.po.rep$t - imputed.po.rep$r
imputed.po.est <- left_join(imputed.po.est,flood_intensity,by=c("id","g"))
imputed.po.rep <- left_join(imputed.po.rep,flood_intensity,by=c("id","g"))

# Attach data on evidence of direct physical damage
imputed.po.est <- left_join(imputed.po.est,hte_direct_damage,by=c("id","g"))
imputed.po.rep <- left_join(imputed.po.rep,hte_direct_damage,by=c("id","g"))

# Attach data on repetitive treatment
repeat_treatment <- data[,c("loanid","year","under_repeat_treatment")] %>% rename(id=loanid,t=year)
imputed.po.est <- left_join(imputed.po.est,repeat_treatment,by=c("id","t"))
imputed.po.rep <- left_join(imputed.po.rep,repeat_treatment,by=c("id","t"))

# Save data
write_parquet(imputed.po.est, sink=file.path(outfolder,glue("{proptype}_{outcome}_imputed_po_with_hte_attributes.parquet")))

## --- MORTGAGE CREDIT QUALITY --- ##

## CATT by underwritten LTV
catt_by_LTV <- catt_continuous(imputed.po.est,
                               imputed.po.rep,
                               outcome="F_delta",
                               covariate="securltv",
                               included_periods=c(0),
                               ticks=seq(50,80,by=0.5))

plot_catt_continuous(catt_by_LTV,xlabel="Securitization LTV")
write_parquet(catt_by_LTV, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_LTV.parquet")))


## CATT by underwritten DSCR
catt_by_DSCR <- catt_continuous(imputed.po.est,
                                imputed.po.rep,
                                outcome="F_delta",
                                covariate="securdscr",
                                included_periods=c(0),
                                ticks=seq(1.1,2.5,by=0.01))

plot_catt_continuous(catt_by_DSCR,xlabel="Securitization DSCR")
write_parquet(catt_by_DSCR, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_DSCR.parquet")))

## CATT by vintage
catt_by_vintage <- catt_continuous(imputed.po.est,
                                   imputed.po.rep,
                                   outcome="F_obs",
                                   covariate="vintage",
                                   included_periods=c(0),
                                   ticks=seq(1998,2015,by=0.25))

plot_catt_continuous(catt_by_vintage,xlabel="Vintage")
write_parquet(catt_by_vintage, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_vintage.parquet")))


### *** RETAIL / OCCUPANCY *** ###

# Load data
scenario <- "base_case"
proptype <- "RT"
outcome <- "occ"
data_folder <- file.path(pwd,glue("fitted_models/{scenario}/{proptype}"))
data <- readRDS(file.path(data_folder,glue("{proptype}_data.rds")))
res <- readRDS(file.path(data_folder,glue("{proptype}_{outcome}_did.rds")))
imputed.po.est <- res$imputed.po.est
imputed.po.rep <- res$imputed.po.rep

# Filter for properties inside FEMA 100-year floodplain
imputed.po.est <- imputed.po.est %>% filter(floodzone == "FEMA_100y_floodplain")
imputed.po.rep <- imputed.po.rep %>% filter(floodzone == "FEMA_100y_floodplain")

# Filter for post-flood observations
imputed.po.est <- imputed.po.est %>% filter(r >= 0)
imputed.po.rep <- imputed.po.rep %>% filter(r >= 0)

# Attach data on property attributes
imputed.po.est <- left_join(imputed.po.est,hte_attributes,by=c("id","t"))
imputed.po.rep <- left_join(imputed.po.rep,hte_attributes,by=c("id","t"))

# Attach data on flood treatment intensity
flood_intensity <- data[,c("loanid","year","treatment_intensity")] %>% rename(id=loanid,g=year)
imputed.po.est$g <- imputed.po.est$t - imputed.po.est$r
imputed.po.rep$g <- imputed.po.rep$t - imputed.po.rep$r
imputed.po.est <- left_join(imputed.po.est,flood_intensity,by=c("id","g"))
imputed.po.rep <- left_join(imputed.po.rep,flood_intensity,by=c("id","g"))

# Attach data on evidence of direct physical damage
imputed.po.est <- left_join(imputed.po.est,hte_direct_damage,by=c("id","g"))
imputed.po.rep <- left_join(imputed.po.rep,hte_direct_damage,by=c("id","g"))

# Attach data on repetitive treatment
repeat_treatment <- data[,c("loanid","year","under_repeat_treatment")] %>% rename(id=loanid,t=year)
imputed.po.est <- left_join(imputed.po.est,repeat_treatment,by=c("id","t"))
imputed.po.rep <- left_join(imputed.po.rep,repeat_treatment,by=c("id","t"))

# Save data
write_parquet(imputed.po.est, sink=file.path(outfolder,glue("{proptype}_{outcome}_imputed_po_with_hte_attributes.parquet")))

## --- LEASE MATURITY --- ##

## CATT by percentage of leases rolling in next two years
catt_by_pctrollnext2years <- catt_continuous(imputed.po.est,
                                             imputed.po.rep,
                                             outcome="Y_delta",
                                             covariate="pctrollnext2years",
                                             included_periods=c(0),
                                             ticks=seq(0,50,by=1))

plot_catt_continuous(catt_by_pctrollnext2years,xlabel="Percentage of leases rolling in next 2 years")
write_parquet(catt_by_pctrollnext2years, sink=file.path(outfolder,glue("{proptype}_{outcome}_catt_by_pctrollnext2years.parquet")))