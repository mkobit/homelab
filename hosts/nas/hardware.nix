{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab;
  vendorId = "0764";
  productId = "0501";
in
{
  options.homelab = {
    ups.enable = lib.mkEnableOption "CyberPower CP850PFCLCD shutdown protection";
    openrgb.enable = lib.mkEnableOption "switching off RGB LEDs at NAS startup";
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.ups.enable {
      # Set sops.secrets.nut-monitor.sopsFile or the host's SOPS default file
      # to an encrypted file that contains the nut-monitor key before enabling.
      sops.secrets.nut-monitor.restartUnits = [
        "upsmon.service"
        "upsd.service"
      ];

      power.ups = {
        enable = true;
        mode = "standalone";
        openFirewall = false;
        upsd = {
          listen = [ { address = "127.0.0.1"; } ];
          # The default 15-second timeout leaves no margin for the UPS polling interval.
          extraConfig = "MAXAGE 30";
        };
        ups.cyberpower = {
          driver = "usbhid-ups";
          port = "auto";
          directives = [
            "vendorid = ${vendorId}"
            "productid = ${productId}"
            # CyberPower truncates the delay to whole minutes.
            "offdelay = 120"
            "ondelay = 0"
            "pollonly"
            "pollinterval = 15"
          ];
        };
        users.monitor = {
          upsmon = "primary";
          passwordFile = config.sops.secrets.nut-monitor.path;
        };
        upsmon.monitor.cyberpower = {
          system = "cyberpower@127.0.0.1";
          user = "monitor";
          type = "primary";
        };
      };

      services.udev.extraRules = ''
        ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="${vendorId}", ATTR{idProduct}=="${productId}", ATTR{power/control}="on"
      '';
    })

    (lib.mkIf cfg.openrgb.enable {
      boot.kernelModules = [
        "i2c-dev"
        "i2c-piix4"
      ];

      # Run locally once at boot to avoid starting the OpenRGB SDK server.
      systemd.services.openrgb-off = {
        description = "Switch off NAS RGB LEDs";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-modules-load.service" ];
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "OpenRGB";
          StateDirectoryMode = "0700";
          PrivateNetwork = true;
          ExecStart = "${lib.getExe pkgs.openrgb} --config /var/lib/OpenRGB --noautoconnect --color 000000";
        };
      };
    })
  ];
}
