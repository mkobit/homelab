{ config, lib, ... }:

let
  cfg = config.homelab.secrets;
  appCredentials = config.homelab.appCredentials or { };
in
{
  options.homelab.secrets = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable SOPS runtime secret decryption into /run/secrets.";
    };

    ageKeyFile = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/sops-nix/key.txt";
      description = "Path to the host age private key file used by sops-nix at boot.";
    };

    defaultSopsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Default SOPS-encrypted secrets file path; null until secrets are provisioned.";
    };
  };

  config = lib.mkIf cfg.enable {
    # BR-03: decrypt runtime secrets into /run/secrets/<name> (in-memory tmpfs/ramfs).
    # Never commit private age keys or plaintext secrets to Git.
    sops = {
      age = {
        keyFile = cfg.ageKeyFile;
        sshKeyPaths = [ ];
      };
      gnupg.sshKeyPaths = [ ];
      defaultSopsFile = lib.mkIf (cfg.defaultSopsFile != null) cfg.defaultSopsFile;
      secrets = lib.mapAttrs (_: restartUnits: {
        inherit (appCredentials) sopsFile;
        inherit restartUnits;
      }) (appCredentials.sopsSecrets or { });
    };
  };
}
