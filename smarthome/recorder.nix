{ config, lib, pkgs, ha, ... }:

{
  services.home-assistant.config = {
    recorder.exclude = {
      domains = [
        "media_player"
      ];
      entities = [
        "sensor.system_network_system_network_router_orange_docsis_channels"
        "sensor.system_network_system_network_router_orange_downstream_power"
        "sensor.system_network_system_network_router_orange_lan_ports"
        "sensor.system_house_pv_last_modbus_success"
      ];
      entity_globs = [
        "sensor.*_mean_1m"
        "sensor.*_min_1m"
        "sensor.*_max_1m"
        "sensor.system_house_pv_meter_*"
        "sensor.system_house_pv_grid_time_of_use_*"
        "sensor.system_house_pv_*_bus_voltage"
        "sensor.system_house_pv_clock_*"
      ];
      event_types = [
        "call_service"
        "entity_registry_updated"
        "component_loaded"
        "service_registered"
        "recorder_5min_statistics_generated"
        "recorder_hourly_statistics_generated"
      ];
    };

  };
}
