{ config, pkgs, lib, ha, ... }:
{

  services.home-assistant.config = {

    "automation manual" = [
      (
        ha.automation "floor1/vacuum.turn_on"
          {
            triggers = [
              (ha.trigger.off_for "binary_sensor.anyone_home" "00:15:00")
            ];
            conditions = [
              (ha.condition.template ''
                {% set last = state_attr(this.entity_id, 'last_triggered') %}
                {{ last is none or last.astimezone().date() < now().date() }}
              '')
            ];
            actions = [
              {
                service = "vacuum.start";                
                target.entity_id = "vacuum.botje_beneden";
              }
            ];
          } 

      )
    ];

  };
}