# How BOSS uses L100 and L200 audit data

BOSS has no L100 or L200 setting. It reads what the BuildingSync file has and uses the most detailed data it can for each part of the model. One file can therefore give a mix: `Example_San_Francisco_Audit_Report.xml` gives audited windows (L200) with HVAC picked from the building type.

| Part                        | L100 data                                                                             | L200 data                                                                              | Without usable data                    |
| --------------------------- | ------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------- | -------------------------------------- |
| Weather, geometry, template | location, occupancy, floor area, floors, year; aspect ratio and floor height if given | the same                                                                               | most are required                      |
| HVAC                        | `PrincipalHVACSystemType`                                                             | sources, plants, deliveries and other HVAC records that match a supported system       | picked from the building type and size |
| Lighting                    | `InstalledPower`                                                                      | the same                                                                               | template                               |
| Plug loads                  | `WeightedAverageLoad`                                                                 | the same                                                                               | template                               |
| Infiltration                | none                                                                                  | `ACH50` or `ACHnatural`                                                                | template                               |
| Windows                     | none                                                                                  | U-factor or R-value, solar heat gain coefficient (SHGC) and visible transmittance (VT) | template                               |
| Wall and roof insulation    | none                                                                                  | R-values or U-factors, with areas                                                      | template                               |
| Slab insulation, schedules  | none                                                                                  | [not read yet](#not-read-yet)                                                          | template                               |

The template is the standard version BOSS picks from the building's year, such as 90.1-2010.

These are BOSS's own groups. They are close to the ASHRAE Standard 211 L100 and L200 [use cases](https://github.com/BuildingSync/use-cases/tree/main/ASHRAE_211), but not the same, and BOSS doesn't check a file against either one. For lighting, those rules ask for a lamp type at L100 and `InstalledPower` only at L200; BOSS reads `InstalledPower` from any file and doesn't use the lamp type.

### HVAC is one or the other

Most L200 data just turns on its own step. HVAC is different: while BOSS writes the OpenStudio workflow (OSW), its HVAC planner reads `HVACSystems` and picks one of two ways to build the whole building's HVAC ([terms](../README.md#terms)):

- **Detailed HVAC** (L200 data): the template is supported, every existing HVAC record matches a supported configuration, and the matches form one configuration serving the whole modeled building. buildingsync-measures-gem builds that system, sized with the template's efficiencies. An audited heat or energy recovery ventilator (HRV or ERV) is added after sizing.
- **System-type HVAC** (L100 data, or none): anything else. `create_typical_building_from_model` (create_typical below) adds HVAC from the building type and any `PrincipalHVACSystemType`.

Falling back to system-type HVAC is not an error: the write succeeds, and the CLI, log and report say [which HVAC the run used](../README.md#which-hvac-path-did-a-run-take). It doesn't affect the other parts, which still use their L200 data. With [`--require-detailed hvac`](../README.md#options), a fallback fails the write instead.

## The baseline OSW steps

Plain outline: runs for any file, though lighting and plug loads are skipped without usable data. Claret: system-type HVAC. Teal: uses L200 data; infiltration, windows and insulation are skipped without it. Dashed teal: only for an audited HRV or ERV.

```mermaid
flowchart TD
    xml["BuildingSync XML"] --> s1["1 Run period"]
    s1 --> s2["2 Weather"]
    s2 --> s3["3 Geometry"]
    s3 --> plan{{"All nine checks pass?<br/><code>BaselineHvacPlanner#35;plan</code>"}}
    plan -- "No: system-type HVAC" --> a4["4 create_typical + HVAC"]
    plan -- "Yes: detailed HVAC" --> b4["4 create_typical, no HVAC"]
    a4 --> s5["5 Infiltration"]
    b4 --> s5
    s5 -- "detailed HVAC" --> b6["6 Audited HVAC<br/><code>apply_hvac_topology_to_zone_scope</code>"]
    b6 --> b7["7 Sizing and efficiency"]
    b7 -. "audited HRV or ERV" .-> b7a["7a ComStock recovery"]
    b7a -.-> b7b["7b Retune to the audited type"]
    s5 -- "system-type HVAC" --> s8["8 Lighting"]
    b7 --> s8
    b7b -.-> s8
    s8 --> s9["9 Plug loads"]
    s9 --> s10["10 Windows"]
    s10 --> s11["11 Wall and roof insulation"]
    s11 --> s12["12 Report"]

    classDef l100 stroke:#990f3d,stroke-width:3px
    classDef l200 stroke:#0d7680,stroke-width:3px
    classDef opt stroke:#0d7680,stroke-width:3px,stroke-dasharray:6 4
    classDef decision stroke-width:3px
    class a4 l100
    class b4,b6,b7,s5,s10,s11 l200
    class b7a,b7b opt
    class plan decision
```

BOSS models the first Building in the first Site of the first Facility. The [README measure table](../README.md#baseline-steps-and-the-buildingsync-data-they-read) lists every argument and the data it reads.

**Every file, before the HVAC**

- **1 Run period** (`set_run_period`): 4 timesteps per hour, 2019. Reads nothing from the file.
- **2 Weather** (`ChangeBuildingLocation`): `-w`; else City and State (BOSS downloads the weather file (EPW) of the nearest station in the Building Component Library (BCL), so it needs network access); else the climate zone. If BCL has no station within 40 miles of the City, or can't be reached, the write fails rather than use the climate zone. `-w` avoids this.
- **3 Geometry** (`create_bar_from_building_type_ratios`): a bar from `OccupancyClassification`, floor area, floors and year. 9 zones for a 5,500 ft² one-story office.
- **HVAC decision** (`BaselineHvacPlanner#plan`): not an OSW step; see the [nine checks](#nine-checks-decide-the-hvac).

**System-type HVAC**

- **4 Typical building + HVAC** (`create_typical_building_from_model`, `add_hvac = true`): `system_type` from `PrincipalHVACSystemType`, else `Inferred` ([how it picks](#how-system-type-hvac-picks-its-system)). Sizing and efficiencies happen here. Audited HRV and ERV are ignored.

**Detailed HVAC**

- **4 Typical building, no HVAC** (`add_hvac = false`): the same building as with system-type HVAC, without heating or cooling; prototype exhaust fans stay.

**Every file, right after step 4**

- **5 Infiltration** (`set_infiltration_by_ach`, L200 data): the first `AirInfiltrationSystem` that covers the whole building and has a value above 0 in `ACH50` (divided by 20) or `ACHnatural`. Skipped, keeping the template's infiltration, if there is none. The value is a whole-building design rate: the measure spreads it over the zones that have infiltration, and the template's weather coefficients and HVAC schedules still vary it by hour.

**Detailed HVAC, after step 5**

- **6 Audited HVAC** (`apply_hvac_topology_to_zone_scope`): runs the matched measure, such as `hvac_packaged_rooftop_heat_pump`, on `all_model_zones`. A second step adds `hvac_ventilation_only` or `hvac_doas` if the file has one.
  - That includes plenums and zones without a thermostat, which create_typical skips, so they get equipment and outdoor air they don't get with system-type HVAC. The measure's `conditioned_model_zones` scope skips them, but BOSS doesn't use it yet.
- **7 Sizing and efficiency** (`apply_standard_hvac_sizing_and_efficiency`): the HVAC part of create_typical: a sizing run, the template's efficiencies, and infiltration schedules tied to HVAC operation. The rate from step 5 stays.
- **7a Recovery** (ComStock `upgrade_hvac_exhaust_air_energy_or_heat_recovery`): only for an HRV or ERV integrated with central air (BOSS policy: a warning note). Adds recovery to each outdoor-air loop without an exchanger, except loops serving only kitchen or dining zones. Restaurant building types get neither 7a nor 7b, and a warning note.
- **7b Retune** (`modify_existing_heat_recovery`): retunes every exchanger, including any step 7 added, to the audited type. HRV: latent effectiveness 0. ERV: the `comstock_erv` preset, so latent recovery stays in every climate zone.

**Every file, after the HVAC**

- **8 Lighting** (`SetLightingLoadsByLPD`): Σ `InstalledPower` ÷ floor area, without outside lighting or other buildings' lighting. Skipped, keeping the template's lighting power density (LPD), if no LightingSystem is left, one lacks `InstalledPower`, the sum is 0, or the result is above 50 W/ft².
- **9 Plug loads** (`set_electric_equipment_loads_by_epd`): `WeightedAverageLoad` (already W/ft²), area-weighted by premises. Warns above 10 W/ft². Skipped, keeping the template's equipment power density (EPD), if no PlugLoad is left, a value isn't numeric or a floor area needed to weight them is missing, the PlugLoads are known to cover less than half of the building ([`L100_Audit-1.0.0.xml`](../spec/files/v2.7.0/L100_Audit-1.0.0.xml) covers 123 of 5,502 ft²), or the result is 0 or above 50 W/ft². Also deletes space-level equipment, including create_typical's elevators in buildings with 2+ floors.
- **10 Windows** (`replace_baseline_windows`, L200 data): U-factor (or 1 ÷ R-value), SHGC and VT of the first Window that has them (other buildings' windows are left out), applied to every window. The measure's window type is only a label, so BOSS sends the closest name it accepts. Skipped if no Window has all three, with a U-factor above 0, and SHGC and VT between 0 and 1. Window area stays the template's.
- **11 Wall and roof insulation** (`modify_envelope_insulation`, L200 data): the average R-value or U-factor of the WallSystems and RoofSystems, weighted by the `WallArea` and `RoofArea` on the Sections that link them, set on every exterior wall and roof by changing (or adding) the insulation layer. Walls and roof are handled separately: each keeps the template's insulation if the file gives no areas for it, or if neither R-values nor U-factors cover at least half of its area (BOSS doesn't mix the two). Skipped if neither can be set. Slabs are not read.
- **12 Report** (`openstudio_results`). Simulate with `-r` or `boss run_osw`.

Steps 5 and 8 to 11 leave out proposed systems, but keep ones a `Completed`, `MV` or `Verified` Measure names and ones modified in place. The HVAC decision's rule is broader ([check 3](#nine-checks-decide-the-hvac)).

An OSW with system-type HVAC has 10 steps. With detailed HVAC it has 12, 13 with ventilation, or 14 with recovery (never both). A skipped step stays in the OSW with `__SKIP__ = true`.

Either way, the sizing run that sets efficiencies and the VAV minimum flows and outdoor air comes before steps 8 to 11, so it uses the template's lighting, plug loads, windows and insulation. With detailed HVAC it uses the audited infiltration; with system-type HVAC it is part of step 4, so it uses the template's. Capacities and other airflows stay autosized, so the simulation sizes them again with all the audited values.

## What the HVAC data looks like

The records in `HVACSystems` are what make detailed HVAC possible, though the template or a Measure that proposes those systems can still rule it out ([nine checks](#nine-checks-decide-the-hvac)). BOSS reads the rest of the file the same way for both. These excerpts come from minimal files that validate against BuildingSync 2.7.0.

```xml
<!-- Every file: the building -->
<Building ID="Building-1">
  <!-- required: one of -w, City + State, or this -->
  <ClimateZoneType><ASHRAE><ClimateZone>5B</ClimateZone></ASHRAE></ClimateZoneType>
  <!-- required here or on a Section -->
  <OccupancyClassification>Office</OccupancyClassification>
  <FloorsAboveGrade>1</FloorsAboveGrade>
  <!-- required, ft² -->
  <FloorAreas><FloorArea>
    <FloorAreaType>Gross</FloorAreaType><FloorAreaValue>5500</FloorAreaValue>
  </FloorArea></FloorAreas>
  <!-- required, or YearOfLastMajorRemodel, which wins: 2012 → 90.1-2010 -->
  <YearOfConstruction>2012</YearOfConstruction>
</Building>
```

A missing or unsupported `OccupancyClassification` stops the write with a one-line error; for an unsupported one, it lists those BOSS supports. A missing weather source, floor area or year fails with a Ruby backtrace ([exit status and errors](../README.md#exit-status-and-errors)).

### System-type HVAC: a type name, or nothing

```xml
<HVACSystems>
  <HVACSystem ID="HVACSystem-1">
    <PrincipalHVACSystemType>Packaged Rooftop Air Conditioner</PrincipalHVACSystemType>
  </HVACSystem>
</HVACSystems>
<!-- falls back: "Only family-level data".
     add_hvac=true, system_type="PSZ-AC with gas unit heaters".
     Without HVACSystems: system_type="Inferred". -->
```

### Detailed HVAC: sources, a delivery, premises

```xml
<HVACSystem ID="HVACSystem-1">
  <HeatingAndCoolingSystems>
    <ZoningSystemType>Single zone</ZoningSystemType>
    <HeatingSources><HeatingSource ID="HS-1">
      <HeatingSourceType><Furnace>
        <FurnaceType>Warm air</FurnaceType>
      </Furnace></HeatingSourceType>
      <HeatingMedium>Air</HeatingMedium>
      <PrimaryFuel>Natural gas</PrimaryFuel>
    </HeatingSource></HeatingSources>
    <CoolingSources><CoolingSource ID="CS-1">
      <CoolingSourceType><DX>
        <DXSystemType>Packaged/unitary direct expansion/RTU</DXSystemType>
      </DX></CoolingSourceType>
    </CoolingSource></CoolingSources>
    <Deliveries><Delivery ID="D-1">
      <DeliveryType><CentralAirDistribution>
        <AirDeliveryType>Central fan</AirDeliveryType>
        <TerminalUnit>CAV terminal box no reheat</TerminalUnit>
        <ReheatSource>None</ReheatSource>
      </CentralAirDistribution></DeliveryType>
      <HeatingSourceID IDref="HS-1"/>
      <CoolingSourceID IDref="CS-1"/>
    </Delivery></Deliveries>
  </HeatingAndCoolingSystems>
  <LinkedPremises><Building>
    <LinkedBuildingID IDref="Building-1"/>
  </Building></LinkedPremises>
</HVACSystem>
<!-- passes every check: add_hvac=false, then
     apply_hvac_topology_to_zone_scope(hvac_packaged_rooftop_ac),
     then sizing and efficiency -->
```

The rooftop-AC rule requires all of this except the optional `FurnaceType`. Sources and deliveries must be in the same HVACSystem. A unique heating, cooling or condenser plant can be referenced across retained HVACSystems serving the modeled building. That includes reheat and chiller-to-condenser links. Any `PrincipalHVACSystemType` is ignored for detailed HVAC.

BOSS doesn't take efficiencies, capacities, unit counts, recovery effectiveness, thermostats or water heating from the file, nor yet schedules or slab R or U ([not read yet](#not-read-yet)).

## Nine checks decide the HVAC

Any failure gives the whole building system-type HVAC; one unmatched HVAC record anywhere is enough. Reasons go to the [planning log](../README.md#planning-log) and the [report's](../README.md#baselinebaseline_reportjson) `hvac.messages`: INFO for nothing to plan or only a `PrincipalHVACSystemType` (family-level data), WARN when detailed records fail.

Notes (integrated outdoor air, Unknown ventilation, HRV or ERV, unreferenced sources) don't fail a check; `--no-allow-approximations` turns the policy ones, such as Unknown ventilation and HRV or ERV, into failures at check 4; unreferenced sources stay a warning.

1. **Is there a `Systems/HVACSystems` element?** `No HVACSystems in the facility.`
2. **Is the template supported?** The default year mapping always gives one. `-v CaliforniaTitle24` gives DEER templates, so it always gets system-type HVAC.
3. **Is any HVACSystem left after dropping proposed ones?** An HVACSystem that a Measure names as `AlternativeSystemReplacement`, `AlternativeSystemAdded` or `ModifiedSystem` is dropped, whatever the Measure's `ImplementationStatus`. A proposed Delivery or OtherHVACSystem inside a planned HVACSystem fails, so keep proposed records in their own HVACSystem. A system cannot borrow a proposed plant. Local sources and plants are not individually filtered.
4. **Does every record match a supported rule or carry only a note?** Fails on only `PrincipalHVACSystemType` (`Only family-level data…`, as in `L100_Audit-1.0.0` and `example-smalloffice-level1`), a Delivery with no `LinkedPremises` on it or its HVACSystem, a mapping gap, an unsupported type, a conflict, or PTAC heating-only and cooling-only deliveries that can't pair. Values must match the 2.7.0 enumerations exactly (`Single zone`, not `single zone`). BOSS doesn't validate the file; use the BuildingSync validator first.
5. **One conditioning configuration?** Equal measures and arguments can combine only when their water plants and shared air system agree. Per-zone packaged DX equipment can have independent air-cooled condensers. Different boilers, chillers, towers or VAV air systems must not collapse into a single call. `Expected one conditioning configuration, found N; zone-level binding is not supported.`
6. **At most one ventilation configuration?** `Expected at most one ventilation configuration, found N.`
7. **Is any ventilation configuration paired with conditioning that builds no air loop?** That is PTAC, PTHP, four-pipe fan coil, VRF, PTAC with hot-water coil, or baseboard with cooling-only PTACs.
8. **HRV or ERV only on the conditioning's air loop?** It needs an air loop with outdoor air (rooftop AC or heat pump, warm-air furnace, either VAV reheat, or central furnace with cooling-only PTACs), links to every such delivery, no separate ventilation, and no HRV and ERV mix ([README](../README.md#heat-and-energy-recovery)).
9. **Are the premises the whole modeled building?** A link to another Building, Site or Facility fails with checks 5–8. A link to only part of the modeled building (some Sections, Spaces or ThermalZones) fails last, when the step is built ([README](../README.md#whole-building-premises)).

**All pass: detailed HVAC.** Examples: `example-smalloffice-level2`, `…-level2-built-2012`, `l200_ptac`, `l200_pthp_doas`, `l200_ptac_ventilation_only`, `l200_vav_hw_reheat`, `l200_primaryschool_rtu_ac`, `Example_ASHRAE_L2_Report_l200_erv`, `…NYC…Property_2_l200`.

### Supported configurations

The [README](../README.md#supported-configurations) lists the supported configurations, their measures and add-ons, and the systems that always get system-type HVAC. Two more limits:

- The four-pipe fan coil and both hot-water reheat configurations need a natural gas boiler. The fan coil and VAV with Hot Water Reheat also need an electric chiller with a cooling tower; an air-cooled chiller falls back.
- With electric or hot-water baseboard and no ventilation add-on, the PTACs bring in outdoor air but the baseboard isn't sized for it. Zones can have unmet heating hours on the coldest days and after setback ([buildingsync-measures-gem#19](https://github.com/BuildingSync/buildingsync-measures-gem/issues/19)).

## Inside a zone: two comparisons

Each pair compares a file with only L100 data and a file with L200 data for every part BOSS reads. The drawings show the HVAC. Detailed HVAC changes the backup heat in the first, and adds outdoor air in the second. The infiltration, lighting, window and insulation steps also run only for the L200 files, since the L100 files have no data for them. In the second pair, so does the plug load step, because the L100 file's PlugLoad covers too little of the building.

### The example small office at Level 1 and at Level 2

[`example-smalloffice-level1.xml`](../spec/files/v2.7.0/example-smalloffice-level1.xml) vs [`example-smalloffice-level2.xml`](../spec/files/v2.7.0/example-smalloffice-level2.xml): same 5,500 ft² office, 9 zones. Year (2006 vs 2000) and city (Missoula vs Denver) differ, so template and weather do too.

| L100: `system_type = "PSZ-HP"` | L200: `hvac_packaged_rooftop_heat_pump` |
| --- | --- |
| <img src="L100-and-L200-paths/small-office-l100.svg" width="400" alt="L100 small office: each of 9 zones gets a single-zone packaged heat pump with an electric backup coil"> | <img src="L100-and-L200-paths/small-office-l200.svg" width="400" alt="L200 small office: each of 9 zones gets a single-zone packaged heat pump with a natural gas backup coil taken from the audit"> |

- **L100**: 5 HVACSystems with only "Packaged Rooftop Heat Pump". create_typical's "PSZ-HP" always uses electric backup: 9 `Coil:Heating:Electric`.
- **L200**: 5 detailed sets in one HVACSystem merge into one configuration. `HeatPumpBackupSystemFuel` "Natural gas" gives `supplemental_heating_fuel: NaturalGas`: 9 `Coil:Heating:Gas`.

### Two PTAC buildings, one at L100 and one at L200

[`L100_Audit-1.0.0.xml`](../spec/files/v2.7.0/L100_Audit-1.0.0.xml) (Rome, GA, 2 floors above and 2 below, 4 zones, 90.1-2013) and [`l200_hvac/l200_ptac_ventilation_only.xml`](../spec/files/v2.7.0/l200_hvac/l200_ptac_ventilation_only.xml) (Denver, 1 floor, 9 zones, 90.1-2010).

| L100: `system_type = "PTAC with gas coil"` | L200: `hvac_ptac` + `hvac_ventilation_only` |
| --- | --- |
| <img src="L100-and-L200-paths/ptac-l100.svg" width="400" alt="L100 PTAC: each zone has a PTAC with a gas heating coil and no outdoor air; there is no air loop"> | <img src="L100-and-L200-paths/ptac-l200.svg" width="400" alt="L200 PTAC: each zone has an electric PTAC with outdoor air set to zero, and a separate ventilation-only air loop delivers untempered outdoor air to every zone"> |

- **L100**: only "Packaged Terminal Air Conditioner". openstudio-standards' "PTAC with gas coil" turns off PTAC ventilation, and with no air loop, infiltration runs on its HVAC-off schedule all year.
- **L200**: an electric-heat PTAC delivery, plus a "Supply only" ventilation record linked to its own (required) CAV delivery with NoHeating and NoCooling. `hvac_ventilation_only` zeroes the PTACs' outdoor air and supplies it through its own loop. `hvac_ptac` matches electric heat only; a hot-water coil maps to `hvac_heating_with_terminal_cooling`, and a gas PTAC falls back.

## How system-type HVAC picks its system

BOSS uses the first `PrincipalHVACSystemType`, in document order and including proposed HVACSystems, that maps to a create_typical system, and logs each one it skips. A DOAS then a PTHP gives `PTHP`. [`systems_map.rb`](../lib/BOSS/buildingsync_reader/systems_map.rb) holds the map:

| `PrincipalHVACSystemType`                                           | create_typical `system_type`       |
| ------------------------------------------------------------------- | ---------------------------------- |
| Packaged Terminal Air Conditioner                                   | `PTAC with gas coil`               |
| Packaged Rooftop Air Conditioner                                    | `PSZ-AC with gas unit heaters`     |
| Packaged Rooftop Heat Pump                                          | `PSZ-HP`                           |
| …and 10 more named systems (PTHP, fan coil, VAV, VRF, WLHP, GSHP…)  |                                    |
| Unknown, Ventilation Only, Dedicated Outdoor Air System, Chilled Beam, Other | skipped                   |

With no type that maps, `system_type` is `Inferred` and openstudio-standards picks one per occupancy group, with gas heat and electric cooling:

| Building                                     | Inferred system |
| -------------------------------------------- | --------------- |
| Non-residential, ≤ 3 floors and ≤ 75,000 ft² | `PSZ-AC`        |
| 4–5 floors, or over 75,000 up to 150,000 ft² | `PVAV Reheat`   |
| ≥ 6 floors, or over 150,000 ft²              | `VAV Reheat`    |
| Residential                                  | `PTAC`          |

PVAV and VAV put secondary zones on PSZ-AC. Basements count as floors: L100_Audit's 2 + 2 floors would infer PVAV Reheat.

## Where to look in the code

Key: teal, main path to detailed HVAC; dashed claret, fallback; indigo, calls to the matcher and step builder; dotted indigo, rules and premises input; dashed teal box, step only when audited. In the planner lane, step 1 is matching and step 2 is step building, not OSW steps.

![Code path for detailed HVAC: bin/boss calls Boss.write_baseline_osw, which reads the file through BuildingSyncReader and calls BaselineHvacPlanner#plan. The plan runs in stages, calling HvacConfigurationMatcher#match and HvacStepBuilder#build, with PremisesScope deciding which links count as the modeled Building. Five stages can fall back to create_typical HVAC. OSWArgPopulator fills the steps, and BOSS writes in.osw and baseline_report.json.](L100-and-L200-paths/code-path.svg)

This drawing covers the HVAC. The other L200 steps (infiltration, windows and insulation) each have one `populate_…` method in `OSWArgPopulator`, which reads the file through `BuildingSyncReader`.

Five planner stages (`check_inputs`, `exclude_proposed`, `check_matches`, `check_compatibility`, `build_steps`) can end in a fallback; the stages are not the nine checks. The topology measure itself (here `hvac_ptac`) runs only when OpenStudio runs the workflow.

| Piece                               | File                                                                                  | Does                                                                   |
| ----------------------------------- | ------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| `BOSS::CLI`                         | [`lib/boss_cli.rb`](../lib/boss_cli.rb)                                               | options, the HVAC line, exit status                                    |
| `Boss.write_baseline_osw`           | [`lib/BOSS/boss.rb`](../lib/BOSS/boss.rb)                                             | reads, plans, writes `in.osw` and the report                           |
| `BuildingSyncReader`                | [`lib/BOSS/buildingsync_reader/`](../lib/BOSS/buildingsync_reader/)                   | reads the file: HVAC, loads, envelope, template, building type          |
| `BaselineHvacPlanner#plan`          | [`lib/BOSS/baseline_hvac_planner.rb`](../lib/BOSS/baseline_hvac_planner.rb)           | returns a Plan: `topology` or `fallback`, steps, reasons, notes        |
| `HvacConfigurationMatcher#match`    | [`lib/BOSS/hvac_configuration_matcher.rb`](../lib/BOSS/hvac_configuration_matcher.rb) | matches each record, or gives the reason                               |
| `PremisesScope`                     | [`lib/BOSS/premises_scope.rb`](../lib/BOSS/premises_scope.rb)                         | decides which premises count as the modeled Building                   |
| `HvacStepBuilder#build`             | [`lib/BOSS/hvac_step_builder.rb`](../lib/BOSS/hvac_step_builder.rb)                   | turns a configuration into an `apply_hvac_topology_to_zone_scope` step |
| `OSWArgPopulator`                   | [`lib/BOSS/osw_arg_populator.rb`](../lib/BOSS/osw_arg_populator.rb)                   | fills in step arguments                                                |
| `BaselineReport`                    | [`lib/BOSS/baseline_report.rb`](../lib/BOSS/baseline_report.rb)                       | writes `baseline/baseline_report.json`                                 |
| `apply_hvac_topology_to_zone_scope` | buildingsync-measures-gem `lib/measures/`                                             | runs the named topology measure on the model zones                     |

The [overview flowchart](L200-baseline-HVAC-flowcharts/l200_flow_0_overview.svg) (from the [`.mmd`](L200-baseline-HVAC-flowcharts/l200_flow_0_overview.mmd) beside it) shows the same HVAC decision at a higher level.

## Not read yet

BOSS keeps the template's values for these, whatever the file has:

- **Slab R or U**: BOSS doesn't read `FoundationSystem`, and `modify_envelope_insulation` changes only floors exposed to outdoor air, not slabs on the ground.
- **Schedules**: buildingsync-measures-gem has `modify_schedules`, but BOSS has no step for it.

`--require-detailed` accepts only `hvac`. To see whether infiltration or insulation was skipped, look for `__SKIP__` in the OSW.

---

Describes BOSS 0.2.0. Measure sources: buildingsync-measures-gem `v0.1.1`, ComStock `393de7b`, openstudio-model-articulation 0.12.2, openstudio-common-measures 0.12.3, openstudio-standards 0.8.2. Zone-comparison model details come from earlier runs with openstudio-standards 0.8.2 (OpenStudio 3.11.0 for the small office), or 0.8.5 and gem `57eec35` for the L200 PTAC file, whose measures behave the same at `v0.1.1`.
