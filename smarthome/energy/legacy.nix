{ lib, ha, ... }:
let
  allCycles = [ null "hourly" "daily" "weekly" "monthly" "yearly" ];
  sumSuffixes = [ "" "_hourly" "_daily" "_weekly" "_monthly" "_yearly" ];

  mkPeakOffpeakSum = kind: suffix:
    let
      name = "electricity_${kind}${suffix}";
      peak = "sensor.electricity_peak_${kind}${suffix}";
      offpeak = "sensor.electricity_offpeak_${kind}${suffix}";
    in
    {
      inherit name;
      unique_id = name;
      unit_of_measurement = "kWh";
      device_class = "energy";
      state_class = if suffix == "" then "total" else "total_increasing";
      availability = ha.availability [ peak offpeak ];
      state = "{{ (states('${peak}') | float) + (states('${offpeak}') | float) }}";
    };
in
{
  services.home-assistant.config = {
    homeassistant.customize = {
      "sensor.dsmr_reading_electricity_delivered_1".friendly_name = "Electricity High tariff usage";
      "sensor.dsmr_reading_electricity_delivered_2".friendly_name = "Electricity Low tariff usage";
      "sensor.dsmr_reading_electricity_returned_1".friendly_name = "Electricity High tariff returned";
      "sensor.dsmr_reading_electricity_returned_2".friendly_name = "Electricity Low tariff returned";
    };

    utility_meter =
      (ha.utility_meters "gas_delivery" "sensor.dsmr_consumption_gas_delivered" allCycles)
      // (ha.utility_meters "electricity_peak_delivery" "sensor.dsmr_reading_electricity_delivered_1" allCycles)
      // (ha.utility_meters "electricity_offpeak_delivery" "sensor.dsmr_reading_electricity_delivered_2" allCycles)
      // (ha.utility_meters "electricity_peak_return" "sensor.dsmr_reading_electricity_returned_1" allCycles)
      // (ha.utility_meters "electricity_offpeak_return" "sensor.dsmr_reading_electricity_returned_2" allCycles)
      // {
        electricity_peak_return_15m = {
          source = "sensor.dsmr_reading_electricity_returned_1";
          cron = "*/15 * * * *";
        };
        electricity_offpeak_return_15m = {
          source = "sensor.dsmr_reading_electricity_returned_2";
          cron = "*/15 * * * *";
        };
      };

    template = [
      {
        sensor =
          (map (mkPeakOffpeakSum "delivery") sumSuffixes)
          ++ (map (mkPeakOffpeakSum "return") sumSuffixes)
          ++ [
            {
              name = "electricity_grid_consumed_power";
              unique_id = "electricity_grid_consumed_power";
              state = "{{ states('sensor.dsmr_reading_electricity_currently_delivered') | float(0) * 1000 }}";
              unit_of_measurement = "W";
              device_class = "power";
              attributes.workaround = ''{{ now().minute }}'';
              state_class = "measurement";
            }
            {
              name = "electricity_grid_returned_power";
              unique_id = "electricity_grid_returned_power";
              state = "{{ states('sensor.dsmr_reading_electricity_currently_returned') | float(0) * 1000 }}";
              unit_of_measurement = "W";
              device_class = "power";
              attributes.workaround = ''{{ now().minute }}'';
              state_class = "measurement";
            }
            {
              name = "electricity_total_power";
              unique_id = "electricity_total_power";
              state = "{{ states('sensor.system_house_pv_household_load_power') | float(0) }}";
              unit_of_measurement = "W";
              device_class = "power";
              attributes.workaround = ''{{ now().minute }}'';
              state_class = "measurement";
            }
          ];
      }
    ];
  };
}
