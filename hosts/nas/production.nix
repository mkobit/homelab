{ config, lib, ... }:

{
  system.build.homelabProduction = config.system.build.toplevel;

  assertions = [
    {
      assertion = config.networking.hostId != null && lib.toLower config.networking.hostId != "deadbeef";
      message = "Production NAS configuration requires a unique networking.hostId.";
    }
    {
      assertion = config.homelab.storage.bootDevice != null && config.homelab.storage.bootDevice != "";
      message = "Production NAS configuration requires homelab.storage.bootDevice.";
    }
    {
      assertion = config.homelab.appNetworks.apps == { } || config.homelab.appCredentials.enable;
      message = "Production NAS configuration requires homelab.appCredentials.enable when an app is enabled (ADR 0017).";
    }
  ];
}
