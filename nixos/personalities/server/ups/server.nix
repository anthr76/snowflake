# NUT server on fw1 for the qgr1 UPS: APC Smart-UPS 3000 behind an AP9641
# network management card (10.20.99.31, SNMPv1 read-only, answers fw1 only).
#
# - upsd serves the UPS to the workers on 192.168.8.1:3493 (vlan8, trusted).
# - fw1's own upsmon is the primary but never powers fw1 off: the router stays
#   up until the battery is exhausted. POWERDOWNFLAG is disabled so a stale
#   flag can never make a later fw1 reboot cut the UPS output.
# - ups-bmc-watch (every 30s):
#     * 8 min on battery: force-powers-off any worker that is still up
#       (workers start shutting down at 3 min and are forced off by ~6 min, see ups/client.nix).
#     * Mains back for 2 min after an outage: powers on any worker whose BMC
#       reports it off. Needed because the UPS never cut power, so the BIOS
#       "power on after AC loss" setting does not fire.
#   BMC <-> host mapping verified via local IPMI on each host (2026-11-27).
#   If the battery runs flat the UPS does cut power, and the BIOS powers the
#   workers on by itself when mains returns (outage of 2026-12-07).
# - Telegram, straight from fw1 (Alertmanager dies with the cluster): mains
#   lost/restored, all workers off, every 15 min on battery, low battery, lost
#   contact with the UPS, BMC power-ons. An outage that outlasts the battery
#   goes silent at the end; only an off-site check can report that.
{
  config,
  lib,
  pkgs,
  ...
}: let
  sopsFile = ../../../../secrets/ups.yaml;

  # name = [ host-ip bmc-ip bmc-user ]  (all IPMI over LAN; iLO accepts IPMI too)
  workers = {
    worker-1 = ["192.168.8.20" "10.20.99.23" "admin"];
    worker-2 = ["192.168.8.62" "10.20.99.22" "admin"];
    worker-3 = ["192.168.8.61" "10.20.99.21" "admin"];
    worker-4 = ["192.168.8.41" "10.20.99.24" "admin"];
    worker-5 = ["192.168.8.144" "10.20.99.41" "Administrator"];
  };
  workerLines = lib.concatStringsSep "\n" (lib.mapAttrsToList (n: v: "${n} ${lib.concatStringsSep " " v}") workers);

  # Power notifications straight from fw1 to Telegram (same bot, group and topic
  # as Alertmanager). The cluster, and with it Alertmanager, is gone 3 min into
  # an outage; fw1 runs until the battery is empty, so it reports the rest.
  # Usage: ups-telegram <text>. Never fails the caller.
  telegram = pkgs.writeShellApplication {
    name = "ups-telegram";
    runtimeInputs = with pkgs; [coreutils curl];
    text = ''
      token=$(cat ${config.sops.secrets.telegram-bot-token.path})
      # URL (with the token) via a curl config on stdin, not argv, so it
      # never shows up in ps.
      printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$token" |
        curl -K - -fsS -o /dev/null --max-time 10 --retry 2 --retry-delay 3 --retry-all-errors \
          --data-urlencode "chat_id=-1002927506291" \
          --data-urlencode "message_thread_id=18666" \
          --data-urlencode "text=$1" ||
        logger -t ups-telegram "failed to send: $1"
    '';
  };

  # "82% charge, ~51 min left, 390 W"
  upsSummary = pkgs.writeShellApplication {
    name = "ups-summary";
    runtimeInputs = with pkgs; [nut];
    text = ''
      v() { upsc apc@127.0.0.1 "$1" 2>/dev/null || echo "?"; }
      rt=$(v battery.runtime)
      case "$rt" in "" | *[!0-9]*) rt="?" ;; *) rt=$(( rt / 60 )) ;; esac
      echo "$(v battery.charge)% charge, ~$rt min left, $(v ups.realpower) W"
    '';
  };

  # upsmon NOTIFYCMD (runs as nutmon; NOTIFYTYPE in the environment).
  notify = pkgs.writeShellApplication {
    name = "ups-notify";
    runtimeInputs = with pkgs; [coreutils nut telegram upsSummary];
    text = ''
      marker=/run/ups-notify/commbad
      case "''${NOTIFYTYPE:-}" in
        ONBATT)
          ups-telegram "⚡ qgr1: mains lost, on UPS battery. $(ups-summary). Workers shut down at 3 min, network stays up until the battery is empty." ;;
        ONLINE)
          msg="✅ qgr1: mains restored"
          # Written by ups-bmc-watch within 30s of going on battery.
          if [ -r /var/lib/ups-bmc/onbatt ]; then
            msg="$msg after $(( ($(date +%s) - $(cat /var/lib/ups-bmc/onbatt)) / 60 )) min"
          fi
          ups-telegram "$msg. $(ups-summary). Workers that are off get powered on in ~2 min." ;;
        LOWBATT)
          ups-telegram "🪫 qgr1: UPS battery low ($(ups-summary)). Network and fw1 go dark soon." ;;
        COMMBAD)
          # Brief losses happen around every fw1 boot; only report persistent ones.
          sleep 60
          if ! upsc apc@127.0.0.1 ups.status >/dev/null 2>&1; then
            touch "$marker"
            ups-telegram "❓ qgr1: NUT lost contact with the UPS for over a minute; power events are not being seen."
          fi ;;
        NOCOMM)
          touch "$marker"
          ups-telegram "❓ qgr1: NUT cannot reach the UPS (driver down?); power events are not being seen." ;;
        COMMOK)
          if [ -e "$marker" ]; then
            rm -f "$marker"
            ups-telegram "🔌 qgr1: NUT is talking to the UPS again. $(ups-summary)."
          fi ;;
        REPLBATT)
          ups-telegram "🔧 qgr1: the UPS reports its battery needs replacing." ;;
      esac
    '';
  };

  bmcWatch = pkgs.writeShellApplication {
    name = "ups-bmc-watch";
    runtimeInputs = with pkgs; [coreutils gnugrep iputils ipmitool nut util-linux telegram upsSummary];
    text = ''
      state=/var/lib/ups-bmc
      mkdir -p "$state"
      now=$(date +%s)
      status=$(upsc apc@127.0.0.1 ups.status 2>/dev/null || true)
      fmt() { echo "$(( $1 / 60 ))m$(( $1 % 60 ))s"; }
      asrock_pw=$(cat ${config.sops.secrets.bmc-asrock-password.path})
      ilo_pw=$(cat ${config.sops.secrets.bmc-ilo-password.path})

      power() { # power <bmc-ip> <bmc-user> <status|on|off>
        pw=$asrock_pw
        [ "$2" = Administrator ] && pw=$ilo_pw
        ipmitool -I lanplus -C 3 -H "$1" -U "$2" -P "$pw" -N 3 -R 2 chassis power "$3"
      }

      case "$status" in
        *OB*)
          [ -f "$state/onbatt" ] || echo "$now" > "$state/onbatt"
          rm -f "$state/online"
          since=$(( now - $(cat "$state/onbatt") ))
          # Report once when every worker is off (they start at 3 min).
          if [ "$since" -ge 180 ] && [ ! -f "$state/workers-down" ]; then
            up=0
            while read -r name host bmc user; do
              if ping -c 1 -W 1 "$host" >/dev/null 2>&1; then up=$(( up + 1 )); fi
            done <<< "${workerLines}"
            if [ "$up" -eq 0 ]; then
              touch "$state/workers-down"
              ups-telegram "🛑 qgr1: all workers are off after $(fmt "$since") on battery; only the network is on the UPS now. $(ups-summary)."
            fi
          fi
          # Progress every 15 min while the outage lasts.
          last=$(cat "$state/reported" 2>/dev/null || echo 0)
          if [ "$since" -ge 900 ] && [ $(( now - last )) -ge 900 ]; then
            echo "$now" > "$state/reported"
            ups-telegram "🔋 qgr1: on battery for $(fmt "$since"). $(ups-summary)."
          fi
          if [ "$since" -ge 480 ]; then
            while read -r name host bmc user; do
              if ping -c 1 -W 1 "$host" >/dev/null 2>&1; then
                logger -t ups-bmc-watch "$name still up after $since s on battery: forcing power off via $bmc"
                power "$bmc" "$user" off || true
              fi
            done <<< "${workerLines}"
          fi
          ;;
        *OL*)
          if [ -f "$state/onbatt" ]; then
            [ -f "$state/online" ] || echo "$now" > "$state/online"
            if [ $(( now - $(cat "$state/online") )) -ge 120 ]; then
              on=""
              while read -r name host bmc user; do
                if power "$bmc" "$user" status 2>/dev/null | grep -qi "is off"; then
                  logger -t ups-bmc-watch "mains restored: powering on $name via $bmc"
                  power "$bmc" "$user" on || true
                  on="$on $name"
                fi
              done <<< "${workerLines}"
              if [ -n "$on" ]; then
                ups-telegram "🔁 qgr1: powering on via BMC:$on."
              fi
              rm -f "$state/onbatt" "$state/online" "$state/workers-down" "$state/reported"
            fi
          fi
          ;;
      esac
    '';
  };
