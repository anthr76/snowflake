{
  config,
  lib,
  pkgs,
  ...
}:
with lib; let
  cfg = config.services.scuttle;
in {
  options.services.scuttle = {
    enable = mkEnableOption "scuttle - Kubelet graceful node drain/delete and spot termination watcher";

    package = mkOption {
      type = types.package;
      default = pkgs.scuttle;
      defaultText = literalExpression "pkgs.scuttle";
      description = "The scuttle package to use.";
    };

    nodeName = mkOption {
      type = types.str;
      default = config.networking.hostName;
      defaultText = literalExpression "config.networking.hostName";
      description = "Kubernetes node name";
    };

    platform = mkOption {
      type = types.nullOr (types.enum ["aws" "azure"]);
      default = null;
      description = "Platform to poll for termination notices (aws or azure)";
    };

    uncordon = mkOption {
      type = types.bool;
      default = true;
      description = "Uncordon node on start";
    };

    drain = mkOption {
      type = types.bool;
      default = true;
      description = "Drain node on stop";
    };

    delete = mkOption {
      type = types.bool;
      default = true;
      description = "Delete node on stop";
    };

    kubeconfigPath = mkOption {
      type = types.str;
      default = "/var/lib/kubelet/kubeconfig";
      description = "Path to kubeconfig file";
    };

    slack = {
      channelId = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Slack Channel ID";
      };

      tokenFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "Path to file containing Slack Bot Token";
      };

      webhookFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "Path to file containing Slack Webhook URL";
      };
    };

    drainTimeout = mkOption {
      type = types.ints.unsigned;
      default = 600;
      description = ''
        Seconds to keep retrying evictions blocked by PodDisruptionBudgets and
        waiting for evicted pods to terminate. If pods are still left when it
        expires the drain counts as failed and the Node is NOT deleted (see
        pkgs/scuttle/skip-delete-on-drain-failure.patch). 0 keeps upstream's
        single eviction pass. The unit's stop timeout is
        derived from this.
      '';
    };

    drainOnlyOnShutdown = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Only drain (and delete) when the host is shutting down, rebooting or
        powering off. On any other kubelet stop -- e.g. a nixos-rebuild switch
        that restarts kubelet -- scuttle is SIGKILLed before it can drain:
        containers keep running across a kubelet restart, so there is nothing
        to evict, and switching several workers at once would otherwise drain
        them all in parallel into a PodDisruptionBudget deadlock.
      '';
    };

    drainLock = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Serialize drains cluster-wide with a coordination.k8s.io Lease, so only
          one node drains at a time. Needs RBAC letting group system:nodes
          get/create/update the Lease (infra repo: k8s/rbac/scuttle).
        '';
      };
      namespace = mkOption {
        type = types.str;
        default = "kube-system";
        description = "Namespace of the drain-lock Lease.";
      };
      name = mkOption {
        type = types.str;
        default = "scuttle-drain";
        description = "Name of the drain-lock Lease.";
      };
      waitTimeout = mkOption {
        type = types.ints.positive;
        default = 600;
        description = ''
          Seconds to wait for another node's drain to finish. If the lock is
          still held after this, the drain is skipped (the node keeps its Node
          object; pods stop with the host) rather than draining in parallel.
        '';
      };
    };

    logLevel = mkOption {
      type = types.enum ["debug" "info" "warn" "error"];
      default = "info";
      description = "Logger level";
    };

    extraArgs = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "Extra command-line arguments to pass to scuttle";
    };

    kubeletService = mkOption {
      type = types.str;
      default = "kubelet.service";
      description = "Name of the kubelet systemd service to bind to";
    };

    clearPodsOnDelete = mkOption {
      type = types.bool;
      default = false;
      description = ''
        After kubelet stops, remove every remaining CRI pod sandbox on the host
        if the Node object it was running under no longer exists (deleted, or
        re-registered with a new UID).

        A drain leaves DaemonSet pods running. When the Node is deleted and
        re-registered it is handed a new podCIDR, but a CNI agent that kept
        running still uses the old one. Clearing the sandboxes makes the agent
        and every other leftover pod start fresh against the new Node.
      '';
    };

    criSocket = mkOption {
      type = types.str;
      default = "unix:///run/containerd/containerd.sock";
      description = "CRI runtime endpoint used by clearPodsOnDelete";
    };

    criService = mkOption {
      type = types.str;
      default = "containerd.service";
      description = ''
        systemd unit serving criSocket. With clearPodsOnDelete, the
        scuttle-clear-pods unit is ordered after it so that, when both stop in
        one transaction (e.g. a nixos-rebuild switch that changes containerd),
        the runtime is still up while leftover pods are cleared.
      '';
    };
  };

  config = mkIf cfg.enable (let
      kubectl = "${pkgs.kubectl}/bin/kubectl --kubeconfig ${cfg.kubeconfigPath} --request-timeout=10s";
      # --timeout is crictl's per-RPC deadline (default 2s). StopContainer with a
      # 30s grace period, and StopPodSandbox/RemovePodSandbox on a busy node,
      # need far longer or they fail with DeadlineExceeded.
      crictl = "${pkgs.cri-tools}/bin/crictl --runtime-endpoint ${cfg.criSocket} --timeout 60s";
      uidFile = "/run/scuttle/node-uid";

      # Lease held while draining; outlives a full drain plus kubelet stop.
      lockTtl = cfg.drainTimeout + 180;

      # ExecStop runs before systemd sends scuttle the SIGTERM that makes it
      # drain. Decide here whether a drain should happen at all, and take the
      # cluster-wide drain lock if so. Skipping = SIGKILL scuttle (no drain,
      # no delete) and return.
      stopGate = pkgs.writeShellApplication {
        name = "scuttle-stop-gate";
        # NB: pkgs.kubectl explicitly -- the let-bound `kubectl` string above would
        # shadow it inside `with pkgs;` and leave kubectl off PATH.
        runtimeInputs = [pkgs.coreutils pkgs.gnugrep pkgs.jq pkgs.kubectl pkgs.systemd];
        text = ''
          skip() {
            echo "scuttle-stop-gate: $1; skipping drain"
            [ -n "''${MAINPID:-}" ] && kill -KILL "$MAINPID" 2>/dev/null || true
            exit 0
          }
          going_down() {
            systemctl list-jobs --no-legend 2>/dev/null \
              | grep -qE '(^|[[:space:]])(shutdown|reboot|poweroff|halt|kexec)\.target([[:space:]]|$)'
          }

          ${optionalString cfg.drainOnlyOnShutdown ''
            going_down || skip "kubelet is stopping without a host shutdown/reboot"
          ''}

          ${optionalString cfg.drainLock.enable ''
            k() { kubectl --kubeconfig ${cfg.kubeconfigPath} --request-timeout=10s -n ${cfg.drainLock.namespace} "$@"; }
            me=${cfg.nodeName}
            deadline=$(( $(date +%s) + ${toString cfg.drainLock.waitTimeout} ))
            holder=""
            err=$(mktemp)
            while :; do
              now=$(date -u +%Y-%m-%dT%H:%M:%S.000000Z)
              if jq -n --arg h "$me" --arg t "$now" --argjson d ${toString lockTtl} '{
                   apiVersion: "coordination.k8s.io/v1", kind: "Lease",
                   metadata: {name: "${cfg.drainLock.name}", namespace: "${cfg.drainLock.namespace}"},
                   spec: {holderIdentity: $h, acquireTime: $t, renewTime: $t, leaseDurationSeconds: $d}
                 }' | k create -f - >/dev/null 2>"$err"; then
                echo "scuttle-stop-gate: drain lock acquired (new lease)"
                exit 0
              fi
              if cur=$(k get lease ${cfg.drainLock.name} -o json 2>"$err"); then
                holder=$(jq -r '.spec.holderIdentity // ""' <<<"$cur")
                renew=$(jq -r '.spec.renewTime // ""' <<<"$cur")
                dur=$(jq -r '.spec.leaseDurationSeconds // 0' <<<"$cur")
                expired=1
                if [ -n "$renew" ] && [ "$(date +%s)" -lt $(( $(date -d "$renew" +%s) + dur )) ]; then
                  expired=0
                fi
                if [ "$holder" = "$me" ] || [ -z "$holder" ] || [ "$expired" = 1 ]; then
                  # resourceVersion is kept, so a concurrent taker makes this fail.
                  if jq --arg h "$me" --arg t "$now" --argjson d ${toString lockTtl} \
                       '.spec.holderIdentity = $h | .spec.acquireTime = $t | .spec.renewTime = $t | .spec.leaseDurationSeconds = $d' \
                       <<<"$cur" | k replace -f - >/dev/null 2>&1; then
                    echo "scuttle-stop-gate: drain lock acquired (previous holder: ''${holder:-none})"
                    exit 0
                  fi
                else
                  echo "scuttle-stop-gate: waiting for $holder to finish draining"
                fi
              fi
              if [ -s "$err" ] && ! grep -qE "AlreadyExists|NotFound" "$err"; then
                echo "scuttle-stop-gate: API error: $(tr "\n" " " < "$err" | cut -c1-300)"
              fi
              [ "$(date +%s)" -ge "$deadline" ] \
                && skip "drain lock still held by ''${holder:-unknown} after ${toString cfg.drainLock.waitTimeout}s"
              sleep 10
            done
          ''}
        '';
      };

      # ExecStopPost: hand the drain lock back if this node holds it.
      releaseLock = pkgs.writeShellApplication {
        name = "scuttle-release-lock";
        runtimeInputs = [pkgs.jq pkgs.kubectl];
        text = ''
          k() { kubectl --kubeconfig ${cfg.kubeconfigPath} --request-timeout=10s -n ${cfg.drainLock.namespace} "$@"; }
          cur=$(k get lease ${cfg.drainLock.name} -o json 2>/dev/null) || exit 0
          [ "$(jq -r '.spec.holderIdentity // ""' <<<"$cur")" = "${cfg.nodeName}" ] || exit 0
          jq '.spec.holderIdentity = ""' <<<"$cur" | k replace -f - >/dev/null 2>&1 \
            && echo "scuttle-release-lock: drain lock released" || true
        '';
      };

      # Remember which Node object this boot of scuttle is guarding.
      recordNodeUid = pkgs.writeShellScript "scuttle-record-node-uid" ''
        for i in $(seq 1 24); do
          uid="$(${kubectl} get node ${cfg.nodeName} -o jsonpath='{.metadata.uid}' 2>/dev/null)"
          if [ -n "$uid" ]; then
            echo "$uid" > ${uidFile}
            echo "Recorded Node ${cfg.nodeName} uid $uid"
            exit 0
          fi
          sleep 5
        done
        echo "Node ${cfg.nodeName} not found after 2 minutes; not recording a uid"
        rm -f ${uidFile}
      '';

      # Only clear pods when we can prove the Node object was replaced or
      # removed. Any doubt (no recorded uid, API unreachable) leaves pods alone.
      clearPods = pkgs.writeShellScript "scuttle-clear-pods" ''
        old="$(cat ${uidFile} 2>/dev/null)"
        rm -f ${uidFile}
        if [ -z "$old" ]; then
          echo "No recorded Node uid; leaving pods alone"
          exit 0
        fi

        if new="$(${kubectl} get node ${cfg.nodeName} -o jsonpath='{.metadata.uid}' 2>&1)"; then
          if [ "$new" = "$old" ]; then
            echo "Node ${cfg.nodeName} unchanged; leaving pods alone"
            exit 0
          fi
          echo "Node ${cfg.nodeName} was re-registered ($old -> $new)"
        elif echo "$new" | grep -q "NotFound"; then
          echo "Node ${cfg.nodeName} was deleted"
        else
          echo "Could not read Node ${cfg.nodeName}; leaving pods alone: $new"
          exit 0
        fi

        # The runtime must be reachable, otherwise nothing gets cleared and
        # the leftover pods keep their old addresses. Fail loudly instead.
        for i in $(seq 1 15); do
          ${crictl} info >/dev/null 2>&1 && break
          if [ "$i" = 15 ]; then
            echo "ERROR: CRI runtime at ${cfg.criSocket} unreachable; leftover pods were NOT cleared"
            exit 1
          fi
          sleep 2
        done

        echo "Stopping remaining containers"
        ${crictl} ps -q | xargs -r -P 16 -n 1 ${crictl} stop --timeout 30 || true

        # kubelet is already stopped here, so nothing recreates sandboxes and
        # any that remain after a few passes are a real failure.
        for pass in 1 2 3; do
          pods="$(${crictl} pods -q)"
          [ -z "$pods" ] && break
          echo "Removing $(echo "$pods" | wc -l) pod sandboxes (pass $pass)"
          echo "$pods" | xargs -r -P 16 -n 1 ${crictl} stopp || true
          echo "$pods" | xargs -r -P 16 -n 1 ${crictl} rmp -f || true
        done

        left="$(${crictl} pods -q | wc -l)"
        if [ "$left" -ne 0 ]; then
          echo "ERROR: $left pod sandboxes remain after clearing"
          exit 1
        fi
        echo "All pod sandboxes removed"
      '';
    in {
    # Runs clearPods after kubelet has stopped and before the CRI runtime
    # stops. Stop order is the reverse of start order, so with scuttle
    # After=kubelet and this unit Before=kubelet, After=criService, a kubelet
    # stop (restart, switch, shutdown) goes: scuttle (drain, delete Node) ->
    # kubelet -> scuttle-clear-pods -> containerd.
    systemd.services.scuttle-clear-pods = mkIf cfg.clearPodsOnDelete {
      description = "Clear leftover pods after scuttle deletes the Node";
      wantedBy = ["multi-user.target" cfg.kubeletService];
      partOf = [cfg.kubeletService];
      before = [cfg.kubeletService];
      # The clear asks the API server whether the Node was deleted. Ordering
      # after the network (and DNS) means that on shutdown it stops while they
      # are still up; otherwise the lookup can fail and pods are left alone.
      after = [cfg.criService "network-online.target" "nss-lookup.target"];
      wants = ["network-online.target"];
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.coreutils}/bin/true";
        ExecStop = "${clearPods}";
        TimeoutStopSec = 300;
      };
    };

    systemd.services.scuttle = {
      description = "Scuttle Kubelet before Shutdown";
      # Stopping scuttle drains and deletes the Node. kubelet only registers
      # its Node at startup, so restarting scuttle alone (a switch that changes
      # only this unit) leaves the Node deleted until kubelet restarts. The new
      # definition takes effect on the next kubelet restart instead.
      restartIfChanged = false;
      wantedBy = ["multi-user.target"];
      after = ["multi-user.target" cfg.kubeletService "network-online.target"];
      bindsTo = [cfg.kubeletService];
      wants = ["network-online.target"];
      serviceConfig = {
        Type = "simple";
        # drain, then delete; leave headroom beyond the drain timeout
        # Applies to each ExecStop command (lock wait) and, separately, to the
        # drain after SIGTERM; both must fit.
        TimeoutStopSec = (max cfg.drainTimeout cfg.drainLock.waitTimeout) + 120;
        # SIGKILL = the stop gate skipped the drain on purpose.
        SuccessExitStatus = [0 143 "SIGKILL"];
        ExecStop = mkIf (cfg.drainOnlyOnShutdown || cfg.drainLock.enable) (getExe stopGate);
        ExecStopPost = mkIf cfg.drainLock.enable (getExe releaseLock);
        ExecStartPre = "${pkgs.bash}/bin/bash -c 'for i in {1..60}; do [ -f ${cfg.kubeconfigPath} ] && exit 0; echo \"Waiting for ${cfg.kubeconfigPath} ($i/60)\"; sleep 5; done; echo \"ERROR: ${cfg.kubeconfigPath} not found after 5 minutes\"; exit 1'";
      } // optionalAttrs cfg.clearPodsOnDelete {
        RuntimeDirectory = "scuttle";
        RuntimeDirectoryPreserve = "yes";
      };

      path = [cfg.package];

      environment = {
        KUBECONFIG = cfg.kubeconfigPath;
        HOSTNAME = cfg.nodeName;
      };

      script = let
        args =
          [
            "-uncordon=${boolToString cfg.uncordon}"
            "-drain=${boolToString cfg.drain}"
            "-delete=${boolToString cfg.delete}"
            "-drain-timeout=${toString cfg.drainTimeout}s"
            "-log-level=${cfg.logLevel}"
          ]
          ++ optional (cfg.platform != null) "-platform=${cfg.platform}"
          ++ optional (cfg.slack.channelId != null) "-channel-id=${cfg.slack.channelId}"
          ++ cfg.extraArgs;

        tokenArg = optionalString (cfg.slack.tokenFile != null) ''-token="$(cat ${cfg.slack.tokenFile})"'';
        webhookArg = optionalString (cfg.slack.webhookFile != null) ''-webhook="$(cat ${cfg.slack.webhookFile})"'';
      in ''
        ${optionalString cfg.clearPodsOnDelete "${recordNodeUid} &"}
        exec ${cfg.package}/bin/scuttle \
          ${concatStringsSep " \\\n  " args} \
          ${tokenArg} \
          ${webhookArg}
      '';
    };
  });
}
