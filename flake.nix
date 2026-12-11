{
  description = "Homelab NixOS infrastructure";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      sops-nix,
      disko,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      nasModules = [
        ./hosts/nas
        ./modules/firewall.nix
        ./modules/vpn-netns.nix
        sops-nix.nixosModules.sops
        disko.nixosModules.disko
      ];
    in
    {
      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          sops
          age
          shellcheck
          bats
          actionlint
          zizmor
          gitleaks
          nixfmt
          statix
          deadnix
        ];
      };

      nixosModules = {
        backups = ./modules/backups.nix;
        bazarr = ./modules/bazarr.nix;
        firewall = ./modules/firewall.nix;
        jellyfin = ./modules/jellyfin.nix;
        tailscale = ./modules/tailscale.nix;
        tailscale-sidecar = ./modules/tailscale-sidecar.nix;
        torrent-stack = ./modules/torrent-stack.nix;
      };

      nixosConfigurations = {
        nas = nixpkgs.lib.nixosSystem {
          inherit system;
          modules = nasModules;
        };

        nas-vm = nixpkgs.lib.nixosSystem {
          inherit system;
          modules = nasModules ++ [
            ./modules/tailscale-sidecar.nix
            ./hosts/nas-vm
          ];
        };
      };

      packages.${system}.nas-vm = self.nixosConfigurations.nas-vm.config.system.build.vm;

      apps.${system}.nas-vm = {
        type = "app";
        program = "${self.packages.${system}.nas-vm}/bin/run-nas-vm-vm";
      };

      checks.${system} = {
        nixfmt =
          pkgs.runCommand "nixfmt-check"
            {
              nativeBuildInputs = [ pkgs.nixfmt ];
            }
            ''
              find ${self} -name '*.nix' -exec nixfmt --check {} +
              touch $out
            '';

        statix =
          pkgs.runCommand "statix-check"
            {
              nativeBuildInputs = [ pkgs.statix ];
            }
            ''
              statix check ${self}
              touch $out
            '';

        deadnix =
          pkgs.runCommand "deadnix-check"
            {
              nativeBuildInputs = [ pkgs.deadnix ];
            }
            ''
              deadnix --fail ${self}
              touch $out
            '';

        vm-smoke = pkgs.testers.runNixOSTest {
          name = "nas-vm-smoke";

          nodes.nas =
            { config, ... }:
            {
              imports = nasModules;

              # Verify storage options remain abstract before hardware procurement.
              assertions = [
                {
                  assertion = config.homelab.storage.bootDevice == null;
                  message = "homelab.storage.bootDevice must remain null before procurement";
                }
                {
                  assertion = config.homelab.storage.dataPoolDevices == [ ];
                  message = "homelab.storage.dataPoolDevices must remain empty before procurement";
                }
              ];
            };

          testScript = ''
            nas.wait_for_unit("multi-user.target")
            nas.succeed("nft list ruleset | grep -q '41641'")
            nas.succeed("podman --version")
            nas.succeed("command -v zpool")
            nas.succeed("systemctl is-enabled smartd.service")
            nas.succeed("systemctl is-enabled tailscaled.service")
            nas.succeed("systemctl is-enabled tailscale-key-expiry-check.timer")
          '';
        };

        vm-security = import ./tests/vm-security.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          vpnNetnsModule = ./modules/vpn-netns.nix;
        };

        vm-secrets = import ./tests/vm-secrets.nix {
          inherit pkgs;
          sopsModule = sops-nix.nixosModules.sops;
          secretsModule = ./modules/secrets.nix;
        };

        vm-tailscale = import ./tests/vm-tailscale.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          tailscaleModule = ./modules/tailscale.nix;
        };

        vm-tailscale-sidecar = import ./tests/vm-tailscale-sidecar.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          tailscaleModule = ./modules/tailscale.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
        };

        vm-harness = import ./tests/vm-harness.nix {
          inherit pkgs nasModules;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
          nasVmModule = ./hosts/nas-vm;
        };

        vm-backup-restore = import ./tests/vm-backup-restore.nix {
          inherit pkgs;
          sopsModule = sops-nix.nixosModules.sops;
          secretsModule = ./modules/secrets.nix;
          backupsModule = ./modules/backups.nix;
        };

        vm-torrent-vpn = import ./tests/vm-torrent-vpn.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          vpnNetnsModule = ./modules/vpn-netns.nix;
          torrentStackModule = ./modules/torrent-stack.nix;
        };

        vm-jellyfin = import ./tests/vm-jellyfin.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          tailscaleModule = ./modules/tailscale.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
          jellyfinModule = ./modules/jellyfin.nix;
        };

        vm-bazarr = import ./tests/vm-bazarr.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          tailscaleModule = ./modules/tailscale.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
          backupsModule = ./modules/backups.nix;
          jellyfinModule = ./modules/jellyfin.nix;
          bazarrModule = ./modules/bazarr.nix;
        };
      };
    };
}
