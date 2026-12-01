{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  package = inputs.website.packages.${pkgs.stdenv.hostPlatform.system}.halogenos-website;

  # The site is server-rendered, so Caddy proxies a running process rather than
  # serving a directory. Forgejo already holds 3000 on this host.
  port = 3001;

  stateDir = "/var/lib/halogenos-website";

  caddyLogger = "halogenos-website";

  contentSecurityPolicy = [
    { default-src = [ "'none'" ]; }
    { script-src = [ "'self'" ]; }
    { style-src = [ "'self'" ]; }
    # The server renders per-element custom properties into `style` attributes.
    { style-src-attr = [ "'unsafe-inline'" ]; }
    { img-src = [ "'self'" ]; }
    { font-src = [ "'self'" ]; }
    { connect-src = [ "'self'" ]; }
    { base-uri = [ "'none'" ]; }
    { form-action = [ "'none'" ]; }
    { frame-ancestors = [ "'none'" ]; }
  ];

  contentSecurityPolicyDirectives =
    (pkgs.formats.json { }).generate "halogenos-website-csp-directives.json"
      (
        lib.concatMap (lib.mapAttrsToList (name: sources: { inherit name sources; })) contentSecurityPolicy
      );

  # Nuxt renders an import map and its runtime config into every page as
  # inline scripts. Their hashes are taken from the pages of the pinned server
  # at build time and added to `script-src`, so an update of the site cannot
  # leave a stale hash behind.
  contentSecurityPolicyHeader =
    pkgs.runCommand "halogenos-website-csp-header" { nativeBuildInputs = [ pkgs.python3 ]; }
      ''
        python3 -I ${./website-csp.py} \
          --server ${lib.getExe package} \
          --directives ${contentSecurityPolicyDirectives} \
          --route / \
          --route /features \
          --output $out
      '';
in
{
  options.custom.webDomain = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = ''
      Domain the halogenOS website answers on (e.g., halogenos.org). Null on a
      host that does not serve it; the service and both vhosts then do not
      exist at all. The `www` label of the same name redirects to it.
    '';
  };

  config = lib.mkIf (config.custom.webDomain != null) {
    systemd.services.halogenos-website = {
      description = "halogenOS website";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      environment = {
        # Without this the Nitro server binds every interface, and the point of
        # putting Caddy in front is that nothing else can reach it.
        NITRO_HOST = "127.0.0.1";
        NITRO_PORT = toString port;
      };

      serviceConfig = {
        ExecStart = lib.getExe package;
        Restart = "on-failure";
        StandardOutput = "null";
        StandardError = "null";

        DynamicUser = true;
        StateDirectory = "halogenos-website";

        # The release catalog is cached under `.data/cache` relative to the
        # working directory, so it survives a restart only while that directory
        # is fixed and writable. Everything else the process needs is in the
        # store.
        WorkingDirectory = stateDir;

        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        # AF_UNIX belongs here even though the server speaks TCP only: name
        # resolution goes through glibc, which reaches the local resolver over
        # a unix socket, and without it the release fetcher cannot resolve the
        # upstream API at all.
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

    # The site keeps no request logs. Caddy logs request errors, client address
    # included, under the logger name of the host, so the apex gets a named
    # logger whose errors are discarded with its access log.
    services.caddy.globalConfig = ''
      log ${caddyLogger}-errors {
        include http.log.error.${caddyLogger}
        output discard
      }
    '';

    services.caddy.virtualHosts = {
      "${config.custom.webDomain}" = {
        logFormat = null;
        extraConfig = ''
          log ${caddyLogger} {
            output discard
          }
          import ${contentSecurityPolicyHeader}
          reverse_proxy 127.0.0.1:${toString port}
        '';
      };

      # One canonical address for the site. The redirect carries the path so a
      # link written against the www name keeps working, and it is permanent
      # because the apex is the address this site is published under.
      "www.${config.custom.webDomain}" = {
        logFormat = null;
        extraConfig = ''
          redir https://${config.custom.webDomain}{uri} permanent
        '';
      };
    };
  };
}
