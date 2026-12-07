# Offline NixOS VM secrets decryption test (ADR 0002 and BR-03).
{
  pkgs,
  sopsModule,
  secretsModule ? ../modules/secrets.nix,
}:

let
  testFixtures =
    pkgs.runCommand "ephemeral-sops-test-fixtures"
      {
        nativeBuildInputs = [
          pkgs.age
          pkgs.sops
        ];
      }
      ''
        mkdir -p "$out"
        age-keygen -o "$out/age.key" 2>/dev/null
        pub_key="$(age-keygen -y "$out/age.key")"

        cat > "$TMPDIR/.sops.yaml" <<EOF
        creation_rules:
          - path_regex: .*\.sops\.yaml$
            key_groups:
              - age:
                  - $pub_key
        EOF

        cat > "$TMPDIR/plain.sops.yaml" <<'EOF'
        test_secret: ephemeral-vm-secret-value
        EOF

        sops --config "$TMPDIR/.sops.yaml" --encrypt "$TMPDIR/plain.sops.yaml" > "$out/secrets.sops.yaml"
      '';
in
pkgs.testers.runNixOSTest {
  name = "homelab-vm-secrets";

  nodes.nas =
    { lib, ... }:
    {
      imports = [
        sopsModule
        secretsModule
      ];

      # Copy the ephemeral age key before sops-nix activation; sops.age.keyFile rejects /nix/store paths.
      system.activationScripts.installTestAgeKey = {
        text = ''
          install -d -m 0700 /var/lib/sops-nix
          install -m 0400 ${testFixtures}/age.key /var/lib/sops-nix/key.txt
        '';
        deps = [ ];
      };
      system.activationScripts.setupSecrets.deps = lib.mkAfter [ "installTestAgeKey" ];

      homelab.secrets = {
        ageKeyFile = "/var/lib/sops-nix/key.txt";
        defaultSopsFile = "${testFixtures}/secrets.sops.yaml";
      };

      sops.validateSopsFiles = false;
      sops.secrets.test_secret = { };
    };

  testScript = ''
    nas.wait_for_unit("multi-user.target")

    with subtest("BR-03: sops-nix decrypts secret into /run/secrets/<name> on tmpfs/ramfs"):
        secret_value = nas.succeed("cat /run/secrets/test_secret").strip()
        assert secret_value == "ephemeral-vm-secret-value", (
            f"Unexpected decrypted secret value: {secret_value!r}"
        )

        mode = nas.succeed("stat -L -c '%a' /run/secrets/test_secret").strip()
        assert mode == "400", f"Expected mode 400 on /run/secrets/test_secret, got {mode!r}"

        fs_type = nas.succeed("stat -L -f -c '%T' /run/secrets").strip()
        assert fs_type in ("ramfs", "tmpfs"), (
            f"Expected /run/secrets on ramfs/tmpfs, got {fs_type!r}"
        )

    with subtest("BR-03: encrypted fixture contains ciphertext only"):
        nas.fail("grep -Fq 'ephemeral-vm-secret-value' ${testFixtures}/secrets.sops.yaml")
        nas.succeed("grep -Fq 'ENC[AES256_GCM,' ${testFixtures}/secrets.sops.yaml")
  '';
}
