# frozen_string_literal: true

# Generates L200 baseline HVAC examples that BaselineHvacPlanner resolves to a topology plan
# (no fallback). Each example is example-smalloffice-level2-built-2012.xml with its HVACSystem
# replaced by one supported configuration; the HVACSystem keeps the original LinkedPremises.
# An example can also override the building's name, occupancy and floor areas (see BUILDINGS).
# Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml (central furnace + cooling-only PTAC)
# is hand-written, not generated.
#
#   ruby spec/files/v2.7.0/l200_hvac/generate.rb

require 'rexml/document'

BASE = File.expand_path('../example-smalloffice-level2-built-2012.xml', __dir__)

def dx(type, condenser: nil, quantity: false)
  cn = condenser ? "<CondenserPlantIDs><CondenserPlantID IDref=\"#{condenser}\"/></CondenserPlantIDs>" : ''
  "<CoolingSourceType><DX><DXSystemType>#{type}</DXSystemType>#{cn}</DX></CoolingSourceType>" \
    "#{quantity ? '<Quantity>1</Quantity>' : ''}"
end

def heat_pump(type, backup)
  "<HeatingSourceType><HeatPump>#{type ? "<HeatPumpType>#{type}</HeatPumpType>" : ''}" \
    "#{backup ? "<HeatPumpBackupSystemFuel>#{backup}</HeatPumpBackupSystemFuel>" : ''}" \
    '<CoolingSourceID IDref="CoolingSource-1"/></HeatPump></HeatingSourceType>'
end

def central_air(terminal, reheat, extra = '')
  '<CentralAirDistribution><AirDeliveryType>Central fan</AirDeliveryType>' \
    "<TerminalUnit>#{terminal}</TerminalUnit><ReheatSource>#{reheat}</ReheatSource>#{extra}</CentralAirDistribution>"
end

def fan_coil(type)
  "<ZoneEquipment><FanBased><FanBasedDistributionType><FanCoil><FanCoilType>#{type}</FanCoilType>" \
    '</FanCoil></FanBasedDistributionType></FanBased></ZoneEquipment>'
end

ELECTRIC_RESISTANCE = '<HeatingSourceType><ElectricResistance/></HeatingSourceType>'
GAS_FURNACE = '<HeatingSourceType><Furnace><FurnaceType>Warm air</FurnaceType></Furnace></HeatingSourceType>' \
              '<HeatingMedium>Air</HeatingMedium><PrimaryFuel>Natural gas</PrimaryFuel>'
HOT_WATER = '<HeatingSourceType><SourceHeatingPlantID IDref="HeatingPlant-1"/></HeatingSourceType>' \
            '<HeatingMedium>Hot water</HeatingMedium>'
CHILLED_WATER = '<CoolingSourceType><CoolingPlantID IDref="CoolingPlant-1"/></CoolingSourceType>' \
                '<CoolingMedium>Chilled water</CoolingMedium><Quantity>1</Quantity>'
NO_HEATING = '<HeatingSourceType><NoHeating/></HeatingSourceType>'
NO_COOLING = '<CoolingSourceType><NoCooling/></CoolingSourceType>'
ZONE_EQUIPMENT = '<ZoneEquipment/>'
BASEBOARD = '<ZoneEquipment><Convection><ConvectionType>Perimeter baseboard</ConvectionType></Convection></ZoneEquipment>'
SINGLE_ZONE_CAV = central_air('CAV terminal box no reheat', 'None')
VAV_HW = central_air('VAV terminal box not fan powered with reheat', 'Heating plant', '<ReheatPlantID IDref="HeatingPlant-1"/>')

BOILER = '<HeatingPlants><HeatingPlant ID="HeatingPlant-1"><Boiler><BoilerType>Hot water</BoilerType></Boiler>' \
         '<PrimaryFuel>Natural gas</PrimaryFuel></HeatingPlant></HeatingPlants>'
CHILLER = '<CoolingPlants><CoolingPlant ID="CoolingPlant-1"><Chiller><ChillerType>Vapor compression</ChillerType>' \
          '<ChillerCompressorDriver>Electric Motor</ChillerCompressorDriver>' \
          '<CondenserPlantIDs><CondenserPlantID IDref="CondenserPlant-Tower"/></CondenserPlantIDs></Chiller></CoolingPlant></CoolingPlants>'
TOWER = '<CondenserPlant ID="CondenserPlant-Tower"><WaterCooled>' \
        '<WaterCooledCondenserType>Cooling tower</WaterCooledCondenserType></WaterCooled></CondenserPlant>'
AIR_CONDENSER = '<CondenserPlant ID="CondenserPlant-Air"><AirCooled/></CondenserPlant>'

