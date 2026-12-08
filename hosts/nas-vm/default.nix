{ lib, modulesPath, ... }:

{
  imports = [
    "${modulesPath}/virtualisation/qemu-vm.nix"
  ];

  networking.hostName = lib.mkForce "nas-vm";

  # Headless QEMU VM defaults for local evaluation and verification without hardware.
  virtualisation = {
    graphics = lib.mkDefault false;
    memorySize = lib.mkDefault 2048;
    cores = lib.mkDefault 2;
    diskSize = lib.mkDefault 4096;
  };

  # Mock tmpfs media storage so local VM runs and NixOS VM tests need zero hardware device paths.
  systemd.mounts = [
    {
      what = "tmpfs";
      where = "/var/lib/media";
      type = "tmpfs";
      options = "mode=0755,size=512M";
      wantedBy = [ "local-fs.target" ];
    }
  ];

  systemd.tmpfiles.rules = [
    "d /var/lib/media/movies 0755 root root -"
    "d /var/lib/media/tv 0755 root root -"
    "d /var/lib/media/downloads 0755 root root -"
    "d /var/lib/media/config 0755 root root -"
  ];

  # Strictly scoped to the local VM profile so testing needs zero plaintext passwords (BR-03).
  services.getty.autologinUser = "root";

  # Loopback-only mock Tailscale sidecar so sidecar units start cleanly offline without credentials.
  homelab.tailscaleSidecars.smoke = {
    enable = true;
    hostname = "smoke";
    upstreamHost = "127.0.0.1";
    upstreamPort = 8096;
    tags = [ "tag:media" ];
    authKeyFile = null;
  };
}
