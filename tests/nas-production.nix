{
  pkgs,
  fixture,
  productionModule,
}:

let
  productionEvaluates =
    hardwareSettings:
    let
      production = fixture.extendModules {
        modules = [
          productionModule
          hardwareSettings
        ];
      };
    in
    (builtins.tryEval production.config.system.build.toplevel.drvPath).success;

  bootDevice = "/dev/disk/by-id/synthetic-nas-boot";
in
assert builtins.isString fixture.config.system.build.toplevel.drvPath;
assert !(productionEvaluates { homelab.storage.bootDevice = bootDevice; });
assert
  !(productionEvaluates {
    networking.hostId = "DEADBEEF";
    homelab.storage.bootDevice = bootDevice;
  });
assert !(productionEvaluates { networking.hostId = "1234abcd"; });
assert productionEvaluates {
  networking.hostId = "1234abcd";
  homelab.storage.bootDevice = bootDevice;
};
pkgs.runCommand "nas-production-check" { } "touch $out"