# Conditioning configurations, one per DELIVERY_RULES :match row (heat pump backup fuel both ways)
# plus the baseboard heating_with_terminal_cooling pairs. :pair is the DeliveryType of a
# cooling-only delivery: :delivery then heats only (its CoolingSource is NoCooling), and the :pair
# delivery cools only (its HeatingSource is NoHeating). Each delivery references both sources (explicit form).
CONDITIONING = {
  'ptac' => { delivery: '<ZoneEquipment/>', heating: ELECTRIC_RESISTANCE,
              cooling: dx('Packaged terminal air conditioner (PTAC)') },
  'pthp' => { delivery: '<ZoneEquipment/>', heating: heat_pump('Packaged Terminal', 'Electricity'),
              cooling: dx('Packaged terminal heat pump (PTHP)') },
  'rtu_ac' => { delivery: SINGLE_ZONE_CAV, heating: GAS_FURNACE, zoning: 'Single zone',
                cooling: dx('Packaged/unitary direct expansion/RTU') },
  'rtu_hp_electric_backup' => { delivery: SINGLE_ZONE_CAV, heating: heat_pump('Packaged Unitary', 'Electricity'),
                                zoning: 'Single zone', cooling: dx('Packaged/unitary heat pump') },
  'rtu_hp_gas_backup' => { delivery: SINGLE_ZONE_CAV, heating: heat_pump('Packaged Unitary', 'Natural gas'),
                           zoning: 'Single zone', cooling: dx('Packaged/unitary heat pump') },
  'warm_air_furnace' => { delivery: SINGLE_ZONE_CAV, heating: GAS_FURNACE, zoning: 'Single zone', cooling: NO_COOLING },
  'packaged_vav_hw_reheat' => { delivery: VAV_HW, heating: HOT_WATER, zoning: 'Multi zone',
                                cooling: dx('Packaged/unitary direct expansion/RTU', quantity: true), plants: BOILER },
  'vav_hw_reheat' => { delivery: VAV_HW, heating: HOT_WATER, zoning: 'Multi zone', cooling: CHILLED_WATER,
                       plants: BOILER + CHILLER, condensers: TOWER },
  'four_pipe_fan_coil' => { delivery: fan_coil('Fan coil 4 pipe'), heating: HOT_WATER, cooling: CHILLED_WATER,
                            plants: BOILER + CHILLER, condensers: TOWER },
  'vrf' => { delivery: fan_coil('VRF terminal units'), heating: heat_pump(nil, nil),
             cooling: dx('Variable refrigerant flow', condenser: 'CondenserPlant-Air', quantity: true),
             condensers: AIR_CONDENSER },
  'ptac_hot_water_coil' => { delivery: ZONE_EQUIPMENT, heating: HOT_WATER, cooling: dx('Packaged terminal air conditioner (PTAC)'),
                             plants: BOILER },
  'electric_baseboard_ptac' => { delivery: BASEBOARD, heating: ELECTRIC_RESISTANCE, pair: ZONE_EQUIPMENT,
                                 cooling: dx('Packaged terminal air conditioner (PTAC)') },
  'hot_water_baseboard_ptac' => { delivery: BASEBOARD, heating: HOT_WATER, pair: ZONE_EQUIPMENT,
                                  cooling: dx('Packaged terminal air conditioner (PTAC)'), plants: BOILER }
}.freeze

# Building overrides. :name replaces the PremisesName, :occupancy every OccupancyClassification
# and OriginalOccupancyClassification (building and section), and :floor_area every FloorAreaValue.
BUILDINGS = {
  'primary_school' => { name: 'Prototype Primary School in Denver', occupancy: 'Education-Primary',
                        floor_area: '20000.000000' }
}.freeze

# example name => [conditioning, VentilationType or nil, BUILDINGS key or nil]. The planner adds
# ventilation only to configurations that build no air loop (Result#air_loop nil), so not to
# rooftop, furnace or VAV ones.
EXAMPLES = CONDITIONING.keys.to_h { |name| [name, [name, nil]] }.merge(
  'ptac_ventilation_only' => ['ptac', 'Supply only'],
  'pthp_doas' => ['pthp', 'Dedicated outdoor air system'],
  'four_pipe_fan_coil_doas' => ['four_pipe_fan_coil', 'Dedicated outdoor air system'],
  'vrf_doas' => ['vrf', 'Dedicated outdoor air system'],
  'primaryschool_rtu_ac' => ['rtu_ac', nil, 'primary_school']
).freeze

def delivery_xml(id, type, heating, cooling)
  "<Delivery ID=\"#{id}\"><DeliveryType>#{type}</DeliveryType>" \
    "<HeatingSourceID IDref=\"#{heating}\"/><CoolingSourceID IDref=\"#{cooling}\"/></Delivery>"
