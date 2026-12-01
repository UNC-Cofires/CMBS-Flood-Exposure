import numpy as np
import pandas as pd
import geopandas as gpd
import matplotlib.pyplot as plt
import os
from itertools import product
from src.utils.config import find_project_root, load_config

### *** HELPER FUNCTIONS *** ###

def read_census_data_table(path):
    
    df = pd.read_csv(path,skiprows=1).rename(columns={'Geography':'GEOID'})
    df['GEOID'] = df['GEOID'].apply(lambda x: x.split('US')[1])
    
    return(df)

### *** INITIAL SETUP *** ###

# Determine root directory of project and load configuration file
project_root = find_project_root()
config = load_config()

# Get current working directory 
pwd = os.getcwd()

# Get desired CRS
crs = config['gis_params']['geographic_crs']

### *** LOAD LOAN AND PROPERTY DATA *** ###

## CMBS loan info

# Read in panel data
panel = pd.read_parquet('panel_outcome_data_combined.parquet')

# Create dataframe that we'll use to store property-specific attributes across which we'll examine heterogeneity in treatment effects
hte_attributes = panel[['loanid','year']].copy()

# Create dataframe that we'll use to examine HTE with respect to direct / indirect damage
loanids = list(panel['loanid'].unique())
years = list(np.arange(1998,2025+1,1))
hte_direct_damage = pd.DataFrame(product(loanids,years),columns=['loanid','year'])

# Get locations of loans/properties
loans = panel[['loanid','propname','proptype','latitude','longitude']].drop_duplicates(subset='loanid').reset_index(drop=True)

# Create GeoDataFrame
loans = gpd.GeoDataFrame(data=loans,
                         geometry=gpd.points_from_xy(loans['longitude'],
                                                     loans['latitude'],
                                                     crs=crs))

## Matched building footprints

# Private-label CMBS
path = os.path.join(project_root,'geocoding/property_geospatial_data/matched_buildings/')
trepp_buildings = gpd.read_parquet(path,columns = ['masterloanidtrepp','BUILD_ID','polygon_geometry']).to_crs(crs).rename(columns={'masterloanidtrepp':'loanid'})
trepp_buildings['loanid'] = 'TREPP-' + trepp_buildings['loanid']

# Freddie Mac CMBS
path = os.path.join(project_root,'freddie_mac/geocoding/property_geospatial_data/matched_buildings/')
freddie_buildings = gpd.read_parquet(path,columns = ['masterloanidtrepp','BUILD_ID','polygon_geometry']).to_crs(crs).rename(columns={'masterloanidtrepp':'loanid'})
freddie_buildings['loanid'] = 'TREPP-' + freddie_buildings['loanid']

# Fannie Mae CMBS
path = os.path.join(project_root,'fannie_mae/geocoding/property_geospatial_data/matched_buildings/')
fannie_buildings = gpd.read_parquet(path,columns = ['loan_number','BUILD_ID','polygon_geometry']).to_crs(crs).rename(columns={'loan_number':'loanid'})
fannie_buildings['loanid'] = 'FNMA-' + fannie_buildings['loanid']

# Combined
buildings = pd.concat([trepp_buildings,freddie_buildings,fannie_buildings])
buildings = buildings[buildings['loanid'].isin(panel['loanid'])].reset_index(drop=True)

### *** EVIDENCE OF DIRECT PHYSICAL DAMAGE FROM VARIOUS SOURCES *** ###

## NC-FLDEX

fldex_cols = ['BUILD_ID'] + [f'NC_FLDEX_{year}' for year in range(1996,2020+1)]
fldex = pd.read_parquet(config['paths']['nc_fldex_building_extract'],columns=fldex_cols)
fldex = fldex[fldex['BUILD_ID'].isin(buildings['BUILD_ID'])]

fldex = pd.wide_to_long(fldex,
                        stubnames='NC_FLDEX',
                        i='BUILD_ID',
                        j='year',
                        sep='_').reset_index()

fldex = pd.merge(buildings[['loanid','BUILD_ID']],fldex,on='BUILD_ID',how='inner')
fldex = fldex.groupby(['loanid','year']).agg({'NC_FLDEX':'max'}).reset_index()

## FEMA Geospatial Damage Asssessments

# Covers the following flood events: 
# ----------------------------------
# 2012 Hurricane Isaac
# 2012 Hurricane Sandy
# 2016 Hurricane Hermine
# 2016 Hurricane Matthew
# 2016 Louisiana floods
# 2017 Hurricane Harvey
# 2017 Hurricane Irma
# 2017 Hurricane Maria
# 2017 Hurricane Nate

