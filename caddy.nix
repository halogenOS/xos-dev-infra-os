{
  config,
  lib,
  ...
}:
let
  runtimeDirectory = "caddy";

  # Only the caddy user can write to the socket, and the reload runs as that user.
  adminSocket = "/run/${runtimeDirectory}/admin.sock";
in
{
  options.custom = {
    zerosslEabFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path to ZeroSSL EAB credentials file with:
        EAB_KID=your-key-id
        EAB_HMAC_KEY=your-hmac-key
      '';
    };
  };

  config = {
    services.caddy = {
      enable = true;

      acmeCA = "https://acme.zerossl.com/v2/DV90";
      logFormat = "level INFO";

      # A config change is applied by a reload through the admin API, so open
      # connections finish on the old config. A restart would drop all of them.
      # Connections still open after the grace period are closed.
      globalConfig = ''
        admin unix/${adminSocket}
        grace_period 10m
        acme_eab {
          key_id {$EAB_KID}
          mac_key {$EAB_HMAC_KEY}
        }
      '';

      virtualHosts.":443" = {
        logFormat = null;
        extraConfig = ''
          respond 421
        '';
      };

      virtualHosts."${config.custom.gitDomain}" = {
        # Rolled daily and deleted 22 days after the roll, so no entry is older
        # than 23 days. With 7 days of /var snapshots on top, no entry exists
        # anywhere for more than 30 days.
        logFormat = ''
          output file ${config.services.caddy.logDir}/access-${config.custom.gitDomain}.log {
            roll_interval 1d
            roll_keep 23
            roll_keep_for 22d
          }
        '';
        # Through Anubis, not straight to Forgejo — the challenge gate is
        # only worth anything if there is no path around it.
        extraConfig = ''
          reverse_proxy unix/${config.services.anubis.instances.forgejo.settings.BIND}
        '';
      };
    };

    systemd.services.caddy.serviceConfig.RuntimeDirectory = runtimeDirectory;

    systemd.services.caddy.serviceConfig.EnvironmentFile = lib.mkIf (
      config.custom.zerosslEabFile != null
    ) [
      config.custom.zerosslEabFile
    ];

    # The EAB credentials are operator-provided at first boot, like the
    # Forgejo OIDC ones. No validator: proving EAB credentials would take a
    # full ACME newAccount exchange, so presence of both fields is the
    # acceptance criterion. requiredBy gates caddy on the collector — without
    # it, caddy start-limit-crashes on the missing EnvironmentFile.
    foundrix.services.operator-secrets.secrets.zerossl-eab =
      lib.mkIf (config.custom.zerosslEabFile != null)
        {
          description = "ZeroSSL ACME EAB credentials for Caddy";
          fields = {
            EAB_KID = {
              order = 10;
            };
            EAB_HMAC_KEY = {
              order = 20;
              sensitive = true;
            };
          };
          path = toString config.custom.zerosslEabFile;
          requiredBy = [ "caddy.service" ];
        };

    networking.firewall.allowedTCPPorts = [
      80
      443
    ];
  };
}
