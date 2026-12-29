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
    ../../personalities/server/kubernetes-worker/ryzen-tsc.nix
    ./disks.nix
  ];

  networking.hostName = "worker-3";
  networking.domain = "qgr1.rabbito.tech";
  system.stateVersion = "24.11";
  facter.reportPath = ./facter.json;

  fileSystems."/persist".neededForBoot = true;
}
