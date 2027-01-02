{
  description = "Homelab NixOS infrastructure";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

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
          jq
          actionlint
          zizmor
          gitleaks
          nixfmt
          (python3.withPackages (packages: [ packages.pyyaml ]))
          statix
          deadnix
        ];
      };

      nixosModules = {
        alerting = ./modules/alerting.nix;
        app-credentials = ./modules/app-credentials.nix;
        app-networks = ./modules/app-networks.nix;
        backups = ./modules/backups.nix;
        bazarr = ./modules/bazarr.nix;
        firewall = ./modules/firewall.nix;
        immich = ./modules/immich.nix;
        jellyfin = ./modules/jellyfin.nix;
        nas-production = ./hosts/nas/production.nix;
        navidrome = ./modules/navidrome.nix;
        oci-policy = ./modules/oci-policy.nix;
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
          modules = nasModules ++ [ ./hosts/nas-vm ];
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

        # ADR 0013: catalog entries must be digest-pinned and unpinned images must fail evaluation.
        oci-image-policy =
          let
            inherit (nixpkgs) lib;
            ociImage = import ./lib/oci-image.nix { inherit lib; };
            evalImage =
              image:
              (builtins.tryEval (
                builtins.deepSeq
                  (lib.evalModules {
                    modules = [
                      {
                        options.image = lib.mkOption { type = ociImage.imageType; };
                        config.image = image;
                      }
                    ];
                  }).config.image
                  true
              )).success;
            digest = "sha256:${lib.strings.replicate 64 "a"}";
            rejected = [
              "lscr.io/linuxserver/bazarr:1.5.2"
              "lscr.io/linuxserver/bazarr:latest@${digest}"
              "lscr.io/linuxserver/bazarr@${digest}"
              "bazarr:1.5.2@${digest}"
              "lscr.io/linuxserver/bazarr:1.5.2@sha256:${lib.strings.replicate 64 "A"}"
            ];
          in
          assert lib.all ociImage.isPinned (lib.attrValues ociImage.catalog);
          assert evalImage "lscr.io/linuxserver/bazarr:1.5.2@${digest}";
          assert lib.all (image: !(evalImage image)) rejected;
          pkgs.runCommand "oci-image-policy-check" { } "touch $out";

        nas-production = import ./tests/nas-production.nix {
          inherit pkgs;
          fixture = self.nixosConfigurations.nas;
          productionModule = self.nixosModules.nas-production;
        };

        vm-smoke = pkgs.testers.runNixOSTest {
          name = "nas-vm-smoke";

          nodes.nas =
            { config, ... }:
            {
              imports = nasModules;

              # An account with no fixed number, as a person can add it.
              users.users.person.isNormalUser = true;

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
            # All media apps are off here, and their user numbers and shared media group must be reserved.
            for uid in range(2101, 2109):
                nas.succeed(f"getent passwd {uid} | grep -q '^media-{uid}:'")
                nas.succeed(f"id -u person | grep -vx {uid}")
            nas.succeed("getent group 2100 | grep -q '^media-2100:'")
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
          nasVmModule = ./hosts/nas-vm;
        };

        vm-backup-restore = import ./tests/vm-backup-restore.nix {
          inherit pkgs;
          sopsModule = sops-nix.nixosModules.sops;
          secretsModule = ./modules/secrets.nix;
          backupsModule = ./modules/backups.nix;
        };

        vm-e2e-backup-restore-dms = import ./tests/vm-e2e-backup-restore-dms.nix {
          inherit pkgs;
          sopsModule = sops-nix.nixosModules.sops;
          diskoModule = disko.nixosModules.disko;
          secretsModule = ./modules/secrets.nix;
          storageOptionsModule = ./hosts/nas/storage.nix;
          storageZfsModule = ./modules/storage-zfs.nix;
          backupsModule = ./modules/backups.nix;
          alertingModule = ./modules/alerting.nix;
        };

        vm-alerting = import ./tests/vm-alerting.nix { inherit pkgs nasModules; };

        vm-app-credentials = import ./tests/vm-app-credentials.nix {
          inherit pkgs;
          sopsModule = sops-nix.nixosModules.sops;
          secretsModule = ./modules/secrets.nix;
          vpnNetnsModule = ./modules/vpn-netns.nix;
          torrentStackModule = ./modules/torrent-stack.nix;
          tailscaleModule = ./modules/tailscale.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
          jellyfinModule = ./modules/jellyfin.nix;
          bazarrModule = ./modules/bazarr.nix;
          alertingModule = ./modules/alerting.nix;
          appCredentialsModule = ./modules/app-credentials.nix;
        };

        vm-app-networks = import ./tests/vm-app-networks.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          appNetworksModule = ./modules/app-networks.nix;
        };

        vm-arr-media-paths = import ./tests/vm-arr-media-paths.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          vpnNetnsModule = ./modules/vpn-netns.nix;
          torrentStackModule = ./modules/torrent-stack.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
          bazarrModule = ./modules/bazarr.nix;
        };

        vm-torrent-vpn = import ./tests/vm-torrent-vpn.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          vpnNetnsModule = ./modules/vpn-netns.nix;
          torrentStackModule = ./modules/torrent-stack.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
        };

        vm-deploy-rollback = import ./tests/vm-deploy-rollback.nix { inherit pkgs; };

        vm-jellyfin = import ./tests/vm-jellyfin.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          tailscaleModule = ./modules/tailscale.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
          jellyfinModule = ./modules/jellyfin.nix;
        };

        vm-immich = import ./tests/vm-immich.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
          backupsModule = ./modules/backups.nix;
          immichModule = ./modules/immich.nix;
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

        vm-navidrome = import ./tests/vm-navidrome.nix {
          inherit pkgs;
          firewallModule = ./modules/firewall.nix;
          tailscaleSidecarModule = ./modules/tailscale-sidecar.nix;
          backupsModule = ./modules/backups.nix;
          navidromeModule = ./modules/navidrome.nix;
        };

        vm-full-stack = import ./tests/vm-full-stack.nix {
          inherit pkgs;
          sopsModule = sops-nix.nixosModules.sops;
        };
      };
    };
}
