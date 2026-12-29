{
  pkgs,
  fixture,
  productionModule,
}:

let
  bootDevice = "/dev/disk/by-id/synthetic-nas-boot";

  productionFor =
    hardwareSettings:
    fixture.extendModules {
      modules = [
        productionModule
        hardwareSettings
      ];
    };

  hasProductionOutput =
    configuration: builtins.hasAttr "homelabProduction" configuration.config.system.build;

  productionOutputEvaluates =
    hardwareSettings:
    let
      production = productionFor hardwareSettings;
    in
    (builtins.tryEval production.config.system.build.homelabProduction.drvPath).success;

  validProduction = productionFor {
    networking.hostId = "1234abcd";
    homelab.storage.bootDevice = bootDevice;
  };
in
assert builtins.isString fixture.config.system.build.toplevel.drvPath;
assert !(hasProductionOutput fixture);
assert !(productionOutputEvaluates { networking.hostId = "1234abcd"; });
assert
  !(productionOutputEvaluates {
    networking.hostId = "DEADBEEF";
    homelab.storage.bootDevice = bootDevice;
  });
assert !(productionOutputEvaluates { homelab.storage.bootDevice = bootDevice; });
# An app without credentials from sops can be open to the first visitor (ADR 0017).
assert
  !(productionOutputEvaluates {
    networking.hostId = "1234abcd";
    homelab.storage.bootDevice = bootDevice;
    homelab.navidrome.enable = true;
  });
assert productionOutputEvaluates {
  networking.hostId = "1234abcd";
  homelab = {
    storage.bootDevice = bootDevice;
    navidrome.enable = true;
    appCredentials = {
      enable = true;
      sopsFile = ./nas-production.nix;
    };
  };
};
assert (hasProductionOutput validProduction);
assert
  validProduction.config.system.build.homelabProduction.drvPath
  == validProduction.config.system.build.toplevel.drvPath;
pkgs.runCommand "nas-production-check" { } "touch $out"
