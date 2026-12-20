{
  lib,
  pkgs,
  inputs,
  config,
  ...
}: {
  imports = [
    ../../personalities/server/default.nix
    ../../personalities/server/tailscale.nix
    ../../personalities/server/ups/server.nix
    ../../personalities/base
    ./disks.nix
    inputs.disko.nixosModules.disko
  ];
  networking.hostName = "fw1";
  networking.domain = "qgr1.rabbito.tech";
  system.stateVersion = "23.11";
  nixpkgs.hostPlatform = "x86_64-linux";
  boot.initrd.availableKernelModules = ["xhci_pci" "ahci" "nvme" "usb_storage" "usbhid" "sd_mod"];
  facter.reportPath = ./facter.json;
  boot.initrd.kernelModules = [];
  boot.kernelModules = ["kvm-intel"];
  boot.extraModulePackages = [];
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;

  # WAN is an active-backup bond named `wan` (the router module's default
  # wanInterface, so dhcpcd/NAT/firewall and the Grafana `device="wan"` panels
  # are unchanged). Members (renamed in udevRules below):
  #   wansfp    X553 SFP+ + 10GBASE-T module, 10G: preferred whenever it has link
  #   wancopper I226-V RJ45, 2.5G max: the original WAN port, now the fallback
  # Only one member carries traffic; miimon notices a cable move within ~100 ms,
  # so the ONT cable can be moved either way with no config change. The bond
  # keeps wancopper's MAC so the ISP sees the same device (same DHCP lease and
  # public IP). Keep it after the 5 Gbit cutover: if the copper SFP+ module
  # dies, moving the cable back to wancopper is the whole fix.
  networking.bonds.wan = {
    interfaces = ["wancopper" "wansfp"];
    driverOptions = {
      mode = "active-backup";
      miimon = "100";
      primary = "wansfp";
      primary_reselect = "always";
      fail_over_mac = "none";
    };
  };
  networking.interfaces.wan.macAddress = "20:7c:14:f8:4a:d4";

  # Router observability for the qgr1 cluster (Grafana "qgr1 Network / Router"),
  # not Grafana Cloud: the cluster scrapes the exporters over vlan8 (trusted)
  # and receives logs and flows on its LoadBalancer IPs. Router.nix turns on
  # the node, bind, kea and frr exporters. Infra side: k8s/base/monitoring/network-o11y.
  services.observability = {
    enable = true;
    vector.enable = false;
    exporters.listenAddress = "192.168.8.1";
    # Journal (incl. BIND query log, Kea, firewall refusals, upsmon) -> Alloy -> Loki, job="syslog" host="fw1".
    syslog = {
      enable = true;
      host = "10.45.0.5";
      port = 1514;
    };
    # Internet flows on the LAN trunk (all VLANs) -> goflow2 + GeoIP -> Loki, job="netflow".
    flows = {
      enable = true;
      interface = "lan";
      collector = "10.45.0.7:2055";
    };
  };

  services.router = {
    enable = true;
    domain = "qgr1.rabbito.tech";
    # Remote site: deploy with `nixos-rebuild boot` + reboot; a generation whose
    # first boot can't reach the internet over WAN rolls back on its own.
    wanBootCheck.enable = true;
    dnsQueryLog.enable = true;
    unifiDiscovery = {
      enable = true;
      controllerAddress = "10.45.0.6";
    };
    # DRIVERS=="?*" limits these to physical NICs: the `wan` bond carries
    # wancopper's MAC and the vlanN interfaces carry lan's, and neither may be
    # renamed by them.
    udevRules = ''
      SUBSYSTEM=="net", ACTION=="add", DRIVERS=="?*", ATTR{address}=="20:7c:14:f8:4a:d5", NAME="lan"
      # The original WAN port (20:7c:14:f8:4a:d0) is blown; WAN moved to the
      # spare port next to lan. Keep the dead port renamed so it never claims "wan".
      SUBSYSTEM=="net", ACTION=="add", DRIVERS=="?*", ATTR{address}=="20:7c:14:f8:4a:d4", NAME="wancopper"
      SUBSYSTEM=="net", ACTION=="add", DRIVERS=="?*", ATTR{address}=="20:7c:14:f8:4a:d6", NAME="wansfp"
      SUBSYSTEM=="net", ACTION=="add", DRIVERS=="?*", ATTR{address}=="20:7c:14:f8:4a:d0", NAME="wandead"
      SUBSYSTEM=="net", ACTION=="add", DRIVERS=="?*", ATTR{address}=="20:7c:14:f8:4a:d1", NAME="oob"
    '';
    enableLan = true;
    lanInterface = "lan";
    lanSubnet = "192.168.6.0/24";
    lanAddress = "192.168.6.1";
    enableOob = true;
    oobInterface = "oob";
    oobSubnet = "10.10.10.0/24";
    oobAddress = "10.10.10.1";

    # WAN -> k8s LoadBalancer IPs (Cilium LB IPAM, routed here over BGP)
    portForwarding = [
      {
        protocol = "both";
        externalPort = 50469;
        internalIP = "10.45.0.10";
        internalPort = 50469;
        description = "qBittorrent incoming peers (media/qbittorrent-bittorrent LB, externalTrafficPolicy Local)";
      }
    ];

    # RFC 2136 / external-dns support
    rfc2136 = {
      enable = true;
      externalDnsZones = ["qgr1.rabbito.tech"];
      defaultTtl = 1;
    };

    fail2ban = {
      enable = true;
      banTime = "12h";
      findTime = "10m";
      maxRetry = 3;
      logLevel = "INFO";

      enabledJails = [
        "sshd"
        "router-scan"
        "router-dns-abuse"
        "router-port-scan"
      ];

      banAction = "iptables-multiport";
    };

    cloudflaredomains = [
      "fw1.qgr1.rabbito.tech"
      "qgr1.rabbito.tech"
      "cluster-0-external-gateway.qgr1.rabbito.tech"
    ];
    # TODO: Fixup
    tailscaleRoutes = [
      "192.168.8.0/24" # K8s
      "192.168.4.0/24" # Servers
      "10.20.99.0/24" # Management
      "192.168.6.0/24" # End users
      "10.45.0.0/16" # K8s BGP LoadBalancer IP range
    ];

    forwardZones = {
      "nwk3.rabbito.tech" = {
        forwarders = ["10.40.99.1"];
      };
      "nwk2.rabbito.tech" = {
        forwarders = ["10.30.99.1"];
      };
    };

    # Standard VLAN configuration
    vlans = [
      {
        id = 8;
        name = "kubernetes";
        subnet = "192.168.8.0/24";
        router = "192.168.8.1";
        enabled = true;
        staticReservations = [
          {
            hostname = "master-1";
            mac = "00:1B:21:C1:FD:C6";
            ip = "192.168.8.40";
          }
          {
            hostname = "master-2";
            mac = "80:61:5f:0d:e0:78";
            ip = "192.168.8.47";
          }
          {
            hostname = "master-3";
            mac = "80:61:5f:0d:e2:e2";
            ip = "192.168.8.60";
          }
          {
            hostname = "worker-1";
            mac = "A0:36:9F:FF:FF:FF";
            ip = "192.168.8.20";
          }
          {
            hostname = "worker-2";
            mac = "90:E2:BA:8C:70:3A";
            ip = "192.168.8.62";
          }
          {
            hostname = "worker-3";
            mac = "90:E2:BA:8C:74:98";
            ip = "192.168.8.61";
          }
          {
            hostname = "worker-4";
            mac = "90:E2:BA:44:05:B0";
            ip = "192.168.8.41";
          }
          {
            hostname = "worker-5";
            mac = "80:61:5F:03:99:23";
            ip = "192.168.8.144";
          }
        ];
      }
      {
        id = 10;
        name = "servers";
        subnet = "192.168.4.0/24";
        router = "192.168.4.1";
      }
      {
        id = 99;
        name = "management";
        subnet = "10.20.99.0/24";
        router = "10.20.99.1";
        # .2-.99 is for static and reserved addresses. The MikroTik switches set
        # theirs statically on the switch: sw-core-2 .10, sw-2 .15, sw-core-1 .20,
        # sw-access-1 .30. With the old default pool (.20-.240) Kea leased .20 to
        # worker-4's BMC and fought sw-core-1 for it.
        dhcpPool = "10.20.99.100 - 10.20.99.240";
        # BMC <-> host mapping verified from each host via local IPMI
        # (`ipmitool lan print 1`), 2026-11-27. Host ID = onboard NIC MAC
        # (also the k8s node systemUUID suffix) or, for HP, the iLO serial.
        staticReservations = [
          {
            hostname = "worker-3-bmc"; # host: worker-3 (onboard d0:50:99:de:fb:8b)
            mac = "d0:50:99:f4:37:1b";
            ip = "10.20.99.21";
          }
          {
            hostname = "worker-2-bmc"; # host: worker-2 (onboard d0:50:99:de:fa:97)
            mac = "d0:50:99:f4:37:4e";
            ip = "10.20.99.22";
          }
          {
            hostname = "worker-1-bmc"; # host: worker-1 (onboard d0:50:99:de:fa:93)
            mac = "d0:50:99:f4:37:4d";
            ip = "10.20.99.23";
          }
          {
            hostname = "worker-4-bmc"; # host: worker-4 (onboard d0:50:99:de:8e:83)
            mac = "d0:50:99:f3:f5:0f";
            ip = "10.20.99.24";
          }
          {
            hostname = "basement-ap";
            mac = "18:e8:29:99:87:9d";
            ip = "10.20.99.25";
          }
          {
            hostname = "ups";
            mac = "28:29:86:a8:35:de";
            ip = "10.20.99.31";
          }
          {
            hostname = "worker-5-bmc"; # host: worker-5 (HP DL360 Gen9 iLO, serial CZJ8110KSD)
            mac = "98:f2:b3:33:c8:b2";
            ip = "10.20.99.41";
          }
        ];
      }
      {
        id = 101;
        name = "guests";
        subnet = "192.168.12.0/24";
        router = "192.168.12.1";
      }
    ];

    dnsRecords = [
      {
        name = "cluster-0-external-gateway";
        type = "A";
        value = "10.45.0.43";
      }
      # MikroTik switches: static management IPs (VLAN 99), so no DDNS.
      {
        name = "sw-core-2";
        type = "A";
        value = "10.20.99.10";
      }
      {
        name = "sw-2";
        type = "A";
        value = "10.20.99.15";
      }
      {
        name = "sw-core-1";
        type = "A";
        value = "10.20.99.20";
      }
      {
        name = "sw-access-1";
        type = "A";
        value = "10.20.99.30";
      }
    ];
  };

  # Catch-all for the cluster LoadBalancer pool (Cilium LB IPAM, 10.45.0.0/16).
  # Announced LB IPs arrive as more-specific /32 BGP routes and still win; an
  # address nothing announces (service not deployed yet, or BGP down) is now
  # dropped here instead of following the default route out the WAN to the ISP
  # -- which is what softflowd did to NetFlow sent to a not-yet-deployed
  # collector. FRR only redistributes connected routes, so this is not
  # advertised to anyone.
  systemd.services.lb-pool-unreachable = {
    description = "Unreachable route for unannounced LoadBalancer IPs";
    wantedBy = ["multi-user.target"];
    after = ["network.target"];
    path = [pkgs.iproute2];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.iproute2}/bin/ip route replace unreachable 10.45.0.0/16 metric 4096";
      ExecStop = "${pkgs.iproute2}/bin/ip route del unreachable 10.45.0.0/16 metric 4096";
    };
  };

  # BGP daemon for K8s BGP support
  services.bgp = {
    enable = true;
    routerId = "192.168.8.1";
    localASN = 64513;
    peerGroupName = "k8s";
    peerASN = 64512;
    nextHopSelf = true;

    # BGP peers - K8s BGP speakers on worker nodes
    peers = [
      {
        address = "192.168.8.20";
        description = "K8s BGP speaker on worker-1";
      }
      {
        address = "192.168.8.62";
        description = "K8s BGP speaker on worker-2";
      }
      {
        address = "192.168.8.61";
        description = "K8s BGP speaker on worker-3";
      }
      {
        address = "192.168.8.41";
        description = "K8s BGP speaker on worker-4";
      }
      {
        address = "192.168.8.144";
        description = "K8s BGP speaker on worker-5";
      }
    ];

    logLevel = "informational";
  };
}
