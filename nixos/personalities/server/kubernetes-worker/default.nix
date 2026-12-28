{
  lib,
  pkgs,
  config,
  inputs,
  ...
}: {
  imports = [
    ../ups/client.nix
    # Provides linuxPackages_cachyos-server and the nyx-cache substituter.
    inputs.chaotic.nixosModules.default
  ];

  # Ceph needs Linux 7.0+ for aes256k CSI keys. 7.2+ also needs Cilium 1.20.2 or
  # newer: older agents crash on startup (cilium/cilium#48016).
  boot.kernelPackages = lib.mkForce pkgs.linuxPackages_cachyos-server;

  # Disk hygiene. Workers have one root filesystem shared by /nix, containerd
  # images and /var/lib/rook (Ceph mon data: Ceph warns below 30% free). Nightly
  # auto-upgrades plus manual switches piled up generations under the base
  # weekly "--keep 5" policy (worker-4's 124 GB disk hit MON_DISK_LOW).
  programs.nh.clean = {
    dates = "daily";
    extraArgs = lib.mkForce "--keep 3 --keep-since 3d";
  };
  nix.settings = {
    # Garbage-collect automatically during builds/switches when free space is low.
    min-free = 10 * 1024 * 1024 * 1024; # start below 10 GiB free
    max-free = 30 * 1024 * 1024 * 1024; # stop once 30 GiB is free
  };
  sops.secrets = {
    qgr1-ca = {
      sopsFile = ../../../../secrets/users.yaml;
      path = "/var/lib/kubelet/pki/ca.crt";
      mode = "0644";
      owner = "root";
      group = "root";
      restartUnits = ["docker-kubelet.service"];
    };
    qgr1-bootstrap-kubeconfig = {
      sopsFile = ../../../../secrets/users.yaml;
      path = "/var/lib/kubernetes/bootstrap-kubeconfig";
      mode = "0600";
      owner = "root";
      group = "root";
      restartUnits = ["docker-kubelet.service"];
    };
  };

  virtualisation.containerd = {
    enable = true;
    settings = {
      version = 2;
      plugins."io.containerd.grpc.v1.cri" = {
        sandbox_image = "registry.k8s.io/pause:3.9";
        registry.config_path = "/etc/containerd/certs.d";
        containerd = {
          discard_unpacked_layers = false;
          runtimes.runc = {
            runtime_type = "io.containerd.runc.v2";
            options.SystemdCgroup = true;
          };
        };
        cni = {
          bin_dir = "/opt/cni/bin";
          conf_dir = "/etc/cni/net.d";
        };
      };
    };
  };

  virtualisation.oci-containers = {
    backend = "docker";
    containers.kubelet = {
      # TODO: Build our own image
      image = "ghcr.io/siderolabs/kubelet:v1.37.4";
      autoStart = true;
      extraOptions = [
        "--network=host"
        "--pid=host"
        "--privileged"
      ];
      volumes = [
        # Kubelet reads its config and resolv.conf straight from the store
        # (see cmd and resolvConf). Do NOT go through /etc/kubernetes ->
        # /etc/static: docker resolves the /etc/static symlink once at container
        # start, pinning that generation's etc store path. Once GC removed it the
        # mount went empty and every new pod sandbox failed with "open
        # /etc/kubernetes/resolv.conf: no such file or directory" (2026-12-23).
        "/nix/store:/nix/store:ro"
        "/etc/kubernetes:/etc/kubernetes:ro"
        "/var/lib/kubelet:/var/lib/kubelet:rshared"
        "/var/lib/kubernetes:/var/lib/kubernetes"
        "/run:/run"
        "/var/lib/containerd:/var/lib/containerd"
        "/opt/cni/bin:/opt/cni/bin"
        "/etc/cni/net.d:/etc/cni/net.d"
        "/etc/machine-id:/etc/machine-id:ro"
        "/etc/os-release:/etc/os-release:ro"
        "/etc/resolv.conf:/etc/resolv.conf:ro"
        "/sys/fs/cgroup:/sys/fs/cgroup:rw"
        "/var/log:/var/log"
      ];
      cmd = [
        "--config=${config.environment.etc."kubernetes/kubelet-config.yaml".source}"
        "--bootstrap-kubeconfig=/var/lib/kubernetes/bootstrap-kubeconfig"
        "--kubeconfig=/var/lib/kubelet/kubeconfig"
        "--hostname-override=${config.networking.hostName}"
        "--node-labels=node.kubernetes.io/worker="
      ];
    };
  };

  # Config changes restart kubelet on their own: the store paths are in cmd,
  # so a new path changes the unit's start script. Safe on a switch: scuttle's
  # stop gate skips the drain. The /etc/kubernetes copies are for humans only.

  # Resolver file handed to pods with dnsPolicy Default (CoreDNS forwards to
  # these nameservers) and used for the host part of every pod's search list.
  # The node's own resolv.conf searches qgr1.rabbito.tech and
  # mole-bowfin.ts.net; with ndots:5 every pod lookup (api.github.com,
  # grafana-headless.monitoring.svc.cluster.local, ...) was first tried with
  # those suffixes and forwarded to fw1, which made ~95% of BIND's answers
  # NXDOMAIN. Pods only need the cluster search domains.
  environment.etc."kubernetes/resolv.conf".text = ''
    nameserver 10.20.99.1
    options edns0
  '';

  # crictl configuration
  environment.etc."crictl.yaml".text = lib.generators.toYAML {} {
    runtime-endpoint = "unix:///run/containerd/containerd.sock";
    image-endpoint = "unix:///run/containerd/containerd.sock";
    timeout = 10;
    debug = false;
  };

  # TODO: Make stable
  # Workers upgrade one hour apart (worker-N at 0N:40 UTC) so a kubelet
  # restart never drains more than one node at a time.
  system.autoUpgrade = let
    index = builtins.match ".*-([0-9]+)" config.networking.hostName;
    hour =
      if index == null
      then 4
      else lib.mod (lib.toInt (builtins.head index)) 24;
  in {
    enable = true;
    flake = "github:anthr76/snowflake";
    operation = "switch";
    persistent = true;
    dates = "*-*-* ${lib.fixedWidthString 2 "0" (toString hour)}:40:00";
    randomizedDelaySec = "0";
  };

  # Kubelet configuration file
  environment.etc."kubernetes/kubelet-config.yaml".text = lib.generators.toYAML {} {
    apiVersion = "kubelet.config.k8s.io/v1beta1";
    kind = "KubeletConfiguration";

    authentication = {
      anonymous.enabled = false;
      webhook = {
        enabled = true;
        cacheTTL = "2m";
      };
      x509.clientCAFile = "/var/lib/kubelet/pki/ca.crt";
    };

    authorization = {
      mode = "Webhook";
      webhook.cacheAuthorizedTTL = "5m";
      webhook.cacheUnauthorizedTTL = "30s";
    };

    rotateCertificates = true;
    serverTLSBootstrap = true;

    cgroupDriver = "systemd";

    featureGates = {
      RotateKubeletServerCertificate = true;
    };

    clusterDNS = ["10.96.0.10"];
    # Store path, not /etc/kubernetes/resolv.conf: kubelet reopens this on
    # every pod sandbox creation (see the volumes comment above).
    resolvConf = "${config.environment.etc."kubernetes/resolv.conf".source}";
    clusterDomain = "cluster.local";
    containerRuntimeEndpoint = "unix:///run/containerd/containerd.sock";

    enableDebuggingHandlers = true;
    healthzBindAddress = "127.0.0.1";
    healthzPort = 10248;

    maxPods = 110;
    podsPerCore = 0;

    # Images live on the root filesystem shared with /nix and Ceph mon data;
    # start image GC well before the 85% default.
    imageGCHighThresholdPercent = 70;
    imageGCLowThresholdPercent = 60;
    evictionHard = {
      "memory.available" = "100Mi";
      "nodefs.available" = "10%";
      "nodefs.inodesFree" = "5%";
      "imagefs.available" = "15%";
    };
  };

  boot.kernelModules = ["br_netfilter" "overlay" "rbd" "nbd"];

  boot.kernel.sysctl = {
    # Kubernetes networking
    "net.bridge.bridge-nf-call-iptables" = lib.mkDefault 1;
    "net.bridge.bridge-nf-call-ip6tables" = lib.mkDefault 1;
    "net.ipv4.ip_forward" = lib.mkDefault 1;
    "net.ipv6.conf.all.forwarding" = lib.mkDefault 1;

    # Network performance tuning
    "net.core.default_qdisc" = lib.mkDefault "fq";
    "net.core.rmem_max" = lib.mkDefault 67108864; # 64 MB for high-throughput apps (cloudflared QUIC, etc)
    "net.core.wmem_max" = lib.mkDefault 67108864; # 64 MB
    "net.ipv4.tcp_congestion_control" = lib.mkDefault "bbr";
    "net.ipv4.tcp_fastopen" = lib.mkDefault 3;
    "net.ipv4.tcp_mtu_probing" = lib.mkDefault 1;
    "net.ipv4.tcp_rmem" = lib.mkDefault "4096 87380 33554432";
    "net.ipv4.tcp_window_scaling" = lib.mkDefault 1;
    "net.ipv4.tcp_wmem" = lib.mkDefault "4096 65536 33554432";

    # ARP cache tuning for large number of pods
    "net.ipv4.neigh.default.gc_thresh1" = lib.mkDefault 4096;
    "net.ipv4.neigh.default.gc_thresh2" = lib.mkDefault 8192;
    "net.ipv4.neigh.default.gc_thresh3" = lib.mkDefault 16384;

    # NFS client tuning
    "sunrpc.tcp_max_slot_table_entries" = lib.mkDefault 128;
    "sunrpc.tcp_slot_table_entries" = lib.mkDefault 128;

    # User namespaces for rootless containers
    "user.max_user_namespaces" = lib.mkDefault 11255;

    # Huge pages for performance
    "vm.nr_hugepages" = lib.mkDefault 1024;
  };

  # TODO: Should we care about this?
  networking.firewall.enable = lib.mkForce false;

  # One DHCP client only. The base personality enables NetworkManager and NixOS
  # also runs dhcpcd (networking.useDHCP), so both leased the uplink. NM's
  # internal client holds a UDP socket connected to the DHCP server, which the
  # kernel prefers for unicast replies: dhcpcd never saw its renew ACKs and
  # fell back to a broadcast rebind every ~33 min ("failed to renew DHCP,
  # rebinding"). Servers need neither NM's roaming nor it poking at Cilium's
  # interfaces; keep dhcpcd, like the router personality does.
  networking.networkmanager.enable = lib.mkForce false;
  # dhcpcd only on the physical uplink. Unrestricted it claims every Cilium
  # interface (cilium_host, cilium_net, each pod's lxc*) and assigns IPv4LL
  # 169.254.x/16 addresses and routes to them. Uplinks are enp*/ens* (en*).
  networking.dhcpcd.allowInterfaces = ["en*"];
  # Keep the uplink address when dhcpcd stops or restarts (e.g. on a switch).
  # Without this the address vanishes for a moment and the kernel flushes every
  # route via 192.168.8.x, including Cilium's per-node pod CIDR routes, which
  # Cilium did not fully reinstall (cross-node pod traffic broke, 2026-12-01).
  networking.dhcpcd.persistent = true;

  environment.systemPackages = with pkgs; [
    cri-tools
    cni-plugins
    # TODO: Audit if this is needed even.
    # TODO: https://github.com/NixOS/nixpkgs/pull/466427
    inputs.nixpkgs-stable.legacyPackages.${pkgs.stdenv.hostPlatform.system}.ceph-client
  ];

  systemd.tmpfiles.rules = [
    "d /var/lib/kubernetes 0750 root root -"
    "d /var/lib/kubelet 0750 root root -"
    "d /var/lib/kubelet/pki 0750 root root -"
    "d /var/lib/kubelet/plugins 0750 root root -"
    "d /var/lib/kubelet/pods 0750 root root -"
    "d /var/lib/kubelet/plugins_registry 0750 root root -"
    "d /opt/cni/bin 0755 root root -"
  ];

  # Ensure CNI plugins are symlinked
  system.activationScripts.cni-plugins = {
    text = ''
      mkdir -p /opt/cni/bin
      for plugin in ${pkgs.cni-plugins}/bin/*; do
        ln -sf "$plugin" /opt/cni/bin/
      done
    '';
    deps = [];
  };

  swapDevices = lib.mkForce [];
  zramSwap.enable = lib.mkForce false;

  # Check if reboot is needed after activation
  # Compares booted kernel with new kernel - only kernel changes trigger sentinel
  system.activationScripts.needsreboot = {
    supportsDryActivation = true;
    text = ''
      booted="/run/booted-system"
      if [[ -e "$booted" ]]; then
        booted_kernel=$(readlink -f "$booted/kernel")
        new_kernel=$(readlink -f "$systemConfig/kernel")

        if [[ "$booted_kernel" != "$new_kernel" ]]; then
          echo -e "\033[33m>>> Reboot required: kernel changed\033[0m"
          echo "NixOS: booted kernel $booted_kernel, current $new_kernel" > /var/run/reboot-required
        else
          rm -f /var/run/reboot-required
        fi
      fi
    '';
  };

  services.scuttle = {
    enable = true;
    platform = null;
    kubeconfigPath = "/var/lib/kubelet/kubeconfig";
    nodeName = config.networking.hostName;
    kubeletService = "docker-kubelet.service";
    drain = true;
    delete = true;
    # Deleting the Node hands it a new podCIDR on re-registration; restart
    # whatever the drain left behind (Cilium agent included) so it picks it up.
    clearPodsOnDelete = true;
    uncordon = true;

    logLevel = "info";
  };

  environment.persistence."/persist" = {
    directories = [
      "/var/lib/containerd"
      "/etc/cni"
      "/var/lib/rook"
      # TODO: Audit this?
      "/opt/cni/bin"
    ];
  };
}
