{
  inputs,
  lib,
  ...
}: {
  imports = [
    inputs.disko.nixosModules.disko
    inputs.impermanence.nixosModules.impermanence
    ../../personalities/base
    ../../personalities/base/impermanence.nix
    ../../personalities/server
    ../../personalities/server/kubernetes-worker
    ./disks.nix
  ];

  networking.hostName = "worker-5";
  networking.domain = "qgr1.rabbito.tech";

  # The 10G NIC gets its name after dhcpcd would otherwise start. The late rename
  # and setup can make dhcpcd drop the uplink ("ens1f1: removing interface") and
  # never pick it up again, leaving the node without an address (2026-12-28 and
  # 2026-12-29). `wants` still lets dhcpcd start if the NIC never shows up.
  systemd.services.dhcpcd = {
    wants = ["sys-subsystem-net-devices-ens1f1.device"];
    after = ["sys-subsystem-net-devices-ens1f1.device"];
  };

  system.stateVersion = "24.11";
  facter.reportPath = ./facter.json;

  fileSystems."/persist".neededForBoot = true;
}
