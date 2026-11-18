{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  package = inputs.web-installer.packages.${pkgs.stdenv.hostPlatform.system}.web-installer;

  # Forgejo has 3000 and the website 3001 on this host.
  port = 3002;

  caddyLogger = "web-installer";
in
{
  options.custom.installerDomain = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = ''
      Domain the halogenOS web installer answers on (e.g., install.halogenos.org).
      Null on a host that does not serve it; the service and its vhost then do
      not exist at all.
    '';
  };

  config = lib.mkIf (config.custom.installerDomain != null) {
    systemd.services.web-installer = {
      description = "halogenOS web installer";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      environment = {
        NITRO_HOST = "127.0.0.1";
        NITRO_PORT = toString port;
      };

      serviceConfig = {
        ExecStart = lib.getExe package;
        Restart = "on-failure";
        StandardOutput = "null";
        StandardError = "null";

        DynamicUser = true;

        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        # Name resolution goes through glibc, which reaches the local resolver
        # over a unix socket.
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
      };
    };

    services.caddy.globalConfig = ''
      log ${caddyLogger}-errors {
        include http.log.error.${caddyLogger}
        output discard
      }
    '';

    # Caddy passes Host through and sets X-Forwarded-Proto by default; the
    # server builds the file addresses from both. Release files are streamed
    # from GitHub, so every write goes to the client at once.
    services.caddy.virtualHosts."${config.custom.installerDomain}" = {
      logFormat = null;
      extraConfig = ''
        log ${caddyLogger} {
          output discard
        }
        reverse_proxy 127.0.0.1:${toString port} {
          flush_interval -1
        }
      '';
    };
  };
}
