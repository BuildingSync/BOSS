# BOSS

BuildingSync OpenStudio Simulator (BOSS) takes in BuildingSync files, creates OpenStudio workflows from their contents, and runs those workflows to create models.

## Installation

1. Install OpenStudio 3.10. Check installation with
    ```console
    openstudio --version
    3.10.0+86d7e215a1
    ```

2. Set the environment variable `RUBYLIB` to the `Ruby` folder of your OpenStudio 3.10 installation. Check env var with:
    ```console
    echo $RUBYLIB
    /Applications/OpenStudio-3.10.0/Ruby
    ```

    BOSS runs the OpenStudio that `RUBYLIB` points to, which can differ from the `openstudio` first on your `PATH`. Check that version from the repository root, with Ruby 3.2.2 (step 3):
    ```console
    ruby -e "require 'openstudio'; puts OpenStudio.openStudioLongVersion"
    3.10.0+86d7e215a1
    ```

3. Use Ruby 3.2.2 (see `.ruby-version`, the Ruby that OpenStudio 3.10 embeds) and Bundler 2.4.10. From local repo, bundle install. The gems must be in `.bundle/install`, where BOSS looks for them when it runs a simulation.

    ```bash
    gem install bundler -v 2.4.10
    bundle config set --local path .bundle/install
    bundle install
    ```

