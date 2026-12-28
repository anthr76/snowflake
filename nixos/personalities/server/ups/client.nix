# NUT client for Kubernetes workers on the qgr1 UPS (APC Smart-UPS 3000, read
# by fw1). After 3 minutes on battery -- or immediately on low battery / forced
# shutdown -- every worker powers itself off in a Ceph-safe order:
#
#   1. Stop kubelet so nothing gets restarted. This also drops its shutdown
#      inhibitor, so the poweroff in step 3 is not held up by kubelet.
#   2. Stop every pod except rook-ceph, then unmount all CephFS/RBD
#      filesystems and unmap RBD devices. Every node does this at the same
#      moment, so the OSDs and mons are still up and the unmounts succeed.
#   3. Wait until ~90s after the start (all nodes done with step 2), then power
#      off with a hard deadline: a hung stop job forces poweroff 90s later
#      (~6:00 after the outage began).
#
# fw1 (ups/server.nix) powers the workers back on via their BMCs when mains
# returns, and force-powers-off any worker still up 8 min into an outage.
{
  config,
  lib,
  pkgs,
  ...
}: let
  sopsFile = ../../../../secrets/ups.yaml;

  shutdownScript = pkgs.writeShellApplication {
    name = "ups-shutdown";
    runtimeInputs = with pkgs; [coreutils util-linux gawk jq cri-tools systemd];
    text = ''
      mode="''${1:-normal}"
      exec 9>/run/ups-shutdown.lock
      if ! flock -n 9; then
        echo "UPS shutdown already in progress"
        exit 0
      fi
      start=$(date +%s)
      echo "UPS shutdown ($mode): releasing Ceph storage, then powering off"

      # 1. Stop kubelet so pods are not restarted.
      timeout 90 systemctl stop docker-kubelet.service || true

      # 2a. Stop every pod sandbox except rook-ceph (OSDs, mons, CSI).
      export CONTAINER_RUNTIME_ENDPOINT=unix:///run/containerd/containerd.sock
      crictl --timeout 60s pods -o json 2>/dev/null \
        | jq -r '.items[] | select(.metadata.namespace != "rook-ceph") | .id' \
        | xargs -r -P 16 -n 1 timeout 90 crictl --timeout 60s stopp || true

      # 2b. Unmount CephFS and RBD-backed filesystems, deepest path first.
      awk '$3 == "ceph" || $1 ~ "^/dev/rbd" {print $2}' /proc/mounts | sort -r -u \
        | while read -r m; do
            m=$(printf '%b' "$m")
            timeout 30 umount "$m" || timeout 15 umount -f "$m" || umount -l "$m" || true
          done

      # 2c. Unmap RBD devices (via sysfs; no ceph config needed).
      for dev in /sys/bus/rbd/devices/*; do
        [ -e "$dev" ] || continue
        id=$(basename "$dev")
        echo "$id" > /sys/bus/rbd/remove 2>/dev/null \
          || echo "$id force" > /sys/bus/rbd/remove 2>/dev/null || true
      done
      echo "Ceph mounts left: $(awk '$3 == "ceph" || $1 ~ "^/dev/rbd"' /proc/mounts | wc -l)"

      # 3. Give the other nodes time to finish step 2 before Ceph goes away.
      wait_until=90
      [ "$mode" = urgent ] && wait_until=15
      elapsed=$(( $(date +%s) - start ))
      [ "$elapsed" -lt "$wait_until" ] && sleep $(( wait_until - elapsed ))

      # Bounded poweroff: any hung stop job forces poweroff 90s later (~6:00 on battery).
      mkdir -p /run/systemd/system/poweroff.target.d
      printf '[Unit]\nJobTimeoutSec=90\nJobTimeoutAction=poweroff-force\n' \
        > /run/systemd/system/poweroff.target.d/ups.conf
      systemctl daemon-reload
      echo "Powering off"
      systemctl poweroff --no-block
    '';
  };

  # upssched runs as nutmon; it may only start the shutdown unit (polkit below).
  schedCmd = pkgs.writeShellScript "ups-sched-cmd" ''
    case "$1" in
      onbatt-shutdown)
        ${pkgs.util-linux}/bin/logger -t upssched "3 minutes on battery: starting UPS shutdown"
        ${config.systemd.package}/bin/systemctl start --no-block ups-shutdown@normal.service
        ;;
    esac
  '';
in {
  sops.secrets.upsmon-secondary-password = {inherit sopsFile;};

  power.ups = {
    enable = true;
    mode = "netclient";
    upsmon = {
      monitor.apc = {
        system = "apc@192.168.8.1";
        powerValue = 1;
        user = "upsmon-secondary";
        passwordFile = config.sops.secrets.upsmon-secondary-password.path;
        type = "secondary";
      };
      settings = {
        # Low battery / FSD from fw1: same Ceph-safe sequence, shorter wait.
        SHUTDOWNCMD = "${config.systemd.package}/bin/systemctl start ups-shutdown@urgent.service";
        NOTIFYFLAG = [
          ["ONBATT" "SYSLOG+WALL+EXEC"]
          ["ONLINE" "SYSLOG+WALL+EXEC"]
          ["LOWBATT" "SYSLOG+WALL"]
          ["FSD" "SYSLOG+WALL"]
          ["COMMBAD" "SYSLOG"]
          ["COMMOK" "SYSLOG"]
        ];
      };
    };
    schedulerRules = toString (pkgs.writeText "upssched.conf" ''
      CMDSCRIPT ${schedCmd}
      PIPEFN /run/upssched/upssched.pipe
      LOCKFN /run/upssched/upssched.lock
      AT ONBATT * START-TIMER onbatt-shutdown 180
      AT ONLINE * CANCEL-TIMER onbatt-shutdown
    '');
  };

  systemd.tmpfiles.rules = ["d /run/upssched 0750 nutmon nutmon -"];

  systemd.services."ups-shutdown@" = {
    description = "Ceph-safe power off for UPS event (%i)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe shutdownScript} %i";
      TimeoutStartSec = 600;
    };
  };

  security.polkit.enable = lib.mkDefault true;
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          subject.user == "nutmon" &&
          /^ups-shutdown@(normal|urgent)\.service$/.test(action.lookup("unit")) &&
          action.lookup("verb") == "start") {
        return polkit.Result.YES;
      }
    });
  '';

  # Never let a hung stop job (e.g. an unmount on a dead Ceph client) wedge a
  # shutdown forever. On a normal reboot
  # kubelet has already stopped the pods by the time these jobs start.
  systemd.targets = let
    timeout = "600";
  in {
    poweroff.unitConfig = {
      JobTimeoutSec = timeout;
      JobTimeoutAction = "poweroff-force";
    };
    reboot.unitConfig = {
      JobTimeoutSec = timeout;
      JobTimeoutAction = "reboot-force";
    };
  };
}
