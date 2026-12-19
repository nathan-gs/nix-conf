{ config, pkgs, channels, nixpkgs-unstable, lib, ... }:
{

  imports = [
    "${channels.nixpkgs-unstable}/nixos/modules/services/home-automation/home-assistant.nix"
  ];
  disabledModules = [
    "services/home-automation/home-assistant.nix"
  ];

  _module.args.ha = import ../../lib/ha.nix { lib = lib; };

  environment.systemPackages = [ pkgs.nixpkgs-unstable.home-assistant-cli ];

  # 1400: Sonos event callback. 8123 stays loopback-only (proxied via nginx).
  networking.firewall.allowedTCPPorts = [ 1400 ];

  # solis_modbus talks to the inverter over a USB-RS485 adapter (dialout-owned tty).
  users.users.hass.extraGroups = [ "dialout" ];

  # Stable name for that adapter, matched on VID:PID (the only FT232R on nhtpc)
  # instead of its serial. On 2026-12-04 it re-enumerated with its EEPROM
  # strings gone ("USB <-> Serial", no SerialNumber), so the old
  # /dev/serial/by-id/usb-FTDI_FT232R_USB_UART_BG03O7M9-if00-port0 path vanished
  # and the integration lost the inverter although the RS485 link still worked.
  # Point the solis_modbus config entry at /dev/solis-rs485.
  services.udev.extraRules = ''
    SUBSYSTEM=="tty", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6001", SYMLINK+="solis-rs485"
  '';

  # Internal-only (LAN/WireGuard) using the shared wildcard cert (services/network/nginx.nix).
  services.nginx.internalProxies.ha = {
    port = 8123;
    websockets = true;
    locationExtraConfig = "proxy_pass_header Authorization;";
  };

  environment.etc."fail2ban/filter.d/home-assistant.conf".source = ../network/fail2ban/home-assistant.conf;

  services.fail2ban.jails = {
    home-assistant = {
      filter = "home-assistant";
      enabled = true;
    };
  };


  services.home-assistant = {
    enable  = true;

    package = pkgs.nixpkgs-unstable.home-assistant;

    configWritable = false;
    config = {
      default_config = {};
      backup = {};
      homeassistant = {
        name = "SXW";
        latitude = config.secrets.home-assistant.latitude;
        longitude = config.secrets.home-assistant.longitude;
        unit_system = "metric";            
        time_zone = "Europe/Brussels";
        country = "BE";
        #packages = "!include_dir_named packages";
        external_url = "https://ha.wg.nathan.gs";
        internal_url = "https://ha.l.nathan.gs";
      };
      mqtt = {};
      lovelace = {
        # resource_mode is yaml, so only this list is loaded — the storage-mode
        # resource that customLovelaceModules registers is ignored. Point at the
        # Nix-managed copy (same package as customLovelaceModules below) instead of
        # the old hand-copied /local/apexcharts-card.js 2.0.4, which predates
        # grid_options and so broke every apexcharts card in a sections view.
        # The version query busts the browser cache on each upgrade.
        resources = [
          {
            url = "/local/nixos-lovelace-modules/apexcharts-card.js?v=${pkgs.nixpkgs-unstable.home-assistant-custom-lovelace-modules.apexcharts-card.version}";
            type = "module";
          }
          {
            url = "/local/fan-mode-button-row.js";
            type = "module";
          }
          {
            url = "/local/auto-entities.js";
            type = "module";
          }
          {
            url = "/local/map-card.js";
            type = "module";
          }
        ];
      };
      "automation ui" = "!include automations.yaml";
      recorder = {
        db_url = "mysql://hass:${config.secrets.mariadb.hass}@localhost/hass?unix_socket=/run/mysqld/mysqld.sock&charset=utf8mb4";
        purge_keep_days = 3650;
        auto_purge = false;
        auto_repack = true;
      };
    };

    #lovelaceConfig = {};
        
    extraComponents = [
      "api"
      "apple_tv"
      "application_credentials"
      "auth"
      "backup"
      "bayesian"
      "bluetooth"      
      "buienradar"
      "camera"
      "command_line"
      "conversation"
      "default_config"
      "dsmr"
      "ebusd"
      "esphome"
      "ffmpeg"      
      "forecast_solar"
      "fritz"
      "homekit_controller"
      "homekit"
      "http"
      "ibeacon"
      "lawn_mower"
      "met"
      "mqtt"
      "my"            
      "openweathermap"
      "ohme"
      "ping"
      "plex"
      "proximity"
      "radio_browser"
      "scrape"
      "sensor"
      "smartthings"
      "sonos"
      "spotify"
      "sun"
      "switchbot"
      "switchbot_cloud"
      "tasmota"
      "template"
      "utility_meter"
      "vacuum"
      "valve"
      "zha"
    ];

    extraPackages = ps: with ps; [
      mysqlclient
      aiohomekit
      aiohttp
      aiohttp-fast-zlib      
      bellows
      croniter
      isal
      getmac
      hap-python
      pyipp
      pyotp
      pyqrcode
      #(ps.callPackage ../pkgs/python/pyswitchbot.nix {})
      pyswitchbot
      soco
      #spotipy
      universal-silabs-flasher
      zha-quirks
      zigpy-deconz
      zigpy-xbee
      zigpy-zigate
      zigpy-znp
    ];

    customComponents = with pkgs.nixpkgs-unstable.home-assistant-custom-components; [
      (pkgs.nixpkgs-unstable.callPackage ../../pkgs/home-assistant/custom_components/solis-modbus.nix { pkgs = pkgs.nixpkgs-unstable; })
      (pkgs.nixpkgs-unstable.callPackage ../../pkgs/home-assistant/custom_components/hon.nix { pkgs = pkgs.nixpkgs-unstable; })
      (pkgs.nixpkgs-unstable.callPackage ../../pkgs/home-assistant/custom_components/electrolux-status.nix { pkgs = pkgs.nixpkgs-unstable; })
      (pkgs.nixpkgs-unstable.callPackage ../../pkgs/home-assistant/custom_components/powercalc.nix { pkgs = pkgs.nixpkgs-unstable; })
      (pkgs.nixpkgs-unstable.callPackage ../../pkgs/home-assistant/custom_components/afvalbeheer.nix { pkgs = pkgs.nixpkgs-unstable; })
      #(pkgs.callPackage ../../pkgs/home-assistant/custom_components/volvo-cars.nix {})
      pkgs.nixpkgs-unstable.home-assistant-custom-components.tuya_local
      (pkgs.nixpkgs-unstable.callPackage ../../pkgs/home-assistant/custom_components/audiconnect.nix { beautifulsoup4 = pkgs.nixpkgs-unstable.python314Packages.beautifulsoup4; })
      (pkgs.nixpkgs-unstable.callPackage ../../pkgs/home-assistant/custom_components/technicolor-cga.nix { pkgs = pkgs.nixpkgs-unstable; })
      (pkgs.nixpkgs-unstable.callPackage ../../pkgs/home-assistant/custom_components/vag-eu-data-act.nix { })
    ];

    customLovelaceModules = with pkgs.nixpkgs-unstable.home-assistant-custom-lovelace-modules; [
      apexcharts-card
    ];
  };

  # A configuration change must *restart* HA, not "reload" it.
  #
  # The upstream module lists the rendered configuration.yaml as a
  # reloadTrigger, so a switch that only changed the config sends HA a SIGHUP
  # via ExecReload. But HA has no in-process reload of its YAML: its SIGHUP
  # handler (helpers/signal.py) calls async_stop(RESTART_EXIT_CODE) — it exits
  # with status 100 and relies on RestartForceExitStatus=100 to be started
  # again. Usually that works and HA is back 15–20 s later. Occasionally the
  # shutdown drags on (seen 2026-11-22: two minutes, with the stop stages'
  # timeouts frozen by an integration) and the process ends with status 0
  # instead. systemd reads a 0 as "stopped on purpose" and leaves HA down
  # until someone notices.
  #
  # Mirroring the reload triggers into restartTriggers makes the unit file
  # itself change whenever the config does, and switch-to-configuration then
  # does an explicit stop + start. Same outcome as a successful SIGHUP, but
  # systemd owns both halves and the exit code no longer matters.
  systemd.services.home-assistant = {
    restartTriggers = config.systemd.services.home-assistant.reloadTriggers;
    # HA's own stop stages add up to 210 s in the worst case
    # (core.py *_SHUTDOWN_TIMEOUT); the 90 s default would SIGKILL a slow
    # shutdown like today's mid-way through the recorder's final writes.
    serviceConfig.TimeoutStopSec = "4min";
  };

  systemd.services.home-assistant-backup = {
    description = "home-assistant-backup"; 
    path = [ pkgs.gnutar pkgs.gzip ];
    unitConfig = {
      RequiresMountsFor = "/media/documents";
    };
    script = ''
      mkdir -pm 0775 /media/documents/nathan/onedrive_nathan_personal/backup/
      target='/media/documents/nathan/onedrive_nathan_personal/backup/'
      
      tar \
        --exclude automations.yaml \
        --exclude backups \
        --exclude blueprints \
        --exclude configuration.yaml \
        --exclude custom_components \
        --exclude 'home-assistant_v2*' \
        --exclude ui-lovelace.yaml \
        --exclude home-assistant.log* \
        --exclude www \
        -czf \
        /tmp/hass.tar.gz \
        -C /var/lib \
        hass
      
      chown nathan /tmp/hass.tar.gz
      mv /tmp/hass.tar.gz "$target/hass.tar.gz"
      '';

    startAt = "*-*-* 03:42:00";
  };

  systemd.services.home-assistant-states-cleanup = {
    description = "home-assistant-states-cleanup"; 
    path = [ pkgs.mariadb ];
    unitConfig = {
      RequiresMountsFor = "/media/documents";
    };
    environment = {
      DB_USER="hass";
      DB_PASS=config.secrets.mariadb.hass;
      DB_NAME="hass";
    };
    script = ''
      # Batched SQL cleanup to avoid long table locks that stall HA state inserts
      SQL_QUERIES=$(cat << 'EOF'
      SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;
      DELIMITER //

      BEGIN NOT ATOMIC
        DECLARE v_pos BIGINT DEFAULT 1;
        DECLARE v_max BIGINT DEFAULT 0;
        DECLARE v_deleted BIGINT DEFAULT 0;

        -- Collect candidate state_ids in a read-only pass (no write locks on states)
        CREATE TEMPORARY TABLE tmp_del_states (
          seq BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
          state_id BIGINT NOT NULL,
          attributes_id BIGINT NULL,
          KEY idx_attr (attributes_id)
        ) ENGINE=InnoDB;

        INSERT INTO tmp_del_states (state_id, attributes_id)
        SELECT s.state_id, s.attributes_id
        FROM states_meta sm
        INNER JOIN states s ON s.metadata_id = sm.metadata_id
        LEFT JOIN state_attributes sa ON s.attributes_id = sa.attributes_id
        WHERE s.last_updated_ts < UNIX_TIMESTAMP(DATE_SUB(NOW(), INTERVAL 10 DAY))
          AND (sa.shared_attrs IS NULL
              OR (sa.shared_attrs NOT LIKE '%latitude%'
                  AND sa.shared_attrs NOT LIKE '%longitude%'))
          AND sm.entity_id NOT LIKE 'input_boolean.%'
          AND sm.entity_id NOT LIKE 'lock.%'
          AND sm.entity_id NOT LIKE 'alarm_control_panel.%'
          AND sm.entity_id NOT LIKE 'cover.%'
          AND sm.entity_id NOT LIKE 'light.%'
          AND sm.entity_id NOT LIKE 'fan.%'
          AND sm.entity_id NOT LIKE 'climate.%'
          AND sm.entity_id NOT LIKE 'vacuum.%'
          AND sm.entity_id NOT LIKE 'media_player.%'
          -- Keep real state changes for switch/binary_sensor, but prune attribute-only updates
          AND ((sm.entity_id NOT LIKE 'binary_sensor.%'
                AND sm.entity_id NOT LIKE 'switch.%')
              OR (s.last_changed_ts IS NOT NULL
                  AND s.last_changed_ts != s.last_updated_ts))
          -- Keep 30d for the cold-band Itho offset input (statistics sensor uses max_age: 30d)
          AND NOT (sm.entity_id = 'sensor.itho_wtw_inlet_temperature_correction_cold'
              AND s.last_updated_ts >= UNIX_TIMESTAMP(DATE_SUB(NOW(), INTERVAL 30 DAY)));

        -- Delete from states in 10k-row batches
        SELECT IFNULL(MAX(seq), 0) INTO v_max FROM tmp_del_states;
        SET v_pos = 1;
        WHILE v_pos <= v_max DO
          START TRANSACTION;
          DELETE s
          FROM states s
          INNER JOIN tmp_del_states t ON t.state_id = s.state_id
          WHERE t.seq >= v_pos AND t.seq < v_pos + 10000;
          COMMIT;
          SET v_pos = v_pos + 10000;
        END WHILE;

        -- Delete from statistics_short_term (older than 60 days) in 10k-row batches
        REPEAT
          START TRANSACTION;
          DELETE FROM statistics_short_term
          WHERE start_ts < UNIX_TIMESTAMP(DATE_SUB(NOW(), INTERVAL 60 DAY))
          LIMIT 10000;
          SET v_deleted = ROW_COUNT();
          COMMIT;
        UNTIL v_deleted = 0 END REPEAT;

        -- Delete newly orphaned rows from state_attributes (indexed lookup instead of full scan)
        CREATE TEMPORARY TABLE tmp_del_attrs (
          seq BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
          attributes_id BIGINT NOT NULL
        ) ENGINE=InnoDB;

        INSERT INTO tmp_del_attrs (attributes_id)
        SELECT DISTINCT t.attributes_id
        FROM tmp_del_states t
        WHERE t.attributes_id IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM states s WHERE s.attributes_id = t.attributes_id
          );

        SELECT IFNULL(MAX(seq), 0) INTO v_max FROM tmp_del_attrs;
        SET v_pos = 1;
        WHILE v_pos <= v_max DO
          START TRANSACTION;
          DELETE sa
          FROM state_attributes sa
          INNER JOIN tmp_del_attrs t ON t.attributes_id = sa.attributes_id
          WHERE t.seq >= v_pos AND t.seq < v_pos + 10000;
          COMMIT;
          SET v_pos = v_pos + 10000;
        END WHILE;

        DROP TEMPORARY TABLE tmp_del_attrs;
        DROP TEMPORARY TABLE tmp_del_states;
      END //

      DELIMITER ;
      EOF
      )

      # Execute SQL queries
      echo "Starting database cleanup for $DB_NAME"
      echo "$SQL_QUERIES" | mariadb -u "$DB_USER" -p"$DB_PASS" "$DB_NAME"
      if [ $? -eq 0 ]; then
          echo "Database cleanup completed successfully"
      else
          echo "ERROR: Database cleanup failed"
          exit 1
      fi

      # Run OPTIMIZE TABLE weekly (Sundays) instead of nightly to avoid rewriting ~9 GB daily
      if [ "$(date +%u)" -eq 7 ]; then
          echo "Starting weekly database optimize for $DB_NAME"
          echo "OPTIMIZE TABLE states, state_attributes, statistics_short_term;" | mariadb -u "$DB_USER" -p"$DB_PASS" "$DB_NAME"
          if [ $? -eq 0 ]; then
              echo "Database cleanup optimize successfully"
          else
              echo "ERROR: Database optimize failed"
              exit 1
          fi
      fi
    '';

    startAt = "*-*-* 00:01:00";
  };

  # needs copy, HA does not follow symlinks
  # https://github.com/home-assistant/core/pull/42295
  system.activationScripts.ha-www.text = ''
    mkdir -p "/var/lib/hass/www"
    cp "${(pkgs.callPackage ../../pkgs/home-assistant/ui/fan-mode-button-row.nix {})}" "/var/lib/hass/www/fan-mode-button-row.js"
    cp "${(pkgs.callPackage ../../pkgs/home-assistant/ui/auto-entities.nix {})}" "/var/lib/hass/www/auto-entities.js"
  '';

}