fema = pd.read_csv(config['paths']['fema_damage_assessments'])

# Filter for events with flood damage (excludes damage from tornadoes and other non-flood events) 
flood_events = fema[fema['DMG_TYPE']=='Flooding']['EVENT_NAME'].unique()
fema = fema[fema['EVENT_NAME'].isin(flood_events)]

# Get observations with recorded damage
fema = fema[fema['DMG_LEVEL'].isin(['Minor','Major','Destroyed'])]

# Get year of event
fema['year'] = fema['EVENT_NAME'].str.extract(r'\b(\d{4})\b', expand=False)
fema['year'] = fema['year'].astype('int64[pyarrow]')

# Create GeoDataFrame
fema = fema[['OBJECTID','LATITUDE','LONGITUDE','EVENT_NAME','year']]
fema = gpd.GeoDataFrame(data=fema,
                        geometry=gpd.points_from_xy(fema['LONGITUDE'],
                                                    fema['LATITUDE'],
                                                    crs=crs))

# All the FEMA events occurred within CONUS, so filter to buildings within the lower 48 states.
# Convert to projected CRS to facilitate spatial join within distance cutoff. 
outside_conus = buildings['BUILD_ID'].str.startswith('AK') | buildings['BUILD_ID'].str.startswith('HI')
conus_buildings = buildings[~outside_conus].to_crs(config['gis_params']['conus_projected_crs'])
conus_buildings = conus_buildings[['BUILD_ID','polygon_geometry']].drop_duplicates(subset='BUILD_ID').reset_index(drop=True)
fema = fema.to_crs(config['gis_params']['conus_projected_crs'])

# Spatially join damage assessment points to building footprints within 30m distance cutoff
cutoff = 30
fema = gpd.sjoin_nearest(fema,conus_buildings,how='inner',max_distance=cutoff)
fema = fema[['year','BUILD_ID']]
fema['FEMA_assessed_damage'] = 1
fema['FEMA_assessed_damage'] = fema['FEMA_assessed_damage'].astype('int64[pyarrow]')

# Aggregate by loanid
fema = pd.merge(buildings[['loanid','BUILD_ID']],fema,on='BUILD_ID',how='inner')
fema = fema.groupby(['loanid','year']).agg({'FEMA_assessed_damage':'max'}).reset_index()

## Red Cross Hurricane Helene Windshield Survey

red_cross = pd.read_csv(config['paths']['red_cross_windshield_survey'],usecols=['observation_id','x','y','classification_x','flood_insurance'])

# Get observations with at least minor damage 
red_cross = red_cross[red_cross['classification_x'].isin(['Minor','Major','Destroyed'])]

# Get observations classified as having flood-related damage
red_cross = red_cross[red_cross['flood_insurance']==1]

# Specify year
red_cross['year'] = 2024

# Create GeoDataFrame
red_cross = gpd.GeoDataFrame(data=red_cross,
                             geometry=gpd.points_from_xy(red_cross['x'],
                                                         red_cross['y'],
                                                         crs=crs))
# Convert to projected CRS
red_cross = red_cross.to_crs(config['gis_params']['conus_projected_crs'])

# Spatially join damage assessment points to building footprints within 30m distance cutoff
cutoff = 30
red_cross = gpd.sjoin_nearest(red_cross,conus_buildings,how='inner',max_distance=cutoff)
red_cross = red_cross[['year','BUILD_ID']]
red_cross['RC_assessed_damage'] = 1
red_cross['RC_assessed_damage'] = red_cross['RC_assessed_damage'].astype('int64[pyarrow]')

# Aggregate by loanid
red_cross = pd.merge(buildings[['loanid','BUILD_ID']],red_cross,on='BUILD_ID',how='inner')
red_cross = red_cross.groupby(['loanid','year']).agg({'RC_assessed_damage':'max'}).reset_index()

## Google Groundsource

groundsource = gpd.read_parquet(config['paths']['google_groundsource'])
min_area_sqmeters = np.pi*100**2
min_area_sqkm = min_area_sqmeters/1e6
groundsource = groundsource[(groundsource['area_km2'] < min_area_sqkm)]
minx,miny,maxx,maxy = loans.total_bounds
groundsource = groundsource.cx[minx:maxx,miny:maxy]
groundsource['year'] = pd.to_datetime(groundsource['start_date']).dt.year

