{ config, ha, ... }:
let
  authPort = config.services.photoprism-ha-auth.port;
in
{
  services.home-assistant.config = {
    rest_command.photoprism_ha_auth_callback = {
      url = "http://127.0.0.1:${toString authPort}/ha-callback";
      method = "post";
      content_type = "application/json";
      payload = ''{"action": "{{ action }}"}'';
    };

    "automation manual" = [
      (ha.automation "system/photoprism_ha_auth.callback" {
        triggers = [
          {
            platform = "event";
            event_type = "mobile_app_notification_action";
          }
        ];
        conditions = [
          (ha.condition.template ''
            {% set a = trigger.event.data.action | default("") %}
            {{ a.startswith("pp_approve_") or a.startswith("pp_deny_") }}
          '')
        ];
        actions = [
          {
            service = "rest_command.photoprism_ha_auth_callback";
            data = {
              action = "{{ trigger.event.data.action }}";
            };
          }
        ];
        mode = "parallel";
      })
    ];
  };
}
