{ ... }:

# Exercises systemd.stateMigrations against fake applications whose only state
# is a data file and an append-only event log. Every assertion reads the event
# log, so a step that is expected not to run is proven absent from a log that
# another subtest shows it can be present in.

let
  stateDir = "/var/lib/fakeapp";
  events = "${stateDir}/events";
  dataFile = "${stateDir}/data";
  stamp = "${stateDir}/.nixos-state-migration";

  record = tag: "echo ${tag} >> ${events}";

  # The `guarded` node: an entry with a `restore`, and with a
  # `privilegedBackup` into a directory that only root can write.
  guardedDir = "/var/lib/guarded";
  guardedEvents = "${guardedDir}/events";
  guardedData = "${guardedDir}/data";
  guardedStamp = "${guardedDir}/.nixos-state-migration";
  guardedBackups = "/var/lib/guarded-backups";
  guardedRecord = tag: "echo ${tag} >> ${guardedEvents}";
  retry = {
    Restart = "on-failure";
    RestartMode = "direct";
    RestartSec = "1s";
  };
in
{
  name = "state-migrations";

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      version = config.systemd.stateMigrations.fakeapp.version;
    in
    {
      systemd.tmpfiles.rules = [ "d ${stateDir} 0755 root root - -" ];

      # The application under migration. Type=notify so that "active" means
      # ready: an ordering dependency on a Type=simple unit is satisfied on
      # fork, which would make the bracketing assertions below race.
      systemd.services.fakeapp = {
        description = "Fake application ${version}";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "notify";
          NotifyAccess = "all";
          ExecStart = pkgs.writeShellScript "fakeapp-${version}" ''
            ${record "app-start-${version}"}
            ${config.systemd.package}/bin/systemd-notify --ready
            exec sleep infinity
          '';
        };
      };

      systemd.stateMigrations.fakeapp = {
        version = lib.mkDefault "1.0.0";
        stateFile = stamp;
        before = [ "fakeapp.service" ];
        backupDir = "${stateDir}/backup";

        freshInstallTest = "test ! -e ${dataFile}";
        onFreshInstall = ''
          ${record "fresh"}
          echo seeded > ${dataFile}
        '';
        onUpgrade = record "on-upgrade";
        onUpgradePost = record "on-upgrade-post";
        onAccept = record "on-accept-$MIGRATION_FROM";

        steps = [
          {
            version = "1.5.0";
            description = "first reshape";
            script = record "step-1.5.0-pre";
          }
          {
            version = "2.0.0";
            description = "second reshape";
            script = record "step-2.0.0-pre";
            backup = "cp ${dataFile} $BACKUP/data";
            restore = "cp $BACKUP/data ${dataFile}";
          }
          {
            version = "2.0.0";
            description = "second reshape, post-deploy half";
            phase = "post";
            script = record "step-2.0.0-post";
          }
          {
            version = "3.0.0";
            description = "third reshape";
            script = record "step-3.0.0-pre";
          }
          {
            version = "3.0.0";
            description = "third reshape, post-deploy half";
            phase = "post";
            script = record "step-3.0.0-post";
          }
        ];
      };

      specialisation = {
        v2.configuration.systemd.stateMigrations.fakeapp.version = "2.0.0";
        v3.configuration.systemd.stateMigrations.fakeapp.version = "3.0.0";

        # A step that fails after having damaged the data it backed up.
        failing.configuration.systemd.stateMigrations.fakeapp = {
          version = "4.0.0";
          steps = [
            {
              version = "4.0.0";
              description = "deliberately broken";
              script = ''
                ${record "step-4.0.0-pre"}
                echo corrupted > ${dataFile}
                exit 7
              '';
              backup = "cp ${dataFile} $BACKUP/data";
              restore = ''
                cp $BACKUP/data ${dataFile}
                ${record "restore-4.0.0"}
              '';
            }
          ];
        };

        # 3.0.0 -> 9.0.0 skips whole major release series.
        skipping.configuration.systemd.stateMigrations.fakeapp = {
          version = "9.0.0";
          maxSkip = "major";
        };

        # Control for `skipping`: the same jump without a skip limit.
        bigJump.configuration.systemd.stateMigrations.fakeapp.version = "9.0.0";

        # A step that fails on its first run only, as a run before a
        # credential is there does, with the retry that the apps use.
        flaky.configuration = {
          systemd.stateMigrations.fakeapp = {
            version = "10.0.0";
            steps = [
              {
                version = "10.0.0";
                description = "fails once";
                script = ''
                  if [ ! -e ${stateDir}/flaked ]; then
                    touch ${stateDir}/flaked
                    ${record "step-10.0.0-flake"}
                    exit 1
                  fi
                  ${record "step-10.0.0-pre"}
                '';
              }
            ];
            serviceConfig = retry;
          };
          systemd.services.fakeapp-migrate-pre.unitConfig.StartLimitIntervalSec = 0;
        };

        # A downgrade with the same retry.
        flakyDowngrade.configuration = {
          systemd.stateMigrations.fakeapp = {
            version = "9.0.0";
            serviceConfig = retry;
          };
          systemd.services.fakeapp-migrate-pre.unitConfig.StartLimitIntervalSec = 0;
        };
      };
    };

  nodes.guarded =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      version = config.systemd.stateMigrations.guarded.version;
    in
    {
      users.users.guarded = {
        isSystemUser = true;
        group = "guarded";
      };
      users.groups.guarded = { };

      systemd.tmpfiles.rules = [
        "d ${guardedDir} 0755 guarded guarded - -"
        "f ${guardedEvents} 0666 guarded guarded - -"
      ];

      systemd.services.guarded = {
        description = "Guarded application ${version}";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "notify";
          NotifyAccess = "all";
          ExecStart = pkgs.writeShellScript "guarded-${version}" ''
            ${guardedRecord "app-start-${version}"}
            ${config.systemd.package}/bin/systemd-notify --ready
            exec sleep infinity
          '';
        };
      };

      systemd.stateMigrations.guarded = {
        version = lib.mkDefault "1.0.0";
        stateFile = guardedStamp;
        before = [ "guarded.service" ];
        backupDir = guardedBackups;
        serviceConfig.User = "guarded";
        privilegedBackup = true;

        freshInstallTest = "test ! -e ${guardedData}";
        onFreshInstall = ''
          ${guardedRecord "fresh"}
          echo 1.0.0 > ${guardedData}
        '';
        backup = ''
          ${guardedRecord "backup-$(id -u)"}
          cp ${guardedData} "$BACKUP/data"
        '';
        restore = ''
          ${guardedRecord "restore-$(id -u)-$MIGRATION_FROM-$MIGRATION_TO"}
          cp "$BACKUP/data" ${guardedData}
          chown guarded:guarded ${guardedData}
        '';
        onUpgrade = lib.mkDefault ''
          ${guardedRecord "on-upgrade-$MIGRATION_FROM"}
          echo ${version} > ${guardedData}
        '';
      };

      specialisation = {
        v2.configuration.systemd.stateMigrations.guarded.version = "2.0.0";

        # An upgrade that damages the data, then fails.
        failing.configuration.systemd.stateMigrations.guarded = {
          version = "3.0.0";
          onUpgrade = ''
            ${guardedRecord "on-upgrade-fail-$MIGRATION_FROM"}
            echo corrupted > ${guardedData}
            exit 1
          '';
        };

        # A version that is neither the failed upgrade nor the version before it.
        other.configuration.systemd.stateMigrations.guarded.version = "4.0.0";

        # An upgrade that fails on its first run only, with a retry.
        flaky.configuration = {
          systemd.stateMigrations.guarded = {
            version = "3.0.0";
            onUpgrade = ''
              if [ ! -e ${guardedDir}/flaked ]; then
                touch ${guardedDir}/flaked
                ${guardedRecord "flake"}
                exit 1
              fi
              ${guardedRecord "on-upgrade-$MIGRATION_FROM"}
              echo 3.0.0 > ${guardedData}
            '';
            serviceConfig = retry;
          };
          systemd.services.guarded-migrate-pre.unitConfig.StartLimitIntervalSec = 0;
        };
      };
    };

  testScript =
    # python
    ''
      PRE = "fakeapp-migrate-pre.service"
      POST = "fakeapp-migrate-post.service"


      def switch(name: str, node=machine) -> int:
          status, out = node.execute(
              f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration switch"
          )
          print(out)
          return status


      def restart_all() -> None:
          # One transaction, so that systemctl waits for the application too.
          # Restarting the pre unit on its own bounces the application anyway,
          # via the Requires= the module installs, but asynchronously.
          machine.succeed(f"systemctl restart {PRE} fakeapp.service {POST}")


      def events() -> list[str]:
          return machine.succeed("cat ${events}").split()


      def stamp() -> dict[str, str]:
          out = machine.succeed("cat ${stamp}").strip()
          return dict(line.split("=", 1) for line in out.splitlines())


      def exit_status(unit: str, node=machine) -> int:
          return int(node.succeed(f"systemctl show -p ExecMainStatus --value {unit}").strip())


      def n_restarts(unit: str, node=machine) -> int:
          return int(node.succeed(f"systemctl show -p NRestarts --value {unit}").strip())


      def unit_log(unit: str, node=machine) -> str:
          # Anchored to the last invocation of the unit: one journal holds every
          # phase of this test, so a plain --grep would find an earlier run.
          invocation = node.succeed(f"systemctl show -p InvocationID --value {unit}").strip()
          assert invocation, f"{unit} has no InvocationID"
          return node.succeed(f"journalctl --no-pager _SYSTEMD_INVOCATION_ID={invocation}")


      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("fakeapp.service")
      machine.wait_for_unit(POST)

      with subtest("fresh installation"):
          t.assertEqual(events(), ["fresh", "app-start-1.0.0"])
          t.assertEqual(stamp(), {"version": "1.0.0", "phase": "complete"})
          t.assertEqual(machine.succeed("cat ${dataFile}").strip(), "seeded")
          # No post steps are in range on a fresh install.
          t.assertIn("state is already at version 1.0.0", unit_log(POST))

      with subtest("unchanged version is a no-op"):
          before = events()
          restart_all()
          t.assertIn("state is already at version 1.0.0", unit_log(PRE))
          # Only the application restart the transaction asked for.
          t.assertEqual(events()[len(before) :], ["app-start-1.0.0"])

      with subtest("upgrade runs exactly the in-range steps, bracketing the restart"):
          before = events()
          t.assertEqual(switch("v2"), 0)
          t.assertEqual(
              events()[len(before) :],
              [
                  "step-1.5.0-pre",
                  "step-2.0.0-pre",
                  "on-upgrade",
                  "app-start-2.0.0",
                  "step-2.0.0-post",
                  "on-upgrade-post",
              ],
          )
          t.assertEqual(stamp(), {"version": "2.0.0", "phase": "complete"})

      with subtest("backup was taken"):
          t.assertEqual(machine.succeed("cat ${stateDir}/backup/2.0.0/data").strip(), "seeded")

      with subtest("re-running either phase changes nothing"):
          before = events()
          restart_all()
          machine.succeed(f"systemctl restart {POST}")
          t.assertEqual(events()[len(before) :], ["app-start-2.0.0"])
          t.assertEqual(stamp(), {"version": "2.0.0", "phase": "complete"})

      with subtest("the next upgrade skips the steps it has already passed"):
          before = events()
          t.assertEqual(switch("v3"), 0)
          t.assertEqual(
              events()[len(before) :],
              [
                  "step-3.0.0-pre",
                  "on-upgrade",
                  "app-start-3.0.0",
                  "step-3.0.0-post",
                  "on-upgrade-post",
              ],
          )
          t.assertEqual(events().count("step-1.5.0-pre"), 1)
          t.assertEqual(events().count("step-2.0.0-pre"), 1)
          t.assertEqual(events().count("step-2.0.0-post"), 1)
          t.assertEqual(stamp(), {"version": "3.0.0", "phase": "complete"})

      with subtest("a failing step is restored from its backup and stops the app"):
          before = events()
          t.assertNotEqual(switch("failing"), 0)
          t.assertEqual(events()[len(before) :], ["step-4.0.0-pre", "restore-4.0.0"])
          t.assertEqual(machine.succeed("cat ${dataFile}").strip(), "seeded")
          machine.succeed(f"systemctl is-failed {PRE}")
          machine.fail("systemctl is-active fakeapp.service")
          t.assertEqual(stamp(), {"version": "3.0.0", "phase": "complete"})
          # Not the refusal status, so `Restart=on-failure` still retries it.
          t.assertEqual(exit_status(PRE), 1)

      with subtest("recovering by redeploying the version that is on disk"):
          before = events()
          t.assertEqual(switch("v3"), 0)
          t.assertEqual(events()[len(before) :], ["app-start-3.0.0"])

      with subtest("downgrade is refused"):
          before = events()
          t.assertNotEqual(switch("v2"), 0)
          machine.succeed(f"systemctl is-failed {PRE}")
          machine.fail("systemctl is-active fakeapp.service")
          t.assertIn("refusing to move from version 3.0.0 back to 2.0.0", unit_log(PRE))
          # The refusal status, which `RestartPreventExitStatus` keeps from a retry.
          t.assertEqual(exit_status(PRE), 78)
          t.assertEqual(events()[len(before) :], [])
          t.assertEqual(stamp(), {"version": "3.0.0", "phase": "complete"})

      with subtest("an accepted downgrade starts the older version"):
          # A rollback accepts the older version, then restores its state.
          accept = "/run/booted-system/specialisation/v2/sw/bin/state-migration-accept"
          before = events()
          t.assertNotEqual(switch("v2"), 0)
          machine.succeed(f"{accept} fakeapp")
          t.assertEqual(events()[len(before) :], ["on-accept-3.0.0"])
          t.assertEqual(stamp(), {"version": "2.0.0", "phase": "complete"})
          machine.succeed("systemctl start fakeapp-migrate.target")
          machine.wait_for_unit("fakeapp.service")
          t.assertEqual(events()[len(before) :], ["on-accept-3.0.0", "app-start-2.0.0"])

      with subtest("control: accept at the recorded version changes nothing"):
          before = events()
          machine.succeed(f"{accept}")
          t.assertEqual(events()[len(before) :], [])
          t.assertEqual(stamp(), {"version": "2.0.0", "phase": "complete"})
          machine.fail(f"{accept} nosuchapp")
          t.assertEqual(switch("v3"), 0)
          t.assertEqual(stamp(), {"version": "3.0.0", "phase": "complete"})

      with subtest("skipping a release series is refused"):
          before = events()
          t.assertNotEqual(switch("skipping"), 0)
          machine.succeed(f"systemctl is-failed {PRE}")
          t.assertIn("at least one major release series is skipped", unit_log(PRE))
          t.assertEqual(exit_status(PRE), 78)
          t.assertEqual(events()[len(before) :], [])
          t.assertEqual(stamp(), {"version": "3.0.0", "phase": "complete"})

      with subtest("control: the same jump is allowed without a skip limit"):
          before = events()
          t.assertEqual(switch("bigJump"), 0)
          t.assertEqual(
              events()[len(before) :],
              ["on-upgrade", "app-start-9.0.0", "on-upgrade-post"],
          )
          t.assertEqual(stamp(), {"version": "9.0.0", "phase": "complete"})

      with subtest("an existing installation without a stamp is backfilled, not reinitialised"):
          before = events()
          machine.succeed("rm ${stamp}")
          restart_all()
          t.assertEqual(events()[len(before) :], ["app-start-9.0.0"])
          t.assertEqual(stamp(), {"version": "9.0.0", "phase": "complete"})
          t.assertIn("without a recorded version", unit_log(PRE))

      with subtest("control: without data it is treated as a fresh installation"):
          before = events()
          machine.succeed("rm ${stamp} ${dataFile}")
          restart_all()
          t.assertEqual(events()[len(before) :], ["fresh", "app-start-9.0.0"])
          t.assertEqual(stamp(), {"version": "9.0.0", "phase": "complete"})

      with subtest("a retried failure keeps the start job of the app"):
          before = events()
          t.assertEqual(switch("flaky"), 0)
          t.assertEqual(
              events()[len(before) :],
              [
                  "step-10.0.0-flake",
                  "step-10.0.0-pre",
                  "on-upgrade",
                  "app-start-10.0.0",
                  "on-upgrade-post",
              ],
          )
          t.assertEqual(n_restarts(PRE), 1)
          t.assertEqual(stamp(), {"version": "10.0.0", "phase": "complete"})

      with subtest("a refusal is not retried"):
          before = events()
          t.assertNotEqual(switch("flakyDowngrade"), 0)
          t.assertEqual(exit_status(PRE), 78)
          # Past `RestartSec`, so a retry would have shown.
          machine.sleep(3)
          machine.succeed(f"systemctl is-failed {PRE}")
          t.assertEqual(n_restarts(PRE), 0)
          t.assertEqual(events()[len(before) :], [])
          t.assertEqual(switch("flaky"), 0)


      GUARDED_PRE = "guarded-migrate-pre.service"


      def guarded_events() -> list[str]:
          return guarded.succeed("cat ${guardedEvents}").split()


      def guarded_stamp() -> dict[str, str]:
          out = guarded.succeed("cat ${guardedStamp}").strip()
          return dict(line.split("=", 1) for line in out.splitlines())


      def guarded_data() -> str:
          return guarded.succeed("cat ${guardedData}").strip()


      guarded.wait_for_unit("guarded.service")

      with subtest("guarded: an upgrade makes the backup as root"):
          t.assertEqual(guarded_events(), ["fresh", "app-start-1.0.0"])
          before = guarded_events()
          t.assertEqual(switch("v2", guarded), 0)
          t.assertEqual(
              guarded_events()[len(before) :],
              ["backup-0", "on-upgrade-1.0.0", "app-start-2.0.0"],
          )
          t.assertEqual(guarded_stamp(), {"version": "2.0.0", "phase": "complete"})
          t.assertEqual(guarded.succeed("cat ${guardedBackups}/upgrade-2.0.0/data").strip(), "1.0.0")
          # The user of the units cannot write the backup directory.
          t.assertEqual(guarded.succeed("stat -c %U ${guardedBackups}").strip(), "root")

      with subtest("guarded: a failed upgrade is recorded as upgrading"):
          before = guarded_events()
          t.assertNotEqual(switch("failing", guarded), 0)
          t.assertEqual(guarded_events()[len(before) :], ["backup-0", "on-upgrade-fail-2.0.0"])
          t.assertEqual(guarded_data(), "corrupted")
          t.assertEqual(
              guarded_stamp(),
              {"version": "3.0.0", "phase": "upgrading", "previous": "2.0.0"},
          )
          t.assertEqual(exit_status(GUARDED_PRE, guarded), 1)
          guarded.fail("systemctl is-active guarded.service")

      with subtest("guarded: a retry keeps the first backup"):
          before = guarded_events()
          guarded.fail(f"systemctl restart {GUARDED_PRE}")
          t.assertEqual(guarded_events()[len(before) :], ["on-upgrade-fail-2.0.0"])
          t.assertIn("with the backup that the upgrade recorded", unit_log(GUARDED_PRE, guarded))
          t.assertEqual(guarded.succeed("cat ${guardedBackups}/upgrade-3.0.0/data").strip(), "2.0.0")

      with subtest("guarded: a third version is refused"):
          before = guarded_events()
          t.assertNotEqual(switch("other", guarded), 0)
          t.assertEqual(exit_status(GUARDED_PRE, guarded), 78)
          t.assertIn("the upgrade from 2.0.0 to 3.0.0 did not finish", unit_log(GUARDED_PRE, guarded))
          t.assertEqual(guarded_events()[len(before) :], [])
          t.assertEqual(
              guarded_stamp(),
              {"version": "3.0.0", "phase": "upgrading", "previous": "2.0.0"},
          )

      with subtest("guarded: the previous version restores the backup"):
          before = guarded_events()
          t.assertEqual(switch("v2", guarded), 0)
          t.assertEqual(
              guarded_events()[len(before) :],
              ["restore-0-3.0.0-2.0.0", "app-start-2.0.0"],
          )
          t.assertEqual(guarded_data(), "2.0.0")
          t.assertEqual(guarded_stamp(), {"version": "2.0.0", "phase": "complete"})
          # Root wrote the stamp, with the owner of the stamp before.
          t.assertEqual(guarded.succeed("stat -c %U ${guardedStamp}").strip(), "guarded")

      with subtest("guarded: a retried failure makes one backup"):
          before = guarded_events()
          t.assertEqual(switch("flaky", guarded), 0)
          t.assertEqual(
              guarded_events()[len(before) :],
              ["backup-0", "flake", "on-upgrade-2.0.0", "app-start-3.0.0"],
          )
          t.assertEqual(n_restarts(GUARDED_PRE, guarded), 1)
          t.assertEqual(guarded_stamp(), {"version": "3.0.0", "phase": "complete"})
    '';
}