groundsource = gpd.sjoin(buildings[['loanid','BUILD_ID','polygon_geometry']],groundsource[['geometry','year']],how='inner')
groundsource['groundsource_assessed_damage'] = 1
groundsource['groundsource_assessed_damage'] = groundsource['groundsource_assessed_damage'].astype('int64[pyarrow]')
groundsource = groundsource.groupby(['loanid','year']).agg({'groundsource_assessed_damage':'max'}).reset_index()

## Combine data sources
hte_direct_damage = pd.merge(hte_direct_damage,fldex,on=['loanid','year'],how='left').fillna(0)
hte_direct_damage = pd.merge(hte_direct_damage,fema,on=['loanid','year'],how='left').fillna(0)
hte_direct_damage = pd.merge(hte_direct_damage,red_cross,on=['loanid','year'],how='left').fillna(0)
hte_direct_damage = pd.merge(hte_direct_damage,groundsource,on=['loanid','year'],how='left').fillna(0)
hte_direct_damage = hte_direct_damage.rename(columns={'NC_FLDEX':'FLDEX_assessed_damage'})
hte_direct_damage['any_assessed_damage'] = (hte_direct_damage[['FLDEX_assessed_damage','FEMA_assessed_damage','RC_assessed_damage','groundsource_assessed_damage']].sum(axis=1) > 0).astype('int64[pyarrow]')

### *** LOCAL HOUSING MARKET CHARACTERISTICS *** ###

## Load census geometries

# Counties
counties = gpd.read_file(config['paths']['counties_2010']).to_crs(crs)
counties['GEOID'] = counties['STATE'] + counties['COUNTY']
counties = counties[['GEOID','geometry']]

# Block groups
blockgroups = gpd.read_file(config['paths']['censusblockgroups_2020']).to_crs(crs)

# Tracts
tracts = blockgroups.copy()
tracts['GEOID'] = tracts['GEOID'].apply(lambda x: x[:11])
tracts = tracts.dissolve(by='GEOID').reset_index()

## Load census data

# Rent to income ratio by county
rent_to_income = read_census_data_table(config['paths']['ACS5Y2020_rent_to_income_by_county'])
rent_to_income['median_rent_to_income'] = pd.to_numeric(rent_to_income['Estimate!!Median gross rent as a percentage of household income'],errors='coerce')
rent_to_income = rent_to_income[['GEOID','median_rent_to_income']]
rent_to_income = pd.merge(counties,rent_to_income,on='GEOID',how='left')

# Housing tenure by county
tenure = read_census_data_table(config['paths']['ACS5Y2020_tenure_by_county'])
tenure['share_renter_occupied'] = tenure['Estimate!!Total:!!Renter occupied']/tenure['Estimate!!Total:']
tenure = pd.merge(counties,tenure[['GEOID','share_renter_occupied']],on='GEOID',how='left')

# Population by tract
population = read_census_data_table(config['paths']['ACS5Y2020_population_by_tract'])
population['2020_POP'] = population['Estimate!!Total']
population = population[['GEOID','2020_POP']]

# Land area by tract
geoinfo = pd.read_csv(config['paths']['ACS5Y2020_geoinfo_by_tract'],skiprows=1)
geoinfo['GEOID'] = geoinfo['Geographic Identifier'].apply(lambda x: x.split('US')[1])
geoinfo['AREAKM2'] = geoinfo['Area (Land, in square meters)']/1e6

# Population density
population = pd.merge(population,geoinfo[['GEOID','AREAKM2']],on='GEOID',how='left')
population['population_per_km2'] = population['2020_POP']/population['AREAKM2']
population = pd.merge(tracts,population,on='GEOID',how='left')

## Combine data sources
housing_market = loans[['loanid','geometry']]
housing_market = gpd.sjoin(housing_market,rent_to_income[['geometry','median_rent_to_income']],how='left').drop(columns='index_right')
housing_market = gpd.sjoin(housing_market,tenure[['geometry','share_renter_occupied']],how='left').drop(columns='index_right')
housing_market = gpd.sjoin(housing_market,population[['geometry','population_per_km2']],how='left').drop(columns='index_right')

hte_attributes = pd.merge(hte_attributes,housing_market.drop(columns='geometry'),on='loanid',how='left')

### *** SAVE RESULTS *** ###

outname = os.path.join(pwd,'heterogeneity_property_attributes.parquet')
hte_attributes.to_parquet(outname)

outname = os.path.join(pwd,'heterogeneity_direct_damage.parquet')
hte_direct_damage.to_parquet(outname)