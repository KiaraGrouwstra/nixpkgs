{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    escapeShellArg
    literalExpression
    mapAttrs'
    mkIf
    mkOption
    nameValuePair
    optionalString
    types
    ;

  cfg = config.systemd.stateMigrations;

  # `EX_CONFIG`: the deployed version cannot use the state as it is, and only a
  # change of the configuration or of the state file can change that.
  refusalStatus = 78;

  enabled = lib.filterAttrs (_: m: m.enable) cfg;

  migrationType = types.submodule (
    { name, ... }:
    {
      options = {
        units = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          default = [ "${name}-migrate-pre" ];
          defaultText = lib.literalMD "the names of the services that this entry makes";
          description = ''
            The names of the services that this entry makes when it is enabled.
            The target `<name>-migrate` is not in this list.
          '';
        };

        enable = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether to run these migrations. Modules that expose an
            `automaticMigrations` setting of their own should point it here.
          '';
        };

        version = mkOption {
          type = types.str;
          description = ''
            Version of the application that is being deployed, normally
            `cfg.package.version`. Migrations advance the recorded state from
            whatever was deployed last to this version.
          '';
          example = literalExpression "config.services.pixelfed.package.version";
        };

        approvedVersion = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "33";
          description = ''
            The highest version to which an upgrade can run. A value approves
            each version that is not newer, and each version that starts with
            the value and a dot: `"33"` approves `"33.0.2"` but not `"34.0.0"`.
            Thus a value such as the major version approves each release of
            that series, without a change for each release.

            When {option}`version` is not approved, the `pre` unit refuses an
            upgrade with exit status 78, and evaluation gives a warning. A
            fresh installation and a deploy of the recorded version are not
            upgrades.

            `null` approves each upgrade.
          '';
        };

        stateFile = mkOption {
          type = types.path;
          description = ''
            File recording which version the on-disk state belongs to. It must
            live on the same persistent storage as the state itself, so that
            restoring a backup of the state also restores the record of its
            version.
          '';
          example = "/var/lib/pixelfed/.nixos-state-migration";
        };

        freshInstallTest = mkOption {
          type = types.nullOr types.lines;
          default = null;
          description = ''
            Shell commands deciding whether the installation holds no data yet.
            Exit status 0 means "fresh", 1 means "already has data", and any
            other status means the question could not be answered and aborts
            the migration.

            This is only consulted when {option}`stateFile` does not exist,
            which happens on a genuinely new installation *and* on the first
            deployment of these migrations onto a pre-existing one. Without a
            test, both are treated as fresh installations. Any module whose
            {option}`onFreshInstall` would destroy existing data must set this.

            The commands are run as a separate script without `set -e`, because
            their exit status is the answer.
          '';
        };

        onFreshInstall = mkOption {
          type = types.lines;
          default = "";
          description = ''
            Shell commands initialising a brand-new installation. Run instead
            of {option}`onUpgrade`, in the `pre` phase.
          '';
        };

        onUpgrade = mkOption {
          type = types.lines;
          default = "";
          description = ''
            Shell commands run on every version increase, in the `pre` phase.
            Use it for work that is required by
            each upgrade rather than by one particular version, such as running
            the application's own migration tool.
          '';
        };

        backup = mkOption {
          type = types.lines;
          default = "";
          description = ''
            Shell commands run once per upgrade, in the `pre` phase before
            {option}`onUpgrade`. The directory to write to is
            passed in the `BACKUP` environment variable; it is created empty
            beforehand. The backup is there for the operator, and a retry of a
            failed upgrade makes it again.
          '';
        };

        onDowngrade = mkOption {
          type = types.enum [
            "refuse"
            "warn"
            "ignore"
          ];
          default = "refuse";
          description = ''
            What to do when the deployed version is older than the recorded
            one. `refuse` fails the migration with exit status 78, and with it
            the application units ordered after it. `warn` and `ignore` both
            record the older version and run nothing.
          '';
        };

        maxSkip = mkOption {
          type = types.nullOr (
            types.enum [
              "major"
              "minor"
            ]
          );
          default = null;
          description = ''
            Refuse to upgrade when an entire release series is skipped, for
            applications that only support upgrading one series at a time.
            `minor` additionally requires that no minor series is skipped.
          '';
        };

        before = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = ''
            Application units that must not start until the `pre` phase has
            succeeded. They gain `Requires=` on the `pre` unit, so a failed
            migration keeps them stopped.
            `<name>-migrate.target` wants them.
          '';
          example = [ "phpfpm-pixelfed.service" ];
        };

        after = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = ''
            Units the generated unit is ordered after, such as whatever
            prepares the application's configuration file.
          '';
        };

        requires = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Units the generated unit depends on.";
        };

        backupDir = mkOption {
          type = types.path;
          default = "/var/lib/nixos/state-migrations/${name}";
          defaultText = literalExpression ''"/var/lib/nixos/state-migrations/''${name}"'';
          description = ''
            Directory under which {option}`backup` writes. It must be on persistent storage rather than a tmpfs, and
            writable by the user the migration units run as. Only created when
            a backup is actually declared.
          '';
        };

        serviceConfig = mkOption {
          type = types.attrs;
          default = { };
          description = ''
            Extra service configuration for the generated unit. `Type`,
            `RemainAfterExit`, `RestartPreventExitStatus` and `ExecStart` are
            set by this module.
          '';
        };

        path = mkOption {
          type = types.listOf (types.either types.package types.str);
          default = [ ];
          description = "Packages added to `PATH` for the generated unit.";
        };

        environment = mkOption {
          type = types.attrsOf (
            types.nullOr (
              types.oneOf [
                types.str
                types.path
                types.package
              ]
            )
          );
          default = { };
          description = "Environment variables set for the generated unit.";
        };
      };
    }
  );

  # Only the migration's own helpers rely on this; appended so that anything a
  # module puts in `path` keeps precedence.
  runnerPath = lib.makeBinPath [ pkgs.coreutils ];

  mkScript = name: text: pkgs.writeShellScript name ("set -e\n" + text);

  # Whether the `approvedVersion` `a` approves the version `v`.
  approves = a: v: !lib.versionOlder a v || lib.hasPrefix "${a}." v;

  approved = m: m.approvedVersion != null && approves m.approvedVersion m.version;

  # Refuses an upgrade that is not approved, before its backup.
  renderGate =
    name: m:
    optionalString (m.approvedVersion != null && !approved m) ''
      log "refusing to upgrade from $FROM to $MIGRATION_TO: it is newer than the approved version ${m.approvedVersion}"
      log ${escapeShellArg "set systemd.stateMigrations.${name}.approvedVersion to approve it"}
      exit ${toString refusalStatus}
    '';

  renderBackup = name: m: ''
    ${optionalString (m.backup != "") ''
      BACKUP=${escapeShellArg "${m.backupDir}/upgrade-${m.version}"}
      export BACKUP
      rm -rf "$BACKUP"
      mkdir -p "$BACKUP"
      log "backing up into $BACKUP"
      ${mkScript "${name}-backup" m.backup}
    ''}
  '';

  # One script for all phases; the phase is the sole argument.
  runner =
    name: m:
    pkgs.writeShellScript "${name}-state-migration" ''
      set -e

      export PATH="''${PATH:+$PATH:}${runnerPath}"

      PHASE="$1"
      MIGRATION_NAME=${escapeShellArg name}
      MIGRATION_TO=${escapeShellArg m.version}
      STATE_FILE=${escapeShellArg (toString m.stateFile)}
      export MIGRATION_NAME MIGRATION_TO

      log() {
        echo "state-migration[$MIGRATION_NAME/$PHASE]: $*"
      }

      # True when $1 sorts strictly before $2.
      version_lt() {
        [ "$1" != "$2" ] &&
          [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]
      }

      # Leading numeric run of the Nth dot-separated field, 0 when absent.
      version_field() {
        local f
        f="$(printf '%s' "$1" | cut -d. -f"$2" | tr -cd '0-9')"
        printf '%s' "''${f:-0}"
      }

      read_stamp() {
        stamped_version=""
        stamped_phase=""
        stamped_previous=""
        [ -e "$STATE_FILE" ] || return 0
        while IFS='=' read -r key value; do
          case "$key" in
            version) stamped_version="$value" ;;
            phase) stamped_phase="$value" ;;
            previous) stamped_previous="$value" ;;
          esac
        done < "$STATE_FILE"
      }

      write_stamp() {
        mkdir -p "$(dirname "$STATE_FILE")"
        {
          printf 'version=%s\n' "$1"
          printf 'phase=%s\n' "$2"
          if [ -n "''${3:-}" ]; then
            printf 'previous=%s\n' "$3"
          fi
        } > "$STATE_FILE.tmp"
        mv -f "$STATE_FILE.tmp" "$STATE_FILE"
      }

      # `onUpgrade`, from `FROM` to `MIGRATION_TO`.
      run_upgrade() {
        ${optionalString (m.onUpgrade != "") (mkScript "${name}-on-upgrade" m.onUpgrade)}
        write_stamp "$MIGRATION_TO" complete "$FROM"
      }

      read_stamp

      if [ -z "$stamped_version" ]; then
        ${
          if m.freshInstallTest == null then
            "fresh=1"
          else
            ''
              if ${pkgs.writeShellScript "${name}-fresh-install-test" m.freshInstallTest}; then
                fresh=1
              else
                status=$?
                if [ "$status" -gt 1 ]; then
                  log "cannot tell whether this installation is fresh: the test exited with status $status"
                  exit "$status"
                fi
                fresh=0
              fi
            ''
        }
        if [ "$fresh" -eq 1 ]; then
          log "fresh installation, initialising at version $MIGRATION_TO"
          ${optionalString (m.onFreshInstall != "") (mkScript "${name}-fresh-install" m.onFreshInstall)}
        else
          log "existing installation without a recorded version, recording $MIGRATION_TO without migrating"
        fi
        write_stamp "$MIGRATION_TO" complete
        exit 0
      fi

      if [ "$stamped_version" = "$MIGRATION_TO" ]; then
        if [ "$stamped_phase" = complete ]; then
          log "state is already at version $MIGRATION_TO"
          exit 0
        fi
      fi

      if version_lt "$MIGRATION_TO" "$stamped_version"; then
        ${
          {
            refuse = ''
              log "refusing to move from version $stamped_version back to $MIGRATION_TO: these migrations are one-way"
              exit ${toString refusalStatus}
            '';
            warn = ''
              log "WARNING: moving from version $stamped_version back to $MIGRATION_TO without migrating; state may be incompatible"
              write_stamp "$MIGRATION_TO" complete
              exit 0
            '';
            ignore = ''
              write_stamp "$MIGRATION_TO" complete
              exit 0
            '';
          }
          .${m.onDowngrade}
        }
      fi

      if [ "$stamped_phase" != complete ]; then
        log "$STATE_FILE records the unknown phase $stamped_phase; refusing to migrate to $MIGRATION_TO"
        log "fix $STATE_FILE by hand"
        exit ${toString refusalStatus}
      fi

      FROM="$stamped_version"
      MIGRATION_FROM="$FROM"
      export MIGRATION_FROM

      ${optionalString (m.maxSkip != null) ''
        from_major="$(version_field "$FROM" 1)"
        to_major="$(version_field "$MIGRATION_TO" 1)"
        from_minor="$(version_field "$FROM" 2)"
        to_minor="$(version_field "$MIGRATION_TO" 2)"
        if [ "$((to_major - from_major))" -gt 1 ]; then
          log "refusing to upgrade from $FROM to $MIGRATION_TO: at least one major release series is skipped"
          exit ${toString refusalStatus}
        fi
        ${optionalString (m.maxSkip == "minor") ''
          if [ "$to_major" -eq "$from_major" ] && [ "$((to_minor - from_minor))" -gt 1 ]; then
            log "refusing to upgrade from $FROM to $MIGRATION_TO: at least one minor release series is skipped"
            exit ${toString refusalStatus}
          fi
          if [ "$((to_major - from_major))" -eq 1 ] && [ "$to_minor" -gt 0 ]; then
            log "refusing to upgrade from $FROM to $MIGRATION_TO: at least one minor release series is skipped"
            exit ${toString refusalStatus}
          fi
        ''}
      ''}

      ${renderGate name m}

      log "migrating from $FROM to $MIGRATION_TO"
      ${renderBackup name m}
      run_upgrade
    '';

  commonUnit = name: m: phase: {
    inherit (m) path environment;
    serviceConfig = {
      SyslogIdentifier = "${name}-migrate-${phase}";
    }
    // m.serviceConfig
    // {
      Type = "oneshot";
      RemainAfterExit = true;
      RestartPreventExitStatus = refusalStatus;
    };
  };

  preUnits = mapAttrs' (
    name: m:
    nameValuePair "${name}-migrate-pre" (
      lib.recursiveUpdate (commonUnit name m "pre") {
        description = "State migrations for ${name} (pre-deploy)";
        wantedBy = [ "multi-user.target" ];
        inherit (m) after requires;
        before = m.before;
        requiredBy = m.before;
        serviceConfig.ExecStart = "${runner name m} pre";
      }
    )
  ) enabled;

  # A stop of the `pre` unit stops the units that require it, and a refusal
  # keeps them stopped: systemd discards their start jobs with result
  # `dependency`, and nothing queues them again. Each
  # `switch-to-configuration` calls `ResetFailed` and then starts each active
  # target again, `multi-user.target` too. A start of a target adds a start job
  # for each unit that it wants and that is not active, a unit that failed
  # included. Thus the next switch starts the units again, and the `pre` unit
  # with them, also without this target. A deployment tool that does not
  # switch can start this target, which gives the units of one migration a
  # single name to start them by.
  targets = mapAttrs' (
    name: m:
    nameValuePair "${name}-migrate" {
      description = "${name} and its state migrations";
      wantedBy = [ "multi-user.target" ];
      wants = [
        "${name}-migrate-pre.service"
      ]
      ++ m.before;
    }
  ) enabled;

