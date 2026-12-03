# The state migration of Nextcloud: a backed-up upgrade by one major version,
# and the refusal of a skipped major version and of an unapproved version.
{ lib, pkgs, ... }:
let
  adminpass = "hunter2";
  old = pkgs.nextcloud32;
  new = pkgs.nextcloud33;
  skip = pkgs.nextcloud34;
  version = pkg: lib.versions.major pkg.version;
in
{
  name = "nextcloud-state-migrations";
  meta.maintainers = lib.teams.nextcloud.members;

  nodes.machine = {
    virtualisation.memorySize = 2048;
    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
    ];
    services.nextcloud = {
      enable = true;
      hostName = "localhost";
      package = old;
      database.createLocally = true;
      config = {
        dbtype = "pgsql";
        adminuser = "root";
        adminpassFile = "${pkgs.writeText "adminpass" adminpass}";
      };
    };

    specialisation = {
      new.configuration.services.nextcloud.package = lib.mkForce new;
      skip.configuration.services.nextcloud.package = lib.mkForce skip;
      unapproved.configuration = {
        services.nextcloud.package = lib.mkForce new;
        systemd.stateMigrations.nextcloud.approvedVersion = version old;
      };
    };
  };

  testScript = ''
    PRE = "nextcloud-migrate-pre.service"
    BASE = "/run/booted-system"
    FILE = "/var/lib/nextcloud/data/root/files/sample.txt"


    def switch(name: str | None) -> int:
        top = BASE if name is None else f"{BASE}/specialisation/{name}"
        status, out = machine.execute(f"{top}/bin/switch-to-configuration test")
        print(out)
        return status


    def installed() -> str:
        return machine.succeed(
            "nextcloud-occ status --output=json | jq -r .versionstring"
        ).strip()


    def check_sample() -> None:
        machine.succeed(
            "curl -fsS -u root:${adminpass} "
            "http://localhost/remote.php/dav/files/root/sample.txt | grep -qx hi"
        )


    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("phpfpm-nextcloud.service")
    machine.succeed(
        "echo hi > /tmp/sample.txt",
        "curl -fsS -u root:${adminpass} -T /tmp/sample.txt "
        "http://localhost/remote.php/dav/files/root/sample.txt",
    )
    check_sample()
    t.assertEqual(installed(), "${old.version}")

    with subtest("a skipped major version is refused"):
        t.assertNotEqual(switch("skip"), 0)
        machine.succeed(f"journalctl -u {PRE} | grep -q 'major release series is skipped'")
        machine.fail("systemctl is-active phpfpm-nextcloud.service")
        t.assertEqual(switch(None), 0)
        t.assertEqual(installed(), "${old.version}")
        check_sample()

    with subtest("an approval older than the version is refused"):
        t.assertNotEqual(switch("unapproved"), 0)
        t.assertEqual(switch(None), 0)
        t.assertEqual(installed(), "${old.version}")

    with subtest("one major version upgrades after a backup"):
        t.assertEqual(switch("new"), 0)
        machine.wait_for_unit("phpfpm-nextcloud.service")
        t.assertEqual(installed(), "${new.version}")
        machine.succeed(
            "test -s /var/lib/nextcloud/backups/upgrade-${new.version}/database.dump",
            "test -s /var/lib/nextcloud/backups/upgrade-${new.version}/config.php",
            "test \"$(stat -c %a /var/lib/nextcloud/backups/upgrade-${new.version}/config.php)\" = 600",
        )
        check_sample()
  '';
}
