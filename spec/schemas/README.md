# Schemas for fixture validation

`spec/tests/unit/fixture_schema_validation_spec.rb` validates every fixture under `spec/files/v2.7.0` against these files. They are vendored so the unit job needs no network.

| File                              | Source                                                                                                                         |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| `BuildingSync-2.7.0.xsd`          | `BuildingSync.xsd` at tag `v2.7.0` of [BuildingSync/schema](https://github.com/BuildingSync/schema), unmodified                |
| `GreenBuildingXML_Ver6.01.xsd`    | The gbXML 6.01 schema that `BuildingSync.xsd` imports, from [BuildingSync/gbXML_Schemas](https://github.com/BuildingSync/gbXML_Schemas/releases/tag/v6.01) release v6.01, unmodified |

The spec validates with `OpenStudio::XMLValidator` (libxml2), which cannot follow the `https` `schemaLocation` of the gbXML import. So it writes a copy of the XSD to a temporary directory, with the import pointed at the gbXML file copied next to it. The files here stay unmodified.