end

def hvac_system(spec, ventilation, premises)
  heating = "<HeatingSource ID=\"HeatingSource-1\">#{spec[:heating]}</HeatingSource>"
  cooling = "<CoolingSource ID=\"CoolingSource-1\">#{spec[:cooling]}</CoolingSource>"
  if spec[:pair]
    heating += "<HeatingSource ID=\"HeatingSource-None\">#{NO_HEATING}</HeatingSource>"
    cooling += "<CoolingSource ID=\"CoolingSource-None\">#{NO_COOLING}</CoolingSource>"
    delivery = delivery_xml('Delivery-1', spec[:delivery], 'HeatingSource-1', 'CoolingSource-None') +
               delivery_xml('Delivery-2', spec[:pair], 'HeatingSource-None', 'CoolingSource-1')
  else
    delivery = delivery_xml('Delivery-1', spec[:delivery], 'HeatingSource-1', 'CoolingSource-1')
  end
  others = ''
  if ventilation
    heating += "<HeatingSource ID=\"HeatingSource-V\">#{NO_HEATING}</HeatingSource>"
    cooling += "<CoolingSource ID=\"CoolingSource-V\">#{NO_COOLING}</CoolingSource>"
    delivery += delivery_xml('Delivery-V', SINGLE_ZONE_CAV, 'HeatingSource-V', 'CoolingSource-V')
    others = '<OtherHVACSystems><OtherHVACSystem ID="OtherHVACSystem-1"><OtherHVACType><MechanicalVentilation>' \
             "<VentilationType>#{ventilation}</VentilationType></MechanicalVentilation></OtherHVACType>" \
             '<Integration>Stand-alone</Integration>' \
             '<LinkedDeliveryIDs><LinkedDeliveryID IDref="Delivery-V"/></LinkedDeliveryIDs></OtherHVACSystem></OtherHVACSystems>'
  end
  zoning = spec[:zoning] ? "<ZoningSystemType>#{spec[:zoning]}</ZoningSystemType>" : ''
  condensers = spec[:condensers] ? "<CondenserPlants>#{spec[:condensers]}</CondenserPlants>" : ''
  plant_xml = "#{spec[:plants]}#{condensers}"
  plants = plant_xml.empty? ? '' : "<Plants>#{plant_xml}</Plants>"
  "<HVACSystem ID=\"HVACSystem-1\">#{plants}<HeatingAndCoolingSystems>#{zoning}" \
    "<HeatingSources>#{heating}</HeatingSources><CoolingSources>#{cooling}</CoolingSources>" \
    "<Deliveries>#{delivery}</Deliveries></HeatingAndCoolingSystems>#{others}#{premises}</HVACSystem>"
end

def override_building(xml, name: nil, occupancy: nil, floor_area: nil)
  xml = xml.sub(%r{<PremisesName>[^<]*</PremisesName>}, "<PremisesName>#{name}</PremisesName>") if name
  if occupancy
    xml = xml.gsub(%r{<(OccupancyClassification|OriginalOccupancyClassification)>[^<]*</\1>}) do
      "<#{Regexp.last_match(1)}>#{occupancy}</#{Regexp.last_match(1)}>"
    end
  end
  xml = xml.gsub(%r{<FloorAreaValue>[^<]*</FloorAreaValue>}, "<FloorAreaValue>#{floor_area}</FloorAreaValue>") if floor_area
  xml
end

# Indent the generated element to match the base file (HVACSystem sits at 10 spaces).
def pretty(xml, indent)
  doc = REXML::Document.new(xml.gsub(/>\s+</, '><'), attribute_quote: :quote)
  formatter = REXML::Formatters::Pretty.new(2)
  formatter.compact = true
  formatter.width = 1000
  out = +''
  formatter.write(doc.root, out)
  out.gsub("\n", "\n#{' ' * indent}")
end

base = File.read(BASE)
block = base[%r{<HVACSystem ID="HVACSystem-1">.*?</HVACSystem>}m] or abort 'HVACSystem-1 not found'
premises = block[%r{<LinkedPremises>.*?</LinkedPremises>}m] or abort 'LinkedPremises not found'

EXAMPLES.each do |name, (conditioning, ventilation, building)|
  xml = base.sub(block, pretty(hvac_system(CONDITIONING.fetch(conditioning), ventilation, premises), 10))
  xml = override_building(xml, **BUILDINGS.fetch(building)) if building
  File.write(File.join(__dir__, "l200_#{name}.xml"), xml)
  puts "l200_#{name}.xml"
end
