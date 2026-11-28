{
  config,
  lib,
  pkgs,
  ...
}:
with lib; let
  cfg = config.services.observability;
in {
  options.services.observability = {
    enable = mkEnableOption "Observability stack with Vector and Prometheus exporters";

    grafana = {
      prometheusEndpoint = mkOption {
        type = types.str;
        description = "Grafana Cloud Prometheus endpoint";
        example = "https://prometheus-prod-56-prod-us-east-2.grafana.net/api/prom/push";
      };

      lokiEndpoint = mkOption {
        type = types.str;
        description = "Grafana Cloud Loki endpoint";
        example = "https://logs-prod-036.grafana.net";
      };

      prometheusUser = mkOption {
        type = types.str;
        description = "Grafana Cloud Prometheus user ID";
      };

      lokiUser = mkOption {
        type = types.str;
        description = "Grafana Cloud Loki user ID";
      };
    };

    exporters = {
      node = mkEnableOption "Node exporter for system metrics";
      bind = mkEnableOption "BIND DNS exporter";
      frr = mkEnableOption "FRR routing exporter";
      kea = mkEnableOption "Kea DHCPv4 exporter (lease/pool statistics via the control socket)";

      listenAddress = mkOption {
        type = types.str;
        default = "127.0.0.1";
        example = "192.168.8.1";
        description = ''
          Address the exporters listen on. The default keeps them local for
          Vector; set it to an address on a trusted interface to let an
          external Prometheus (e.g. the cluster) scrape them directly.
        '';
      };

      systemdUnits = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "(bind|kea-.*|dhcpcd)[.]service";
        description = ''
          When set, enables node exporter's systemd collector restricted to
          units matching this regex (keeps the series count bounded).
        '';
      };
    };

    syslog = {
      enable = mkEnableOption "forwarding the journal to a remote syslog receiver over UDP (rsyslog, RFC 3164)";

      host = mkOption {
        type = types.str;
        example = "10.45.0.5";
        description = "Remote syslog receiver address.";
      };

      port = mkOption {
        type = types.port;
        default = 514;
        description = "Remote syslog receiver UDP port.";
      };
    };

    flows = {
      enable = mkEnableOption "NetFlow export of traffic seen on an interface (softflowd)";

      interface = mkOption {
        type = types.str;
        example = "lan";
        description = ''
          Interface to capture on. On a router, use the LAN trunk (VLAN parent):
          frames are seen with their 802.1Q tag, so flows carry the VLAN id.
        '';
      };

      collector = mkOption {
        type = types.str;
        example = "10.45.0.7:2055";
        description = "NetFlow collector host:port (UDP).";
      };

      version = mkOption {
        type = types.enum ["5" "9" "10"];
        default = "9";
        description = "NetFlow export version (10 = IPFIX).";
      };

      maxLife = mkOption {
        type = types.int;
        default = 60;
        description = ''
          Active timeout in seconds: long-lived flows are exported (and
          restarted) at least this often, so traffic graphs stay current.
        '';
      };

      samplingRate = mkOption {
        type = types.int;
        default = 0;
        description = "Export 1 of every N packets (0 = unsampled). Collectors see the rate in the flow records.";
      };

      filter = mkOption {
        type = types.str;
        default = let
          private = ["10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "100.64.0.0/10" "169.254.0.0/16" "224.0.0.0/4" "255.255.255.255/32"];
          side = dir: "(" + concatMapStringsSep " or " (n: "${dir} net ${n}") private + ")";
          internet = "ip and not (${side "src"} and ${side "dst"})";
          # Second branch for frames whose 802.1Q tag is in-band rather than
          # offloaded to skb metadata (libpcap shifts offsets after `vlan`).
        in "(${internet}) or (vlan and (${internet}))";
        defaultText = literalExpression "IPv4 traffic with at least one non-private endpoint";
        description = ''
          pcap (BPF) filter for the capture. The default keeps only internet
          traffic (one side public), so inter-VLAN traffic routed through the
          trunk is not counted twice and the flow volume stays small.
        '';
      };
    };

    vector = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable Vector for log and metrics shipping";
      };

      extraLabels = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Extra labels to add to all metrics and logs";
        example = {
          environment = "production";
          datacenter = "home";
        };
      };
    };
  };

  config = mkIf cfg.enable {
    # SOPS secrets for Grafana Cloud credentials
    sops.secrets = mkIf cfg.vector.enable {
      "vector" = {
        sopsFile = ../../secrets/users.yaml;
        mode = "0400";
      };
    };
    systemd.services.vector = mkIf cfg.vector.enable {
      serviceConfig.LoadCredential = "grafana:${config.sops.secrets."vector".path}";
    };

    # Vector configuration for shipping logs and metrics
    services.vector = mkIf cfg.vector.enable {
      enable = true;
      journaldAccess = true;
      settings = {
        # Enable API for debugging
        api = {
          enabled = true;
          address = "127.0.0.1:8686";
        };

        # Configure secrets provider for SOPS integration
        secret = {
          grafana = {
            type = "file";
            path = "/run/credentials/vector.service/grafana";
          };
        };

        # Enable internal metrics and logging
        data_dir = "/var/lib/vector";
        log_schema = {
          host_key = "host";
          message_key = "message";
          timestamp_key = "timestamp";
        };

        # Sources
        sources = {
          # System journal logs
          journald = {
            type = "journald";
            journal_directory = "/var/log/journal";
            current_boot_only = false;
          };

          # Prometheus metrics from local exporters
          prometheus_scrape = {
            type = "prometheus_scrape";
            endpoints =
              [
                "http://${cfg.exporters.listenAddress}:9100/metrics" # node-exporter
              ]
              ++ optionals cfg.exporters.bind [
                "http://${cfg.exporters.listenAddress}:9119/metrics" # bind-exporter
              ]
              ++ optionals cfg.exporters.frr [
                "http://${cfg.exporters.listenAddress}:9342/metrics" # frr-exporter
              ];
            scrape_interval_secs = 30;
          };
        };

        # Transforms
        transforms = {
          # Add common labels to logs
          log_labels = {
            type = "remap";
            inputs = ["journald"];
            source = ''
              .hostname = "${config.networking.hostName}"
              .fqdn = "${config.networking.hostName}.${config.networking.domain}"

              # Ensure _SYSTEMD_UNIT field exists with fallback
              if !exists(._SYSTEMD_UNIT) {
                ._SYSTEMD_UNIT = "unknown"
              }

              ${concatStringsSep "\n" (mapAttrsToList (k: v: ".${k} = \"${v}\"") cfg.vector.extraLabels)}
            '';
          };

          # Add common labels to metrics
          metric_labels = {
            type = "remap";
            inputs = ["prometheus_scrape"];
            source = ''
              .tags.hostname = "${config.networking.hostName}"
              .tags.fqdn = "${config.networking.hostName}.${config.networking.domain}"

              .tags.instance = "${config.networking.hostName}.${config.networking.domain}"

              # Override nodename label with FQDN for node-exporter metrics that have it
              if exists(.tags.nodename) {
                .tags.nodename = "${config.networking.hostName}.${config.networking.domain}"
              }

              ${concatStringsSep "\n" (mapAttrsToList (k: v: ".tags.${k} = \"${v}\"") cfg.vector.extraLabels)}
            '';
          };
        };

        # Sinks
        sinks = {
          # Ship logs to Grafana Cloud Loki
          loki = {
            type = "loki";
            inputs = ["log_labels"];
            endpoint = cfg.grafana.lokiEndpoint;
            path = "/loki/api/v1/push";
            encoding = {
              codec = "json";
            };
            auth = {
              strategy = "basic";
              user = "SECRET[grafana.loki_user]";
              password = "SECRET[grafana.grafana_key]";
            };
            labels = {
              hostname = "{{ hostname }}";
              fqdn = "{{ fqdn }}";
              service = "{{ _SYSTEMD_UNIT }}";
              level = "{{ PRIORITY }}";
            };
            remove_label_fields = true;
            compression = "gzip";
            # Add request configuration for better debugging
            request = {
              timeout_secs = 60;
              retry_attempts = 3;
              retry_initial_backoff_secs = 1;
              retry_max_duration_secs = 300;
            };
          };

          # Ship metrics to Grafana Cloud Prometheus
          prometheus_remote_write = {
            type = "prometheus_remote_write";
            inputs = ["metric_labels"];
            endpoint = cfg.grafana.prometheusEndpoint;
            auth = {
              strategy = "basic";
              user = "SECRET[grafana.prom_user]";
              password = "SECRET[grafana.grafana_key]";
            };
            # Disable healthcheck as it's causing 405 errors
            healthcheck = {
              enabled = false;
            };
            # default_namespace = "nixos";
            # Add request configuration for better debugging
            request = {
              timeout_secs = 60;
              retry_attempts = 3;
              retry_initial_backoff_secs = 1;
              retry_max_duration_secs = 300;
            };
          };
        };
      };
    };

    # Prometheus exporters
    services.prometheus.exporters = {
      # Node exporter for system metrics
      node = mkIf cfg.exporters.node {
        enable = true;
        listenAddress = cfg.exporters.listenAddress;
        port = 9100;
        # network_route: default route (WAN gateway + source address) and BGP routes.
        enabledCollectors =
          ["network_route"]
          ++ optional (cfg.exporters.systemdUnits != null) "systemd";
        extraFlags = optional (cfg.exporters.systemdUnits != null) "--collector.systemd.unit-include=${escapeShellArg cfg.exporters.systemdUnits}";
      };

      # BIND DNS server metrics
      bind = mkIf cfg.exporters.bind {
        enable = true;
        listenAddress = cfg.exporters.listenAddress;
        port = 9119;
        bindURI = "http://127.0.0.1:8053/";
        # nixpkgs' BIND is built with libxml2 but not json-c, so the JSON
        # statistics endpoint (the exporter module's default) does not exist.
        bindVersion = "xml";
      };

      # FRR routing metrics
      frr = mkIf cfg.exporters.frr {
        enable = true;
        listenAddress = cfg.exporters.listenAddress;
        port = 9342;
        user = "frr";
        group = "frr";
        enabledCollectors = [
          "bgp"
        ];
        # On by default in frr_exporter, but routers run only bgpd: without
        # bfdd/ospfd every scrape logged "dial unix .../bfdd.vty: no such file".
        disabledCollectors = [
          "bfd"
          "ospf"
        ];
      };

      # Kea DHCPv4 lease/pool statistics (statistic-get-all over the control socket)
      kea = mkIf cfg.exporters.kea {
        enable = true;
        listenAddress = cfg.exporters.listenAddress;
        port = 9547;
        targets = [config.services.kea.dhcp4.settings.control-socket.socket-name];
      };
    };

    # The exporter shares kea's DynamicUser and /run/kea; keep the directory at
    # the mode kea itself uses (Kea 3 refuses insecure socket directories)
    # instead of systemd's default 0755 for the exporter's RuntimeDirectory.
    systemd.services.prometheus-kea-exporter = mkIf cfg.exporters.kea {
      serviceConfig.RuntimeDirectoryMode = "0750";
    };

    # Firewall configuration - only allow local access to exporters. With a
    # non-loopback listenAddress the exporters are expected to sit on a trusted
    # interface, and the (redundant: lo is always accepted) rules are skipped so
    # enabling this on a router does not reload its firewall.
    networking.firewall = mkIf (hasPrefix "127." cfg.exporters.listenAddress) {
      interfaces.lo = {
        allowedTCPPorts =
          [
            9100 # node-exporter
            8686 # vector-api
          ]
          ++ optionals cfg.exporters.bind [
            9119 # bind-exporter
            8053 # bind statistics
          ]
          ++ optionals cfg.exporters.frr [
            9342 # frr-exporter
          ]
          ++ optionals cfg.exporters.kea [
            9547 # kea-exporter
          ];
      };
    };

    # Journal -> remote syslog. Forward only: nothing is written to /var/log,
    # the journal stays the local store.
    services.rsyslogd = mkIf cfg.syslog.enable {
      enable = true;
      defaultConfig = "";
      extraConfig = ''
        # Do not drop bursts (e.g. BIND query logging) at the local socket.
        $SystemLogRateLimitInterval 0
        *.info action(type="omfwd" target="${cfg.syslog.host}" port="${toString cfg.syslog.port}" protocol="udp" template="RSYSLOG_TraditionalForwardFormat")
      '';
    };

    # NetFlow export. Capture only (no promiscuous mode, nothing injected), so
    # a failure here can not affect forwarding; pcap drops under load are fine.
    systemd.services.softflowd = mkIf cfg.flows.enable {
      description = "NetFlow exporter (softflowd) on ${cfg.flows.interface}";
      wantedBy = ["multi-user.target"];
      wants = ["network-online.target"];
      after = ["network-online.target" "sys-subsystem-net-devices-${cfg.flows.interface}.device"];
      serviceConfig = {
        ExecStart = concatStringsSep " " ([
            "${pkgs.softflowd}/bin/softflowd"
            "-d" # foreground
            "-N" # no promiscuous mode
            "-i ${cfg.flows.interface}"
            "-n ${cfg.flows.collector}"
            "-v ${cfg.flows.version}"
            "-T vlan" # 5-tuple + VLAN id
            "-t maxlife=${toString cfg.flows.maxLife}"
            "-p /run/softflowd/softflowd.pid"
            "-c /run/softflowd/softflowd.ctl"
          ]
          ++ optional (cfg.flows.samplingRate > 1) "-s ${toString cfg.flows.samplingRate}"
          ++ [(escapeShellArg cfg.flows.filter)]);
        Restart = "always";
        RestartSec = "10s";
        DynamicUser = true;
        RuntimeDirectory = "softflowd";
        AmbientCapabilities = ["CAP_NET_RAW"];
        CapabilityBoundingSet = ["CAP_NET_RAW"];
        NoNewPrivileges = true;
        Nice = 10;
        MemoryMax = "256M";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_PACKET" "AF_NETLINK"];
        SystemCallArchitectures = "native";
      };
    };
  };
}
