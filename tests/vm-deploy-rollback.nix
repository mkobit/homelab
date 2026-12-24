# Verify the host-side half of scripts/deploy.sh (ADR 0015): a transient rollback timer
# survives `switch-to-configuration test`, then reboots into the previous system.
{ pkgs }:

pkgs.testers.runNixOSTest {
  name = "deploy-rollback";

  nodes.nas = {
    system.switch.enable = true;

    # Stands in for a change that cuts off the operator.
    specialisation.lockout.configuration = {
      environment.etc."deploy-lockout".text = "lockout";
      networking.firewall.allowedTCPPorts = [ 4242 ];
    };
  };

  testScript = ''
    nas.start(allow_reboot=True)
    nas.wait_for_unit("multi-user.target")

    previous = nas.succeed("readlink -f /run/current-system").strip()
    boot_id = nas.succeed("cat /proc/sys/kernel/random/boot_id").strip()
    nas.succeed(f"mkdir -p /nix/var/nix/profiles && ln -sfn {previous} /nix/var/nix/profiles/system")
    nas.succeed("install -D -m 0700 ${../scripts/deploy-rollback.sh} /run/homelab-deploy/rollback.sh")
    nas.succeed(
        "systemd-run --collect --unit=homelab-deploy-rollback-test --on-active=90s "
        "--timer-property=AccuracySec=1s -- "
        f"{previous}/sw/bin/bash /run/homelab-deploy/rollback.sh {previous}"
    )

    nas.succeed(f"{previous}/specialisation/lockout/bin/switch-to-configuration test")
    nas.succeed("test -e /etc/deploy-lockout")
    nas.succeed("systemctl is-active homelab-deploy-rollback-test.timer")

    # The old shell dies with the reboot. connect() waits for the next boot.
    nas.connected = False
    nas.connect()
    nas.wait_for_unit("multi-user.target")
    nas.succeed(f"test $(cat /proc/sys/kernel/random/boot_id) != {boot_id}")
    nas.fail("test -e /etc/deploy-lockout")
  '';
}
