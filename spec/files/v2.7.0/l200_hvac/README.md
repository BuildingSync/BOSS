# L200 baseline HVAC examples

BuildingSync files whose detailed HVAC data maps to a buildingsync-measures-gem topology, so
`BaselineHvacPlanner` builds the L200 baseline HVAC workflow instead of falling back to the L100
generic HVAC workflow (`create_typical_building_from_model` with `add_hvac = true`).

Each generated `l200_*.xml` file is `../example-smalloffice-level2-built-2012.xml` (template
90.1-2013) with its `HVACSystem` replaced by one supported configuration. The new `HVACSystem`
keeps the original `LinkedPremises`, which cover the whole building. An example can also take a
`BUILDINGS` entry, which replaces the building's name, occupancy and floor areas.

`Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml` is hand-written, not generated: it
restates the user-defined HVAC fields of `../Example_NYC_Energy_Efficiency_Report_Property_2.xml`
as standard elements (a central gas furnace delivery and a cooling-only PTAC delivery, in the
explicit `NoCooling` / `NoHeating` form). Its template is DOE Ref Pre-1980. Edit it by hand.

## Regenerating

The `l200_*.xml` files are generated; edit `generate.rb` rather than the XML, then run from the repo root:

```
ruby spec/files/v2.7.0/l200_hvac/generate.rb
```

- `CONDITIONING` defines one conditioning configuration per supported matcher rule
  (`DELIVERY_RULES` rows with status `:match` in `lib/BOSS/hvac_configuration_matcher.rb`), plus the
  electric and hot-water baseboard pairs of `hvac_heating_with_terminal_cooling`. A spec,
  `spec/tests/unit/l200_hvac_fixtures_spec.rb`, checks that every `:match` row and every pair
  variant has a fixture.
- Every fixture under `spec/files/v2.7.0` must validate against BuildingSync 2.7.0;
  `spec/tests/unit/fixture_schema_validation_spec.rb` checks this against the XSDs vendored in
  `spec/schemas`. Element order inside a sequence matters, for example `HeatingMedium` comes
  before `PrimaryFuel` in a `HeatingSource`.
- A `pair:` entry is the `DeliveryType` of a separate cooling-only delivery, written in the
  explicit form, which references both sources: `Delivery-1` heats only (its CoolingSource is
  `CoolingSource-None`, with `NoCooling`), and `Delivery-2` cools only (its HeatingSource is
  `HeatingSource-None`, with `NoHeating`).
- `EXAMPLES` maps each output name to a conditioning configuration plus an optional
  `VentilationType` (`Supply only` or `Dedicated outdoor air system`). Ventilation adds a
  stand-alone `OtherHVACSystem` linked to an unconditioned single-duct CAV delivery.
- The planner adds ventilation only to a configuration that builds no air loop (PTAC, PTHP,
  four-pipe fan coil, VRF, PTAC with hot water coil, and the baseboard pairs), so do not combine
  it with rooftop, furnace, or VAV configurations.
- `BUILDINGS` holds building overrides, named by the third `EXAMPLES` value: `name` replaces
  the `PremisesName`, `occupancy` replaces every `OccupancyClassification` and
  `OriginalOccupancyClassification` (building and section), and `floor_area` replaces every
  `FloorAreaValue`. `primary_school` (`Education-Primary`, 20000 ft2) maps to the PrimarySchool
  building type.

After adding an example, consider adding it to `topology_configs` in
`spec/tests/integration/write_and_run_osws_spec.rb`; each entry adds a full simulation. Every
fixture here is simulated there; the NYC file uses DOE Ref Pre-1980.
`l200_primaryschool_rtu_ac.xml` is marked pending there: the simulation fails because
`create_typical_building_from_model` adds `FanZoneExhaust` to the restroom and kitchen zones, and
the topology measures only create HVAC in zones with no equipment (a buildingsync-measures-gem fix
is planned). The example is reported as a failure if the planner falls back or the run fails with
another error, and also once the measures accept exhaust fans, so remove the pending mark then.

## Coverage

Every plan ends with `apply_standard_hvac_sizing_and_efficiency`.

| Example | Planned topology measures |
|---|---|
| `l200_ptac.xml` | `hvac_ptac` |
| `l200_pthp.xml` | `hvac_pthp` |
| `l200_rtu_ac.xml` | `hvac_packaged_rooftop_ac` |
| `l200_rtu_hp_electric_backup.xml` | `hvac_packaged_rooftop_heat_pump` (electric supplemental heat) |
| `l200_rtu_hp_gas_backup.xml` | `hvac_packaged_rooftop_heat_pump` (natural gas supplemental heat) |
| `l200_warm_air_furnace.xml` | `hvac_warm_air_furnace` |
| `l200_packaged_vav_hw_reheat.xml` | `hvac_packaged_rooftop_vav_hw_reheat` |
| `l200_vav_hw_reheat.xml` | `hvac_vav_hw_reheat` |
| `l200_four_pipe_fan_coil.xml` | `hvac_four_pipe_fan_coil` |
| `l200_vrf.xml` | `hvac_vrf` |
| `l200_ptac_ventilation_only.xml` | `hvac_ptac` + `hvac_ventilation_only` |
| `l200_pthp_doas.xml` | `hvac_pthp` + `hvac_doas` |
| `l200_four_pipe_fan_coil_doas.xml` | `hvac_four_pipe_fan_coil` + `hvac_doas` |
| `l200_vrf_doas.xml` | `hvac_vrf` + `hvac_doas` |
| `l200_ptac_hot_water_coil.xml` | `hvac_heating_with_terminal_cooling` (`hot_water_ptac_coil`, `NaturalGas` boiler) |
| `l200_electric_baseboard_ptac.xml` | `hvac_heating_with_terminal_cooling` (`electric_baseboard`) |
| `l200_hot_water_baseboard_ptac.xml` | `hvac_heating_with_terminal_cooling` (`hot_water_baseboard`, `NaturalGas` boiler) |
| `l200_primaryschool_rtu_ac.xml` (PrimarySchool, 20000 ft2) | `hvac_packaged_rooftop_ac` |
| `Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml` (hand-written, DOE Ref Pre-1980) | `hvac_heating_with_terminal_cooling` (`central_gas_furnace`) |

Not covered: mapping-gap configurations (packaged/built-up VAV with electric reheat, water-loop
heat pump, ground-source heat pump, chilled beam, radiant) always fall back to L100 until their
gaps are resolved.