4. Install external non-gem measure repositories declared in the shipped manifest. This step is required: every `write_baseline_osw` fails, even for files with only L100 data, while comstock or buildingsync-measures-gem is not installed, or not at the version the manifest pins, or while the installed buildingsync-measures-gem lacks an HVAC measure the baseline needs. Re-run it after changing a `ref` in the manifest and after updating BOSS. The manifest is described under [External measure repositories](#external-measure-repositories).

    ```bash
    bundle exec rake measures:install_external
    ```

5. (Optional) List resolved external measure roots.

    ```bash
    bundle exec rake measures:list_external
    ```

## OpenStudio compatibility version

| OpenStudio Version | BuildingSync Version | BOSS Version | Ruby Version |
|-------------------|---------------|----------|----------|
| 3.10  | 2.7.0 | 0.2.0 | 3.2.2 |
| 3.10  | 2.7.0 | 0.1.0 | 3.2.2 |

## External measure repositories

The shipped manifest lives at [config/external_measure_repos.yml](config/external_measure_repos.yml) and is preconfigured with:

- local measure roots: `lib/measures` (first in precedence)
- external repository: comstock (`measures` and `resources/measures`), pinned to commit `393de7bf`; later revisions of its recovery measure require the `comstock-typical` gem, which BOSS does not bundle
- external repository: [buildingsync-measures-gem](https://github.com/BuildingSync/buildingsync-measures-gem) (`lib/measures`), pinned to release tag `v0.1.1`. To develop against a local checkout, replace its `url`/`ref` with `local_path`, relative to `config/` (for example `local_path: ../../buildingsync-measures-gem`). BOSS uses that checkout as it is and does not check its commit.

Each `ref` can be a release tag, a full 40-character commit SHA, or a branch. Prefer a release tag, or a full commit SHA when no release exists; a branch can change between installs, so the same inputs can produce a different baseline. Short SHAs are rejected. Repositories with `url`/`ref` are installed under `vendor/external_measures/<name>`.

Measure path precedence is:

1. local measure roots from [config/external_measure_repos.yml](config/external_measure_repos.yml)
2. gem-provided measure directories
3. external non-gem repository measure roots from [config/external_measure_repos.yml](config/external_measure_repos.yml)

The generated `in.osw` will include these paths in order under `measure_paths`.

## Quick start

From the repository root, write a baseline OSW for a BuildingSync fixture already in the repo:

```bash
bundle exec boss write_baseline_osw \
    "spec/files/v2.7.0/L100_Audit-1.0.0.xml" \
    -o output/v2.7.0/L100_Audit-1.0.0
```

This looks up the nearest weather station on the Building Component Library (BCL) and downloads its weather file (network access needed); add `-w PATH.epw` to use your own.

Then run the `output/v2.7.0/L100_Audit-1.0.0/baseline/in.osw` it wrote. `run_osw` refuses to run unless `baseline/baseline_report.json` beside it says `"outcome": "written"` (see [Outputs](#outputs)):

```bash
bundle exec boss run_osw \
    -o output/v2.7.0/L100_Audit-1.0.0
```

## CLI usage (`boss_cli`)

The repo includes a Thor-based CLI in `lib/boss_cli.rb`, registered as the `boss` executable in the gemspec.

From the repository root, run:

```bash
bundle exec boss help
```

### Commands

```bash
bundle exec boss write_baseline_osw BUILDINGSYNC_FILE -o DIR [options]
bundle exec boss run_osw -o DIR
```

If a file path contains spaces, wrap it in quotes.

(`boss help` also lists Thor's built-in `tree`, which prints the command tree.)

To get help text, type the following (`bundle exec boss COMMAND --help` and `-h` show the same command help):
```bash
bundle exec boss help [COMMAND]
```

### Options

- `-o`, `--output-path DIR` (required): directory where BOSS writes output (for example, use an XML-specific folder such as `output/v2.7.0/L100_Audit-1.0.0`). `write_baseline_osw` writes `DIR/baseline/in.osw` and `DIR/baseline/baseline_report.json`; `run_osw` runs the `in.osw` there
- `-w`, `--epw-path EPW` (optional): path to a weather `.epw` file, relative to the current working directory or absolute; BOSS stores it as an absolute path in the generated OSW and does not check that it exists until the workflow runs. If omitted, BOSS looks up the nearest weather station within 40 miles of the Building's (else Site's) City and State on BCL and downloads its EPW from the EnergyPlus weather files (`energyplus-weather.s3.amazonaws.com`) into the repository's `weather/` folder (needs network access to both). The write fails if BCL finds no station or a request raises. If the EPW download returns an HTTP error, the OSW is still written and the run fails at `ChangeBuildingLocation`. Only when the BuildingSync file has no City and State does BOSS use the openstudio-standards weather file for the climate zone; the write fails when the file has neither
- `-v`, `--standard-version VERSION` (optional): `ASHRAE90.1` (default) or `CaliforniaTitle24`. It picks the template (DOE Ref/90.1 or DEER), the standards building type and the climate zone type. With `CaliforniaTitle24` the detailed HVAC ([L200 Baseline HVAC](#l200-baseline-hvac)) always falls back (DEER templates are not supported)
- `-r`, `--[no-]run` (optional, `write_baseline_osw` only, default off): run the baseline workflow after writing the OSW, as `run_osw` does. It is a switch (`-r`, `--run`, `--no-run`); a following `true` or `false` is read as its value
- `--require-detailed PARTS` (optional, `write_baseline_osw` only): fail unless the listed parts are built from the file's data (accepted today: `hvac`). Other parts may still use prototype values; in `baseline/in.osw`, a step with `__SKIP__` set to `true` found no usable data in the file. `--require-detailed hvac` fails instead of falling back to `create_typical_building_from_model` HVAC when the BuildingSync HVAC records cannot be mapped to the buildingsync-measures-gem HVAC measures (see [L200 Baseline HVAC](#l200-baseline-hvac)). Parts BOSS can't require from the file's data yet (`lighting`, `plug_loads`, `windows`, `schedules`, `infiltration`, `envelope`, `service_hot_water`) are refused before anything is read or written. Give the option once, with every part separated by spaces or commas (BOSS refuses a repeated `--require-detailed`, which Thor would otherwise reduce to its last occurrence), and put `BUILDINGSYNC_FILE` before this option, since it takes every value up to the next option. A value that names no part (`,` or `''`) is refused
- `--[no-]allow-approximations` (optional, `write_baseline_osw` only, default on): accept HVAC records that BOSS models by policy or as an approximation, and log them as warnings. `--no-allow-approximations` makes those records block, so they fall back to `create_typical_building_from_model` HVAC. Policy records: ComStock heat or energy recovery, a heating-only or cooling-only Delivery that omits its `NoCooling` or `NoHeating` source reference, an economizer-only Delivery read as a central delivery's controls, and `VentilationType` `Unknown` read as untyped. Explicit baseboard pairs are plain matches, including without a DOAS. Every note is listed in `baseline/baseline_report.json`

What each combination gives (detailed HVAC records are Delivery, HeatingSource, CoolingSource, plant and OtherHVACSystem records; see [How the baseline is built](#how-the-baseline-is-built)):

| Options | Detailed HVAC records map | They don't map |
|---|---|---|
| none | detailed HVAC, with any policy records and approximations as warning notes | `create_typical_building_from_model` HVAC |
| `--require-detailed hvac` | the same | exit 1; failed report, no `in.osw` |
| `--no-allow-approximations` | detailed HVAC if no policy record or approximation is needed, else `create_typical_building_from_model` HVAC | `create_typical_building_from_model` HVAC |
| `--require-detailed hvac --no-allow-approximations` | detailed HVAC with no policy record or approximation, else exit 1 | exit 1 |

A missing measure repository that the baseline needs, or one not at its pinned version, fails the write whatever the options (comstock and buildingsync-measures-gem, on both HVAC paths; see [Installation](#installation) step 4).

Long options accept `-` or `_` (`--require-detailed` = `--require_detailed`), and every on/off flag also has a `--no-` form (Thor also accepts `--skip-` for each `--no-` form).

### Exit status and errors

- An unknown option, a missing `-o`, or any other usage error exits with status 1.
- `run_osw` (and `-r`) run `in.osw` only when the report says `"outcome": "written"`, print the `completed_status` from `baseline/out.osw`, and exit with status 1 unless it is `Success`.
- Expected failures (a bad `--require-detailed` value, an unknown `-v` value, an `-o` that names a file, a missing or unreadable file, a missing or unsupported `OccupancyClassification`, a required part that can't be built, a missing measure repository, a report that can't be written, a refused run) print one message and the report path, when there is one, on stderr and exit with status 1, without a backtrace.
- Any other failed write also exits with status 1, but prints a Ruby backtrace: for example, when the file has no floor area, or neither `YearOfConstruction` nor `YearOfLastMajorRemodel`, or when there is no `-w` and BOSS finds no weather file. `baseline/baseline_report.json` gives the message, with stage `unexpected`.

### Example: explicit weather file

`weather/` is not in the repo: this file exists only after a write of this building without `-w` has downloaded it. Otherwise give the path to any `.epw` you have.

```bash
bundle exec boss write_baseline_osw \
    "spec/files/v2.7.0/Chula_Vista_ASHRAE_L2_Example_Building.xml" \
    -o output/v2.7.0/Chula_Vista_ASHRAE_L2_Example_Building \
    -v ASHRAE90.1 \
    -w weather/USA_CA_Chula.Vista-Brown.Field.Muni.AP.722904_TMY3.epw \
    -r
```

### Example: require detailed HVAC, no approximations

`l200_ptac.xml` has detailed PTAC records that map exactly, so this writes `baseline/in.osw` and prints `HVAC: detailed records -> hvac_ptac`. When the HVAC can't be built exactly from a file's detailed records (for example `L100_Audit-1.0.0.xml`, which has only family-level data, `PrincipalHVACSystemType`; see [How the baseline is built](#how-the-baseline-is-built)), the same options exit with status 1, write only a failed `baseline/baseline_report.json` and remove any earlier `baseline/in.osw`:

```bash
bundle exec boss write_baseline_osw \
    "spec/files/v2.7.0/l200_hvac/l200_ptac.xml" \
    -o output/v2.7.0/l200_ptac \
    --require-detailed hvac --no-allow-approximations
```

To check which HVAC path any write took, see [Which HVAC path did a run take?](#which-hvac-path-did-a-run-take).

## How the baseline is built

For a walkthrough of what BOSS does with L100 and L200 data, with diagrams and worked examples, see [How BOSS uses L100 and L200 audit data](docs/L100-and-L200-paths.md).

BOSS has no L100 or L200 setting. It uses the most detailed data the file has for each part of the model, so one baseline can mix the two:

- **L100 data**: location, occupancy, floor area, floors and year, plus aspect ratio and floor height when given; the HVAC system type (`PrincipalHVACSystemType`, which the log calls family-level data); lighting `InstalledPower`; and plug load `WeightedAverageLoad`.
- **L200 data**: detailed HVAC (Delivery, HeatingSource, CoolingSource, plant and OtherHVACSystem records), infiltration, windows, and wall and roof insulation.

These are BOSS's own groups, not a check against an ASHRAE Standard 211 audit level. A file needs an occupancy, a floor area, a year and a location (or `-w`), or the write fails. For the other parts, the baseline keeps the prototype's values where the file has no usable data. HVAC is one or the other for the whole building: detailed HVAC, or system-type HVAC, which `create_typical_building_from_model` picks from `PrincipalHVACSystemType` or the building type and size. Schedules, thermostats and service hot water always come from the prototype. [Baseline steps and the BuildingSync data they read](#baseline-steps-and-the-buildingsync-data-they-read) lists every input.

### Baseline steps and the BuildingSync data they read
[set_run_period]: https://github.com/NatLabRockies/openstudio-common-measures-gem/blob/v0.12.3/lib/measures/set_run_period/README.md
[ChangeBuildingLocation]: https://github.com/NatLabRockies/openstudio-common-measures-gem/blob/v0.12.3/lib/measures/ChangeBuildingLocation/README.md
[create_bar_from_building_type_ratios]: https://github.com/NatLabRockies/openstudio-model-articulation-gem/blob/v0.12.2/lib/measures/create_bar_from_building_type_ratios/README.md
[create_typical_building_from_model]: https://github.com/NatLabRockies/openstudio-model-articulation-gem/blob/v0.12.2/lib/measures/create_typical_building_from_model/README.md
[SetLightingLoadsByLPD]: https://github.com/NatLabRockies/openstudio-common-measures-gem/blob/v0.12.3/lib/measures/SetLightingLoadsByLPD/README.md
[set_electric_equipment_loads_by_epd]: https://github.com/NatLabRockies/openstudio-common-measures-gem/tree/v0.12.3/lib/measures/set_electric_equipment_loads_by_epd
[replace_baseline_windows]: https://github.com/NatLabRockies/comstock/blob/393de7bf86479537f42ea36c91dd2ec7ae1259ea/resources/measures/replace_baseline_windows/README.md
[openstudio_results]: https://github.com/NatLabRockies/openstudio-common-measures-gem/blob/v0.12.3/lib/measures/openstudio_results/README.md
[apply_hvac_topology_to_zone_scope]: https://github.com/BuildingSync/buildingsync-measures-gem/blob/v0.1.1/lib/measures/apply_hvac_topology_to_zone_scope/README.md
[apply_standard_hvac_sizing_and_efficiency]: https://github.com/BuildingSync/buildingsync-measures-gem/blob/v0.1.1/lib/measures/apply_standard_hvac_sizing_and_efficiency/README.md
[upgrade_hvac_exhaust_air_energy_or_heat_recovery]: https://github.com/NatLabRockies/comstock/blob/393de7bf86479537f42ea36c91dd2ec7ae1259ea/resources/measures/upgrade_hvac_exhaust_air_energy_or_heat_recovery/README.md
[modify_existing_heat_recovery]: https://github.com/BuildingSync/buildingsync-measures-gem/blob/v0.1.1/lib/measures/modify_existing_heat_recovery/README.md
[set_infiltration_by_ach]: https://github.com/BuildingSync/buildingsync-measures-gem/blob/v0.1.1/lib/measures/set_infiltration_by_ach/README.md
[modify_envelope_insulation]: https://github.com/BuildingSync/buildingsync-measures-gem/blob/v0.1.1/lib/measures/modify_envelope_insulation/README.md

The baseline OSW runs the measures in the table below, in this order. For each measure argument, the table gives the `BuildingSyncReader` function that sets it and the BuildingSync data it reads. This is not always a one-to-one relationship. The table covers both HVAC paths: the four HVAC measures after `set_infiltration_by_ach` are added only to detailed HVAC baselines (see [L200 Baseline HVAC](#l200-baseline-hvac)). In the table below:

- read `.../Facility` as `/BuildingSync/Facilities/Facility`
- read `.../Systems` as `/BuildingSync/Facilities/Facility/Systems`
- read `.../Site` as `/BuildingSync/Facilities/Facility/Sites/Site`
- read `.../Building` as `/BuildingSync/Facilities/Facility/Sites/Site/Buildings/Building`

| Measure                                | Argument                | set by function in BuildingSyncReader                            | Read from BuildingSync                                                                                                             |
|----------------------------------------|-------------------------|-------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------|
| [set_run_period]                       |                         |                                           |                                                                                                                                   |
|                                        | timesteps_per_hour      |                                           | Hard Coded to `4`                                                                                                                 |
|                                        | begin_date              |                                           | Hard Coded to `2019-01-01`                                                                                                        |
|                                        | end_date                |                                           | Hard Coded to `2019-12-31`                                                                                                        |
| [ChangeBuildingLocation]               |                         |                                           |                                                                                                                                   |
|                                        | weather_file_name       | get_epw_file_path                         | `-w` when given; else `.../Building/Address/City` and `State`, else `.../Site/Address/City` and `State` (the nearest weather station on BCL within 40 miles, its EPW downloaded from the EnergyPlus weather files to the repository's `weather/` folder; the write fails if BCL finds no station or a request raises, but an HTTP error on the EPW download only shows when the run fails at `ChangeBuildingLocation`); only when neither has a City and State, the openstudio-standards weather file for `get_climate_zone`'s climate zone |
|                                        | climate_zone            | get_climate_zone                          | `.../Building/ClimateZoneType/ASHRAE/ClimateZone` (or `CaliforniaTitle24/ClimateZone` with `-v CaliforniaTitle24`), else the same under `.../Site`; `Lookup From Stat File` when neither has one. ASHRAE zones `7` and `8` become `7A` and `8A`, the names OpenStudio accepts |
| [create_bar_from_building_type_ratios] |                         |                                           |                                                                                                                                   |
|                                        | bldg_type_a             | get_building_type_and_bar_division_method | `.../Building/OccupancyClassification`, else that of `.../Building/Sections/Section` (the largest by floor area), looked up in `lib/BOSS/buildingsync_reader/building_types_by_occupancy_classification.json` by total floor area and floors (above grade defaulting to 1, below to 0) for the `-v` standard. The write fails when the file has no `OccupancyClassification`, or one that isn't in that list |
|                                        | total_bldg_floor_area   | get_total_floor_area                      | `.../Building/FloorAreas/FloorArea`, else `.../Site/FloorAreas/FloorArea`: the `Gross` value; else the sum of `Conditioned`, `Common`, `Heated and Cooled`, `Heated Only` and `Cooled Only`; else `Conditioned above grade` + `Conditioned below grade`. Each FloorArea needs `FloorAreaType` and `FloorAreaValue`. The write fails when neither the Building nor the Site gives a floor area |
|                                        | floor_height            | get_floor_to_floor_height                 | `/FloorToFloorHeight` of the first `.../Building/Sections/Section`; `0` (measure default) when it has none or there is no Section |
|                                        | num_stories_above_grade | get_floor_above_grade                     | either `.../Building/FloorsAboveGrade` or `.../Building/ConditionedFloorsAboveGrade` and `.../Building/UnconditionedFloorsAboveGrade`, else `1`                                |
|                                        | num_stories_below_grade | get_floor_below_grade                     | either `.../Building/FloorsBelowGrade` or `.../Building/ConditionedFloorsBelowGrade` and `.../Building/UnconditionedFloorsBelowGrade`, else `0`                                 |
|                                        | building_rotation       |                                           | Not set; the measure's default, `0`, applies                                      |
|                                        | template                | get_standard_template                     | either `.../Building/YearOfLastMajorRemodel` or `.../Building/YearOfConstruction`                                                |
|                                        | ns_to_ew_ratio          | get_aspect_ratio                          | `.../Building/AspectRatio`, else `0` (measure default) |
|                                        | story_multiplier_method |                                           | Hard Coded to `None`                                                                                                                       |
| [create_typical_building_from_model]   |                         |                                           |                                                                                                                                   |
|                                        | template                | get_standard_template                     | either `.../Building/YearOfLastMajorRemodel` or `.../Building/YearOfConstruction`                                                |
|                                        | system_type             | get_principal_HVAC_system_type            | fallback baselines: the first `.../Systems/HVACSystems/HVACSystem/PrincipalHVACSystemType`, in document order, that maps to a `system_type` choice, else `Inferred`; detailed HVAC baselines: Hard Coded to `Inferred` (ignored, since `add_hvac` is `false`) |
|                                        | add_swh                 |                                           | Hard Coded to `true`                                                                                  |
|                                        | add_hvac                |                                           | `true` for fallback baselines; `false` for detailed HVAC baselines (see [L200 Baseline HVAC](#l200-baseline-hvac))                                                                                  |
|                                        | use_upstream_args       |                                           | Hard Coded to `false`                                                                                                             |
| [set_infiltration_by_ach]              |                         |                                           | skipped when no `AirInfiltrationSystem` can be used; the template's infiltration stays                                            |
|                                        | input_type              | get_air_infiltration_value                | `AirInfiltrationValueUnits` of the first `.../Systems/AirInfiltrationSystems/AirInfiltrationSystem` that covers the whole building (same `LinkedPremises` rules as PlugLoads, see below) and has a value above 0 in `ACH50` or `ACHnatural` (set as `ACH_natural`), except those a measure proposes (see below). Other units, such as `CFM50`, are not used |
|                                        | ach_value               | get_air_infiltration_value                | `AirInfiltrationValue` (air changes per hour) of the same `AirInfiltrationSystem`                                                 |
|                                        | n_factor                |                                           | Not set; the measure divides an `ACH50` value by its default, `20`, to get natural ACH                                            |
| [apply_hvac_topology_to_zone_scope]    |                         |                                           | detailed HVAC baselines only; one step per conditioning or ventilation configuration                                              |
|                                        | topology_measure        |                                           | the [configuration](#terms) `BaselineHvacPlanner#plan` matches from the Delivery, HeatingSource, CoolingSource, plant and OtherHVACSystem records in `.../Systems/HVACSystems/HVACSystem` |
|                                        | topology_arguments_json |                                           | measure arguments read from the same records, such as `heating_source` and `boiler_fuel`; only when there are any                 |
|                                        | operation               |                                           | Hard Coded to `create`                                                                                                            |
|                                        | zone_scope              |                                           | Hard Coded to `all_model_zones`                                                                                                   |
|                                        | standards_template      | get_standard_template                     | either `.../Building/YearOfLastMajorRemodel` or `.../Building/YearOfConstruction`                                                |
| [apply_standard_hvac_sizing_and_efficiency] |                    |                                           | detailed HVAC baselines only                                                                                                      |
|                                        | standards_template      | get_standard_template                     | either `.../Building/YearOfLastMajorRemodel` or `.../Building/YearOfConstruction`                                                |
| [upgrade_hvac_exhaust_air_energy_or_heat_recovery] |             |                                           | ComStock; detailed HVAC baselines with an audited HRV or ERV only; no arguments                                                    |
| [modify_existing_heat_recovery]        |                         |                                           | detailed HVAC baselines with an audited HRV or ERV                                                                                |
|                                        | target_heat_exchanger_names |                                       | Hard Coded to `*`                                                                                                                 |
|                                        | effectiveness_metric    |                                           | `latent_effectiveness` for an audited HRV; `comstock_erv` for an audited ERV                                                        |
|                                        | effectiveness           |                                           | `0.0` for an audited HRV; omitted for an ERV (the preset supplies all eight values)                                                  |
| [SetLightingLoadsByLPD]                |                         |                                           |                                                                                                                                   |
|                                        | lpd                     | get_total_installed_power                 | The sum of `/InstalledPower` (kW) in all instances of `.../Systems/LightingSystems/LightingSystem` except proposed, outside and other buildings' lighting (see below), converted to W and divided by the total floor area (W/ft²). Above 50 W/ft², which usually means `InstalledPower` is in W, the step is skipped with a warning and the template LPD stays                                                                                   |
| [set_electric_equipment_loads_by_epd]  |                         |                                           |                                                                                                                                   |
|                                        | epd                     | get_plug_load_density                     | `/WeightedAverageLoad` (W/ft²) of every `.../Systems/PlugLoads/PlugLoad` except those a measure proposes, combined by premises (see below)                                                    |
| [replace_baseline_windows]             |                         |                                           | ComStock; skipped when no window has a U-factor above 0, and SHGC and VT between 0 and 1. Window area stays the template's                                                                         |
|                                        | window_pane_type        | get_window_data                           | The accepted name closest to the `FenestrationGlassLayers`, `GlassType` and `FenestrationFrameMaterial` of the first `.../Systems/FenestrationSystems/FenestrationSystem` with `FenestrationType/Window` and the values below, except those a measure proposes (see below). Only a label; it does not affect results |
|                                        | u_value_ip              | get_window_data                           | `FenestrationUFactor` of the same `FenestrationSystem`, else 1 / `FenestrationRValue`                                             |
|                                        | shgc                    | get_window_data                           | `SolarHeatGainCoefficient` of the same `FenestrationSystem`                                                                       |
|                                        | vlt                     | get_window_data                           | `VisibleTransmittance` of the same `FenestrationSystem`                                                                           |
| [modify_envelope_insulation]           |                         |                                           | skipped when neither the walls nor the roof have a usable value. When only one does, the other keeps the template's insulation. Floors always keep it |
|                                        | wall_target_rvalue      | get_wall_target_r_value_and_u_factor      | `WallRValue` (h·ft²·°F/Btu, converted to m²·K/W) of the `.../Systems/WallSystems/WallSystem` that each `WallID` under `.../Building/Sections/Section/Sides/Side` links, averaged by the `WallID`'s `WallArea` (see below), except those a measure proposes. A `WallID` without `WallArea` is left out. The Section whose `SectionType` is `Whole building` is used when it gives a value, else the other Sections |
|                                        | wall_target_uvalue      | get_wall_target_r_value_and_u_factor      | `WallUFactor` (Btu/h·ft²·°F, converted to W/m²·K) of the same WallSystems; set only when `wall_target_rvalue` is not              |
|                                        | roof_target_rvalue      | get_roof_target_r_value_and_u_factor      | `RoofRValue` of the `.../Systems/RoofSystems/RoofSystem` that each `RoofID` under `.../Building/Sections/Section/Roofs/Roof` links, averaged by the `RoofID`'s `RoofArea`, with the same units and rules as the walls |
|                                        | roof_target_uvalue      | get_roof_target_r_value_and_u_factor      | `RoofUFactor` of the same RoofSystems; set only when `roof_target_rvalue` is not                                                  |
| [openstudio_results]                   |                         |                                           |                                                                                                                                   |
|                                        | reg_monthly_details     |                                           | Hard Coded to `true`                                                                                                              |

The template comes from `YearOfLastMajorRemodel`, or `YearOfConstruction` when there is no remodel year; the write fails when the file has neither. With `ASHRAE90.1`, BOSS uses the newest 90.1 edition published before that year, up to 90.1-2019:

| Year           | Template          |
| -------------- | ----------------- |
| Before 1980    | DOE Ref Pre-1980  |
| 1980–2004      | DOE Ref 1980-2004 |
| 2005–2007      | 90.1-2004         |
| 2008–2010      | 90.1-2007         |
| 2011–2013      | 90.1-2010         |
| 2014–2016      | 90.1-2013         |
| 2017–2019      | 90.1-2016         |
| 2020 and later | 90.1-2019         |

Proposed systems are left out of the baseline lighting, plug loads, windows, infiltration and envelope insulation. A system is proposed when a `.../Measures/Measure` names it as `AlternativeSystemReplacement`, `ModifiedSystem` or `AlternativeSystemAdded` and does not also name it as `ExistingSystemReplaced`, `ExistingSystemAffected` or `ExistingSystemRemoved`. Measures whose `ImplementationStatus` is `Completed`, `MV` or `Verified` are already installed and propose nothing. Lighting with `OutsideLighting` set to true is also left out, and so are lighting and windows whose `LinkedPremises` are all outside the modeled building. If a remaining system has no `InstalledPower` (or `WeightedAverageLoad`), the step is skipped and the log names that system. Wall and roof insulation is the area-weighted average of the R-values (averaged as 1/R) or of the U-factors, whichever the file gives for more of the area. Types without that value, or with an R-value of 0, get the average of the others, with a warning. When they make up more than half of the wall or roof area, the template's insulation stays.

`WeightedAverageLoad` is already a density (W/ft² in the schema), so BOSS passes it to `set_electric_equipment_loads_by_epd` as `epd` without dividing by floor area. Each PlugLoad covers its `LinkedPremises`. With no `LinkedPremises`, or linked to the modeled Building, to a Site or Facility that holds it, or to a Section whose `SectionType` is `Whole building`, it covers the whole building. Linked to Sections, ThermalZones or Spaces of the modeled Building, it covers those premises. A PlugLoad that serves only another Building is left out. PlugLoads on the same premises are separate loads and add up. PlugLoads on different premises are weighted by floor area: the sum of each density times its premises' floor area, divided by the floor area they cover (the whole building when any PlugLoad covers it; a Space inside a covered Section is counted once). One PlugLoad per Section therefore gives the area-weighted average of the Sections. When the PlugLoads cover less than half of the building's floor area, such as only a server room, the step is skipped with a warning and the template EPD stays. BOSS can't check this when a floor area is missing. A premises' floor area comes from the `FloorAreas` on its link when given, else from its own `FloorAreas`; a ThermalZone, which has none in the schema, uses the sum of its Spaces. If a floor area needed for the weighting is missing, or a `WeightedAverageLoad` is not a number, the step is skipped. BOSS warns when the result, or one of several PlugLoads, is above 10 W/ft², which usually means watts or W/m² instead of W/ft² (W/m² values of 10 or less are not caught). Above 50 W/ft², the most `set_electric_equipment_loads_by_epd` accepts, BOSS skips the step with a warning and the template EPD stays.

### L200 Baseline HVAC

This section covers the HVAC part of the L200 data. The infiltration, window and insulation steps are in the table above.

When the detailed records of the planned HVACSystems form one supported conditioning configuration (see [Supported configurations](#supported-configurations)) serving the whole modeled Building, plus at most one DOAS or ventilation-only configuration or ComStock heat or energy recovery, BOSS builds that HVAC with buildingsync-measures-gem measures (recovery with ComStock's measure), autosized with the template's efficiencies. BOSS plans every HVACSystem except those a measure names as `AlternativeSystemReplacement`, `AlternativeSystemAdded` or `ModifiedSystem`. Unlike lighting and plug loads, this ignores the measure's `ImplementationStatus`, and a system stays left out even when the same measure also names it as `ExistingSystemReplaced`, `ExistingSystemAffected` or `ExistingSystemRemoved`. Each configuration is built in every model zone, including zones without a thermostat, a known limitation (see Step building under [Terms](#terms) below). Supported templates are DOE Ref Pre-1980, DOE Ref 1980-2004 and 90.1-2004 through 90.1-2019. With ASHRAE90.1, every template BOSS picks is supported. With `-v CaliforniaTitle24`, BOSS picks DEER templates, which are not supported, so the HVAC always falls back (and `--require-detailed hvac` exits 1). Zone- or space-level systems, more than one conditioning configuration, and the systems under "Recognized but not yet mapped" (see [Supported configurations](#supported-configurations)) fall back. BOSS leaves out only whole HVACSystems, so the plan also falls back, with a warning that names the record and the measure, when a measure proposes a Delivery or OtherHVACSystem inside an HVACSystem it plans; put proposed records in their own HVACSystem (a record modified in place, named as both `ExistingSystemAffected` and `ModifiedSystem`, also needs a separate ID for the modified record).

For that HVAC, the baseline sets `create_typical_building_from_model`'s `add_hvac` to `false` and adds `apply_hvac_topology_to_zone_scope` (operation `create`) and `apply_standard_hvac_sizing_and_efficiency` from buildingsync-measures-gem. Records BOSS accepts by policy or as an approximation count as matches unless `--no-allow-approximations` is given.

#### Terms

Terms used here and in the code:

- **Topology**: a buildingsync-measures-gem measure that builds one kind of HVAC system, such as `hvac_packaged_rooftop_heat_pump`. A topology baseline (plan status `topology`) builds the audited HVAC with these measures. The word stays in names the measures use, such as `apply_hvac_topology_to_zone_scope` and its `topology_measure` argument.
- **Configuration**: one supported HVAC arrangement from the table under [Supported configurations](#supported-configurations), such as Packaged Rooftop Heat Pump. Matches can combine only when the topology measure, arguments, hydronic plants and shared air system agree. A topology baseline has one conditioning configuration and at most one ventilation configuration (DOAS or Ventilation Only).
- **Premises**: the Building, Site, Facility, Section, Space or ThermalZone that an HVAC record links (`LinkedPremises`). Premises that cover the modeled building count as that Building (see [Whole-building premises](#whole-building-premises) below).
- **Step building (binding)**: turning a configuration into an `apply_hvac_topology_to_zone_scope` OSW step, with its premises bound to model zones. The baseline's zones are generated and have no BuildingSync IDs, so only whole-building premises can be bound, and they cover all model zones: every topology step uses `zone_scope` `all_model_zones`, which passes every thermal zone in the model to the topology measure, and the measure builds its system in each of them, including any zone without a thermostat and any plenum. `create_typical_building_from_model` (system-type HVAC) instead skips plenums and zones that are neither heated nor cooled. This is a known limitation: those zones get equipment and outdoor air that they don't get with system-type HVAC. `apply_hvac_topology_to_zone_scope` has a `conditioned_model_zones` scope that skips them (since v0.1.0, [buildingsync-measures-gem#16](https://github.com/BuildingSync/buildingsync-measures-gem/issues/16)), but BOSS does not use it yet.
- **Fallback**: the baseline keeps `create_typical_building_from_model` HVAC (`add_hvac` `true`, system-type HVAC). The plan lists the reasons. `--require-detailed hvac` turns a fallback into an error.
- **Note**: something worth reporting that does not stop the plan, such as a ventilation record that is integrated with the conditioning system or names no separate ventilation equipment, or a record BOSS accepts by policy or as an approximation. Notes are logged and listed under `hvac` in `baseline/baseline_report.json` on both paths. Policy and approximation notes are warnings, as are unused records not reached from a retained Delivery or OtherHVACSystem.

#### How the plan is made

`BaselineHvacPlanner#plan` runs the whole process. Step 1, `HvacConfigurationMatcher#match`, reads the `HVACSystems` XML and matches each record to a configuration, or gives the reason it can't. The planner leaves out proposed systems, groups the matches into configurations and checks them together. Step 2, `HvacStepBuilder#build`, turns each conditioning or ventilation configuration into an `apply_hvac_topology_to_zone_scope` step; the planner then adds the sizing step and any recovery steps. `PremisesScope` decides which premises count as the modeled building, for step 1 (pairing and shared plants) and for the planner's merge and premises checks; step 2 only checks that the premises are a Building, Site or Facility. The [overview flowchart](docs/L200-baseline-HVAC-flowcharts/l200_flow_0_overview.svg) shows these steps; the `.svg` is generated from `l200_flow_0_overview.mmd` in the same folder.

**Shared plants.** Sources and deliveries must be local to their HVACSystem. Explicit heating, reheat, cooling and condenser references may point to plants owned by another retained HVACSystem in the same facility and modeled building. A referenced ID must be unique in the document and identify the right plant type. A plant-only owner needs no local delivery if its plant serves another system. An unattached source mentioning a plant does not count as use.

Sharing a boiler does not mean sharing an air handler. Hot-water PTACs on one boiler can combine, but two otherwise identical gas boilers cannot. Separate VAV cooling sources remain separate air systems, even on one boiler. Such splits require zone-level binding and currently cause fallback rather than being modeled as one system.

For packaged VAV creation, BOSS passes the resolved `heating_plant_id`. The measure can connect separate air systems to the same tagged boiler loop on prepared, disjoint zone sets. Other topologies do not support keyed reuse across calls. The [PrimarySchool component test](spec/tests/unit/shared_plant_topology_spec.rb) verifies four air loops and all 26 heating coils after reloading a prepared model. The normal baseline still lacks a mapping to generated zones and separate [spot exhaust support](https://github.com/BuildingSync/buildingsync-measures-gem/issues/21); matching all seven conditioning systems is not a complete school simulation.

#### Supported configurations

Configurations that can produce a topology baseline (the measures-gem [mapping document](https://github.com/BuildingSync/buildingsync-measures-gem/blob/v0.1.1/docs/HVAC_MAPPING_AND_MIGRATION.md#hvac-configuration-mapping) lists the BuildingSync values that these and the ventilation configurations need):

| Configuration | Topology measure |
|---|---|
| Packaged Terminal Air Conditioner | `hvac_ptac` |
| Packaged Terminal Heat Pump | `hvac_pthp` |
| Four Pipe Fan Coil Unit | `hvac_four_pipe_fan_coil` |
| Packaged Rooftop Air Conditioner | `hvac_packaged_rooftop_ac` |
| Packaged Rooftop Heat Pump | `hvac_packaged_rooftop_heat_pump` |
| Packaged Rooftop VAV with Hot Water Reheat | `hvac_packaged_rooftop_vav_hw_reheat` |
| VAV with Hot Water Reheat | `hvac_vav_hw_reheat` |
| Warm Air Furnace | `hvac_warm_air_furnace` |
| VRF Terminal Unit | `hvac_vrf` |
| Separate heating + cooling-only PTAC (central gas furnace, electric or hot-water baseboard) | `hvac_heating_with_terminal_cooling` |
| PTAC with hot water coil | `hvac_heating_with_terminal_cooling` |

A Ventilation Only (`hvac_ventilation_only`) or Dedicated Outdoor Air System (`hvac_doas`) configuration can be added on top, but only to a conditioning configuration that builds no air loop: PTAC, PTHP, four-pipe fan coil, VRF, PTAC with hot water coil, or electric or hot-water baseboard with cooling-only PTACs. The rooftop, VAV, warm air furnace and central furnace configurations build air loops, and a separate ventilation loop cannot share zones with an air loop. A `MechanicalVentilation` record that names no separate ventilation equipment, or integrates outdoor air with the conditioning system, does not block when its `LinkedDeliveryIDs` resolve to conditioned deliveries; it is a note. An integrated record doesn't need `LinkedDeliveryIDs`. A `VentilationType` of `Unknown` is read the same way, but that is BOSS policy: a warning note, and a fallback with `--no-allow-approximations`.

Recognized but not yet mapped (always fall back): Packaged Rooftop VAV with Electric Reheat, VAV with Electric Reheat, Water Loop Heat Pump, Ground Source Heat Pump, Chilled Beam, and hydronic radiant systems.

#### Separate heating with cooling-only PTACs

The gem's `hvac_heating_with_terminal_cooling` measure builds heating and cooling-only PTACs together, in zones that have no HVAC. BOSS maps two shapes to it, read from standard BuildingSync elements only.

**A heating-only Delivery and a cooling-only PTAC Delivery** on the same premises, in the same HVACSystem, form one configuration. The heating Delivery sets `heating_source`:

- `central_gas_furnace`: `CentralAirDistribution`, with a natural gas `Furnace` HeatingSource (`HeatingMedium` `Air`). When present, `AirDeliveryType` must be `Central fan`, `TerminalUnit` `CAV terminal box no reheat`, `ReheatSource` `None`, `FurnaceType` `Warm air` or `Other`, `HeatingAndCoolingSystems/ZoningSystemType` `Single zone` or `Multi zone`, and the HeatingSource `Quantity` 1, since the measure builds one shared furnace air loop. `ReheatPlantID` and a `FanBasedDistributionType` must be absent.
- `electric_baseboard`: `ZoneEquipment/Convection` with `ConvectionType` `Perimeter baseboard`, heated by `ElectricResistance` (`PrimaryFuel` `Electricity` and `HeatingMedium` `Air` when present).
- `hot_water_baseboard`: the same baseboard Delivery, heated through `SourceHeatingPlantID` by a plant with `Boiler/BoilerType` `Hot water` (`HeatingMedium` `Hot water` and plant and boiler `Quantity` 1 when present).

The cooling-only Delivery is `ZoneEquipment` with no `Convection`, `Radiant`, `Other` or `FanBasedDistributionType`, and its CoolingSource is a packaged, air-cooled DX unit with `DXSystemType` `Packaged terminal air conditioner (PTAC)` (`PrimaryFuel` `Electricity` and `CoolingMedium` `Air` or `Refrigerant` when present). A baseboard Delivery that also has `Radiant`, `Other` or a `FanBasedDistributionType`, such as a radiant floor or a four-pipe fan coil, is not paired: in both encodings below, the reason names the extra element as "must be absent".

Encoding: every Delivery must reference both a HeatingSource and a CoolingSource, so the heating Delivery references a CoolingSource with `NoCooling`, and the PTAC Delivery a HeatingSource with `NoHeating`. This explicit form is a plain match. A Delivery that omits `CoolingSourceID` or `HeatingSourceID` is also read as heating-only or cooling-only, but that is BOSS policy: a warning note, and missing input that blocks with `--no-allow-approximations`.

Matching:

- Premises are compared after normalization: premises that cover the modeled building (see [Whole-building premises](#whole-building-premises)) count as that Building. For example, a heating delivery linked to a one-building Site pairs with a PTAC linked to its Building. When heating and PTAC deliveries cannot be paired, the reason shows such premises as `<linked premises>, read as Building <ID>`; other pairing hints show only the Building.
- A heating Delivery and a PTAC Delivery on equal premises pair one-to-one. The deliveries left over form one configuration when the heating deliveries share one `heating_source`, both sides serve the same premises in total, and a side with several deliveries splits them into distinct Sections (not the `Whole building` Section), Spaces or ThermalZones. In one HVACSystem, every central furnace configuration must use the same furnace HeatingSource, and every hot-water baseboard configuration the same boiler plant: the measure builds one furnace loop or one boiler loop per call.
- Configurations on overlapping premises block, since two configurations cannot serve the same zones. The reason names the pairs and says to combine the deliveries that serve the same zones, or to link each pair to distinct premises.
- When heating and PTAC deliveries are left over on both sides, they block together, with a reason that names them and their premises. A Delivery left over on one side gets its own result; when that result blocks, the reason also says why it was not paired. (A furnace Delivery with `NoCooling` and `ZoningSystemType` `Single zone` can still match Warm Air Furnace on its own when it also records `AirDeliveryType` `Central fan`, `TerminalUnit` `CAV terminal box no reheat` and `ReheatSource` `None`, which that row requires.) A heating Delivery and a PTAC Delivery in different HVACSystems are not paired. When both HVACSystems are planned and the deliveries serve the same premises, their blocking reasons say to put them in one HVACSystem.

`boiler_fuel` comes from the plant's `PrimaryFuel`, else the HeatingSource's; when both are present they must agree, and every heating Delivery of a configuration must have the same fuel. Supported fuels are `Natural gas`, `Electricity`, `Fuel oil no 1`, `Fuel oil no 2`, and `Propane` or `Liquid propane`. A missing or `Unknown` fuel blocks as missing input (BOSS does not assume natural gas). District steam or hot water, and any unsupported fuel such as `Fuel oil no 5 and no 6`, fall back with a reason that names the fuel.

**A PTAC with hot water coil** is one `ZoneEquipment` Delivery, with no `Convection`, `Radiant`, `Other` or `FanBasedDistributionType`, that references the PTAC CoolingSource and a hot-water boiler HeatingSource as for `hot_water_baseboard`. It maps to `hot_water_ptac_coil`, with the same `boiler_fuel` rules.

The measures-gem [mapping document](https://github.com/BuildingSync/buildingsync-measures-gem/blob/v0.1.1/docs/HVAC_MAPPING_AND_MIGRATION.md) and measure README support these configurations. BOSS treats the explicit form and the hot water coil as plain matches, also with `--no-allow-approximations`, with or without a DOAS where the configuration allows one.

What the baseline builds: the central furnace option builds one constant-volume gas furnace air loop that serves every zone and supplies their outdoor air, plus one cooling-only PTAC without outdoor air in every zone. The baseboard options build a baseboard and a cooling-only PTAC in every zone, with a new boiler loop for hot water, and the PTACs supply the outdoor air unless a DOAS or ventilation-only configuration is also planned. The hot water coil option puts a hot-water coil in each PTAC, on a new boiler loop. A recorded `Quantity` other than 1 on the baseboard HeatingSource or the PTAC CoolingSource is reported as not transferred.

Equipment supplying outdoor air runs first in both heating and cooling order: the ventilating PTAC precedes its baseboard, and the furnace air terminal precedes its cooling-only PTAC. An existing DOAS terminal remains first. This avoids introducing outdoor air after the baseboards have already heated the zone.

With other records:

- DOAS and Ventilation Only: allowed with the baseboard options and the hot water coil. They fall back with the central furnace, whose air loop already supplies the outdoor air of every zone.
- Heat or energy recovery (see [Heat and energy recovery](#heat-and-energy-recovery)): only on the central furnace loop. Link the HRV/ERV to the furnace Delivery only (to every furnace Delivery when several share one furnace). The PTACs take no outdoor air in the model, so recovery linked to a PTAC Delivery falls back with that advice. The baseboard options and the hot water coil build no air loop, so recovery falls back with them.
- An economizer-only Delivery (see [Heat and energy recovery](#heat-and-energy-recovery)) is read as the furnace Delivery's controls only when it has the same source references. Beside an explicit-form furnace it must reference the furnace HeatingSource and the `NoCooling` CoolingSource; one that references only the furnace HeatingSource is not folded and falls back with "Missing Delivery/CoolingSourceID".
- A `MechanicalVentilation` record with no `VentilationType`, or `None`, linked to these deliveries is a non-blocking note, as with every configuration.
- The measure only creates HVAC, so operation `replace` is not supported. `write_baseline_osw` always creates; a planner call with `operation: 'replace'` falls back with a reason that says so.

See `spec/files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml`, which restates the user-defined fields of `spec/files/v2.7.0/Example_NYC_Energy_Efficiency_Report_Property_2.xml` as standard elements in the explicit form, and the generated `l200_electric_baseboard_ptac.xml`, `l200_hot_water_baseboard_ptac.xml` and `l200_ptac_hot_water_coil.xml` beside it.

#### Heat and energy recovery

A heat recovery or energy recovery ventilator (`OtherHVACSystem` with `VentilationType` `Heat recovery ventilator` or `Energy recovery ventilator` and `Integration` `Integrated with central air distribution`) is applied after sizing with ComStock's `upgrade_hvac_exhaust_air_energy_or_heat_recovery`. buildingsync-measures-gem has no measure that adds it, so this is BOSS policy: a warning note, and a fallback with `--no-allow-approximations`. When `Integration` is empty it is inferred as central-air integration if every linked delivery is central air distribution. A zone-equipment delivery that holds only fan-based economizer/reset controls and has the same heating and cooling source references as exactly one central-fan delivery is treated as that delivery's controls (also a policy note). Recovery needs a conditioning configuration that builds an air loop with outdoor air: packaged rooftop AC or heat pump, warm air furnace, the two VAV hot water reheat configurations, or the central furnace with cooling-only PTACs. It must link every delivery whose air loop carries outdoor air, and recovery and conditioning must both serve the modeled Building (see [Whole-building premises](#whole-building-premises)). For the central furnace with cooling-only PTACs, link the furnace delivery only (see [Separate heating with cooling-only PTACs](#separate-heating-with-cooling-only-ptacs)). Recovery cannot be combined with a separate DOAS or ventilation-only configuration.

ComStock initially chooses ERV or HRV from the climate zone. The gem's `modify_existing_heat_recovery` then retunes every heat exchanger, including those installed by the sizing step: for an audited `Heat recovery ventilator`, it sets latent effectiveness to 0 and preserves sensible effectiveness; for an audited `Energy recovery ventilator`, it applies the `comstock_erv` preset, retaining latent recovery in dry climates too. The preset uses sensible effectiveness 0.675/0.702 at 100%/75% flow, and latent effectiveness 0.549/0.612 in heating and 0.495/0.540 in cooling. Mixed HRV and ERV records fall back, and audited effectiveness values are not transferred. ComStock adds no recovery in restaurant building types (BOSS notes that the baseline has no audited recovery) or to air loops that serve only kitchen or dining zones; the modifier retunes existing exchangers but adds none to skipped loops. Stand-alone recovery, recovery on a DOAS or ventilation-only unit, and recovery with any other `Integration` fall back.

#### Whole-building premises

BOSS models the first Building in the first Site of the first Facility, the same element `BuildingSyncReader` reads. A configuration's premises are the whole building when they link that Building; its Site or Facility, when that Site or Facility contains no other Building element; its `Whole building` Section; Sections that cover all of its non-empty Sections; or a Building, Site or Facility link that covers it, together with its own Sections. This holds when the links are pooled across the systems of one configuration. A Delivery without its own `LinkedPremises` takes its HVACSystem's; the plan falls back when neither has any. A DOAS, Ventilation Only or recovery record without its own `LinkedPremises` takes the premises of its linked deliveries, else its HVACSystem's. Any other Building element, even an empty one, stops a Site or Facility link from counting. Other Buildings in the file, including empty ones and ones in other Sites or Facilities, do not affect Section links. `FloorAreas` on a `LinkedBuildingID` are ignored: a Building link is always the whole building. When premises name a building BOSS does not model, the plan falls back before binding. That covers another Building; another Site or Facility (one that does not hold the modeled Building); a Site or Facility that holds more than one Building; an ID the file has no element of that type for; a Section, Space or ThermalZone of another building; and a Building, Site or Facility link in a file with no modeled Building with an ID. The reason names the HVACSystem and the linked ID, and the modeled Building when there is one. These reasons are reported together with the other configuration reasons, but not when a matcher result already blocks (an unsupported configuration or a pairing conflict): that reason is reported first, and the premises are checked once it is resolved.

#### Fallback

BOSS also falls back when:

- any selected `HVACSystem` does not match a supported configuration;
- there is not exactly one conditioning configuration, or there is more than one ventilation configuration;
- ventilation is added to a conditioning configuration that builds an air loop;
- heating-only and cooling-only PTAC deliveries cannot be paired (the reason names them);
- the template is not supported;
- a system's premises cover only part of the modeled building (zones, spaces or some Sections), since the baseline binds topologies to all model zones only;
- a system's premises name a building BOSS does not model (another Building, another Site or Facility, a Site or Facility with more than one Building, an ID not in the file, or a Section, Space or ThermalZone of another building); the reason names the HVACSystem and the linked ID, and the modeled Building when there is one.

On fallback, BOSS uses the `system_type` mapping in the [baseline steps](#baseline-steps-and-the-buildingsync-data-they-read) table with `add_hvac` set to `true`.

## Outputs

The baseline OSW is written under `DIR/baseline/in.osw` (`DIR` is `-o`), with `DIR/baseline/baseline_report.json` beside it. Once its options and output folder are accepted, each `write_baseline_osw` first removes both. On success `write_baseline_osw` prints three lines that name the OSW, say whether the HVAC came from the detailed records or the `create_typical_building_from_model` fallback, and name the report; with `-r`, the run's lines follow.

### baseline/baseline_report.json

Top-level keys: `report_version`; `outcome` (`written` or `failed`); `failure` (only when failed: `stage`, one of `input` (the file is missing or can't be parsed, or the reader's own checks find input missing or unsupported, such as no `OccupancyClassification`, or one BOSS has no building type for), `hvac_plan`, `measure_repos`, `output` (the report itself can't be written, so no `in.osw` is left either; this stage is printed but can't be recorded) or `unexpected`; and `message`); `input` (`path`, `sha256`); `settings` (`standard_version`, `template` when known, `epw_path`, `require_detailed`, `allow_approximations`); and `hvac`, whenever planning ran.

`hvac` has `status` `topology` or `fallback`, `steps` (each with its `measure_dir_name`; `apply_hvac_topology_to_zone_scope` steps also have `topology_measure`, and `topology_arguments_json` when there are measure arguments), `messages` (the fallback reasons) and `notes` (each with `level`, `basis`, `applied` and `text`).

For `spec/files/v2.7.0/l200_hvac/l200_pthp_doas.xml` its `hvac` entry is:

```json
"hvac": {
  "status": "topology",
  "steps": [
    { "measure_dir_name": "apply_hvac_topology_to_zone_scope", "topology_measure": "hvac_pthp" },
    { "measure_dir_name": "apply_hvac_topology_to_zone_scope", "topology_measure": "hvac_doas" },
    { "measure_dir_name": "apply_standard_hvac_sizing_and_efficiency" }
  ],
  "messages": [],
  "notes": []
}
```

### Planning log

While `write_baseline_osw` runs, BOSS logs to standard output. The HVAC decision appears in a planning block, printed before the first measure's populate block (the block BOSS logs as it sets each measure's arguments) in the same style. It has one line per stage reached (checking inputs, excluding proposed systems, matching HVAC records, grouping configurations, checking compatibility, building steps, adding sizing and recovery; a fallback stops at the stage that fell back), the building type and template, each excluded proposed system with the measure that proposes it, each matched record, the notes, and on fallback the reasons inside the stage that stopped the plan. It ends with `planned: detailed HVAC (topology).`, `planned: create_typical HVAC (fallback).`, or, when a stage raises, `planning failed.` after the error. The reader's building-type and template lookups are not logged during planning; they appear in the populate blocks that use them. Policy and approximation notes are warnings, and so are notes about unreferenced sources and plants (basis `unused`); other notes are info. Fallback reasons are info when no HVACSystem is left to plan or the file has only family-level data, which is a typical-HVAC file by design, and warnings otherwise, when detailed records exist but fail a check. No HVACSystem is left to plan when the file has none (`No HVACSystems in the facility.` or `No HVACSystem records.`), or when every one is proposed; then the reason names each one and the measure that proposes it (`No HVACSystem left to plan: HVACSystem-2 (AlternativeSystemReplacement in Measure-1).`). Family-level data includes HVACSystems whose only sources are `NoHeating` or `NoCooling` placeholders; an HVACSystem with other source or plant records but no Delivery or OtherHVACSystem is detailed, so its reason, which names those records, is a warning. Each planned HVAC step then gets its own populate block, after the `set_infiltration_by_ach` block.

### Which HVAC path did a run take?

- On success, the CLI prints `HVAC: detailed records -> hvac_pthp, hvac_doas` (with `(N warning notes)` when there are any) or `HVAC: create_typical fallback (N reasons)`, between the OSW path and the report path.
- The log's [planning block](#planning-log) ends with `planned: detailed HVAC (topology).` or `planned: create_typical HVAC (fallback).`; on fallback the reasons are the lines just above it.
- With `--require-detailed hvac`, a fallback plan still ends the planning block with `planned: create_typical HVAC (fallback).`. The error on stderr after it, and `"outcome": "failed"` with `failure.stage` `hvac_plan` in the report, show that no `in.osw` was written.
- In the `create_typical_building_from_model` populate block, `add_hvac` is `set to 'false' (HVAC from detailed records; see planning block)` or `set to 'true' (fallback; see planning block)`.
- `baseline/baseline_report.json` has `hvac.status` `topology` or `fallback` (see [baseline/baseline_report.json](#baselinebaseline_reportjson)).

To fail instead of falling back, add `--require-detailed hvac` (see [Options](#options) and the [strict CLI example](#example-require-detailed-hvac-no-approximations)).

## Tests

Install the external measures before running any tests. Without them the integration tests and several unit examples fail, and `hrv_step_spec.rb`, `terminal_cooling_step_spec.rb`, two examples in `hvac_step_builder_spec.rb` and one in `shared_plant_topology_spec.rb` are skipped:

```bash
bundle exec rake measures:install_external
```

Run the full suite (unit + all integration simulations):

```bash
bundle exec rake
```

Run only the fast unit tests:

```bash
bundle exec rspec spec/tests/unit
```

Run the quick integration test (2 simulations, neither with detailed HVAC; CI does not use it):

```bash
BOSS_QUICK_TEST=1 bundle exec rspec spec/tests/integration
```

Run one shard of the full integration suite (here shard 0 of 4, as in CI):

```bash
BOSS_SHARD=0 BOSS_SHARDS=4 bundle exec rspec spec/tests/integration
```

Integration simulations write and run the example files listed in `spec/tests/integration/write_and_run_osws_spec.rb`, which don't get detailed HVAC, and, with detailed HVAC, the packaged rooftop heat pump without recovery (`example-smalloffice-level2.xml` and `example-smalloffice-level2-built-2012.xml`) and with recovery (`Example_ASHRAE_L2_Report_l200_erv.xml`, an edited derivative of `Example_ASHRAE_L2_Report.xml`), and every fixture in `spec/files/v2.7.0/l200_hvac`, including `l200_primaryschool_rtu_ac.xml`, whose restroom and kitchen zones have `create_typical_building_from_model` exhaust fans that the topology measures keep. Unit specs plan every generated `l200_*.xml` fixture, with approximations allowed and not, and cover the other cases.

In CI, unit tests run on every pull request. The full integration suite (4 parallel shards) also runs on every pull request, except documentation-only changes (`*.md`, `docs/`, `LICENSE`) or pull requests labeled `skip-integration`. It always runs on pushes to `develop`, tags, nightly, and on manual dispatch.