in {
  sops.secrets = {
    ups-snmp-community = {inherit sopsFile;};
    upsmon-primary-password = {inherit sopsFile;};
    upsmon-secondary-password = {inherit sopsFile;};
    bmc-asrock-password = {inherit sopsFile;};
    bmc-ilo-password = {inherit sopsFile;};
    # Same bot as Alertmanager (Bitwarden telegramBotToken). Read by upsmon's
    # NOTIFYCMD (nutmon) and ups-bmc-watch (root).
    telegram-bot-token = {
      inherit sopsFile;
      owner = "nutmon";
    };
  };

  # ups.conf carries the SNMP community, so it is rendered by sops (root only)
  # instead of the module's world-readable store file.
  sops.templates."nut-ups.conf" = {
    content = ''
      maxstartdelay = 45

      [apc]
        driver = snmp-ups
        port = 10.20.99.31
        desc = "APC Smart-UPS 3000 (AP9641 NMC)"
        mibs = apcc
        snmp_version = v1
        community = ${config.sops.placeholder.ups-snmp-community}
        pollfreq = 15
    '';
    restartUnits = ["upsdrv.service"];
  };
  environment.etc."nut/ups.conf".source = lib.mkForce config.sops.templates."nut-ups.conf".path;

  power.ups = {
    enable = true;
    mode = "netserver";
    # Declared so upsd/upsmon know the UPS name; the real config is the template above.
    ups.apc = {
      driver = "snmp-ups";
      port = "10.20.99.31";
      description = "APC Smart-UPS 3000 (AP9641 NMC)";
    };
    upsd.listen = [
      {address = "127.0.0.1";}
      {address = "192.168.8.1";}
    ];
    users = {
      upsmon-primary = {
        passwordFile = config.sops.secrets.upsmon-primary-password.path;
        upsmon = "primary";
      };
      upsmon-secondary = {
        passwordFile = config.sops.secrets.upsmon-secondary-password.path;
        upsmon = "secondary";
      };
    };
    upsmon = {
      monitor.apc = {
        system = "apc@127.0.0.1";
        powerValue = 1;
        user = "upsmon-primary";
        passwordFile = config.sops.secrets.upsmon-primary-password.path;
        type = "primary";
      };
      settings = {
        # fw1 is the router: it stays up until the battery is empty.
        SHUTDOWNCMD = "${pkgs.util-linux}/bin/logger -t upsmon 'FSD: workers are shutting down; fw1 stays up'";
        POWERDOWNFLAG = lib.mkForce null;
        # EXEC runs ups-notify (Telegram) for that event.
        NOTIFYCMD = lib.mkForce (lib.getExe notify);
        NOTIFYFLAG = [
          ["ONBATT" "SYSLOG+WALL+EXEC"]
          ["ONLINE" "SYSLOG+WALL+EXEC"]
          ["LOWBATT" "SYSLOG+WALL+EXEC"]
          ["FSD" "SYSLOG+WALL"]
          ["COMMBAD" "SYSLOG+EXEC"]
          ["COMMOK" "SYSLOG+EXEC"]
          ["NOCOMM" "SYSLOG+EXEC"]
          ["REPLBATT" "SYSLOG+EXEC"]
        ];
        # NOCOMM repeats at this interval while the UPS stays unreachable.
        NOCOMMWARNTIME = 3600;
      };
    };
    schedulerRules = toString (pkgs.writeText "upssched.conf" "");
  };

  # The AP9641 boots with the UPS, so after a full outage fw1 comes up before
  # the NMC answers SNMP correctly: the driver failed MIB detection ("mibs
  # 'apcc' did not match this device"), and as a oneshot with no restart it
  # stayed failed, leaving NUT blind for days (2026-12-08). Keep retrying.
  systemd.services.upsdrv = {
    startLimitIntervalSec = 0;
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };

  # ups-notify's "lost contact was reported" marker (nutmon-writable).
  systemd.tmpfiles.rules = ["d /run/ups-notify 0755 nutmon nutmon -"];

  systemd.services.ups-bmc-watch = {
    description = "Force off / power on qgr1 workers around UPS outages";
    after = ["upsd.service" "upsdrv.service"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe bmcWatch;
      # Runs every 30s: drop systemd's info-level "Starting/Finished" lines
      # (~8.6k/day). Its real actions log via `logger` at notice and still pass.
      LogLevelMax = "notice";
    };
  };
  systemd.timers.ups-bmc-watch = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "30s";
      AccuracySec = "5s";
    };
  };

  # Prometheus metrics for the UPS (scraped from the cluster over vlan8).
  services.prometheus.exporters.nut = {
    enable = true;
    listenAddress = "192.168.8.1";
    port = 9199;
    nutServer = "127.0.0.1";
    # Default list omits runtime, output and power; the qgr1 UPS dashboard and
    # UpsRuntimeLow / UpsRuntimeDegraded alerts need them.
    nutVariables = [
      "battery.charge"
      "battery.runtime"
      "battery.runtime.low"
      "battery.voltage"
      "input.voltage"
      "input.frequency"
      "output.voltage"
      "output.current"
      "ups.load"
      "ups.power"
      "ups.realpower"
      "ups.temperature"
      "ups.status"
    ];
  };
}