in
{
  options.systemd.stateMigrations = mkOption {
    type = types.attrsOf migrationType;
    default = { };
    description = ''
      Migrations that bring state persisted by an application from the version
      that was deployed last to the version being deployed now, keyed on the
      application's own version.

      Each entry generates a `<name>-migrate-pre.service`. It is
      `Type=oneshot`, so the units listed in {option}`before` are genuinely
      held back until the pre-deploy phase has exited. A
      `<name>-migrate.target` wants these units, so that a switch starts them
      again after a failed or refused migration.

      The version the state belongs to is recorded in {option}`stateFile`
      alongside the state itself. Do not confuse this with
      {option}`system.moduleStateRevisions`, which tracks the *NixOS* release
      at which a module changed how it persists state and whose migrations are
      performed by the user.
    '';
  };

  config = mkIf (enabled != { }) {
    assertions = lib.concatLists (
      lib.mapAttrsToList (name: m: [
        {
          assertion = m.version != "";
          message = "systemd.stateMigrations.${name}.version must not be empty.";
        }
      ]) enabled
    );

    warnings = lib.concatLists (
      lib.mapAttrsToList (
        name: m:
        lib.optional (m.approvedVersion != null && !approved m)
          "systemd.stateMigrations.${name}: version ${m.version} is newer than approvedVersion ${m.approvedVersion}, thus an upgrade to it is refused."
      ) enabled
    );

    systemd.services = preUnits;
    systemd.targets = targets;
  };
}
