# Zapret DPI bypass for Turkey — NixOS module.

{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.zapret-turkey;

  presets = builtins.fromJSON (builtins.readFile ./presets.json);
  presetNames = builtins.attrNames presets;

  normalizeDomain =
    raw:
    let
      s = lib.toLower (lib.strings.trim raw);
      noScheme = lib.removePrefix "https://" (lib.removePrefix "http://" s);
      noAuth = if lib.hasInfix "@" noScheme then lib.last (lib.splitString "@" noScheme) else noScheme;
      noFragment = lib.head (lib.splitString "#" noAuth);
      noQuery = lib.head (lib.splitString "?" noFragment);
      noPath = lib.head (lib.splitString "/" noQuery);
      noPort = if lib.hasInfix ":" noPath then lib.head (lib.splitString ":" noPath) else noPath;
      noWildcard = lib.removePrefix "*." (lib.removePrefix "." noPort);
      noWww = lib.removePrefix "www." noWildcard;
    in
    lib.removeSuffix "." noWww;

  presetDomains = lib.concatMap (name: presets.${name}) cfg.presets;
  normalizedDomains = lib.unique (map normalizeDomain (presetDomains ++ cfg.extraDomains));
  excludedDomains = lib.unique (map normalizeDomain cfg.excludeDomains);
  isExcluded =
    domain:
    lib.any (excluded: domain == excluded || lib.hasSuffix ".${excluded}" domain) excludedDomains;
  effectiveDomains = lib.filter (domain: !(isExcluded domain)) normalizedDomains;

  hasNftables = config.networking.nftables.enable;
  nftPort = port: lib.replaceStrings [ ":" ] [ "-" ] port;
  nftUdpPorts = lib.concatStringsSep ", " (map nftPort cfg.udpPorts);

  # Per-profile hostlist. The upstream services.zapret module appends a single
  # --hostlist to the end of the command line, which only applies to the last
  # --new profile. Pass the list in every profile instead.
  hostsFile = pkgs.writeText "zapret-turkey-hosts" (
    lib.concatStringsSep "\n" effectiveDomains + "\n"
  );
  excludedHostsFile = pkgs.writeText "zapret-turkey-excluded-hosts" (
    lib.concatStringsSep "\n" excludedDomains + "\n"
  );
  domainFilter =
    if cfg.bypassAll then
      lib.optional (excludedDomains != [ ]) "--hostlist-exclude ${excludedHostsFile}"
    else
      lib.optional (effectiveDomains != [ ]) "--hostlist ${hostsFile}";

  # Current Turkey strategy: multidisorder + a one-byte sequence overlap.
  # This is the technique zapret2's Turkish ISP presets use for Superonline,
  # Turk Telekom and Kablonet, and it survives SNI-based DPI.
  tcpDesync = [
    "--dpi-desync=multidisorder"
    "--dpi-desync-split-pos=2"
    "--dpi-desync-split-seqovl=1"
  ];

  # Keep Discord voice / STUN working. 443 (QUIC) is filtered by SNI, while
  # the high ports are matched by protocol because they carry no hostname.
  udpPortFilter = ports: lib.concatStringsSep "," (map nftPort ports);
  voiceUdpPorts = lib.filter (port: port != "443") cfg.udpPorts;

  turkeyProfiles =
    [ ([ "--filter-tcp=443" ] ++ tcpDesync ++ domainFilter) ]
    ++ lib.optionals cfg.httpSupport [
      ([ "--filter-tcp=80" ] ++ tcpDesync ++ domainFilter)
    ]
    ++ lib.optionals (cfg.udpSupport && lib.elem "443" cfg.udpPorts) [
      (
        [
          "--filter-udp=443"
          "--dpi-desync=fake"
        ]
        ++ lib.optional (cfg.repeats != null) "--dpi-desync-repeats=${toString cfg.repeats}"
        ++ domainFilter
      )
    ]
    ++ lib.optionals (cfg.udpSupport && voiceUdpPorts != [ ]) [
      (
        [
          "--filter-udp=${udpPortFilter voiceUdpPorts}"
          "--filter-l7=discord,stun"
          "--dpi-desync=fake"
        ]
        ++ lib.optional (cfg.repeats != null) "--dpi-desync-repeats=${toString cfg.repeats}"
      )
    ];

  turkeyParams = lib.flatten (lib.intersperse [ "--new" ] turkeyProfiles);

  # Legacy strategy kept for ISPs where the split technique does not work.
  # The upstream module adds the hostlist at the end of the command line.
  fakeParams = [
    "--dpi-desync=fake"
  ]
  ++ lib.optional (cfg.ttl != null) "--dpi-desync-ttl=${toString cfg.ttl}"
  ++ lib.optional (cfg.autottl != null) "--dpi-desync-autottl=${toString cfg.autottl}"
  ++ lib.optional (cfg.fooling != "") "--dpi-desync-fooling=${cfg.fooling}"
  ++ [ "--dpi-desync-any-protocol" ]
  ++ lib.optional (cfg.repeats != null) "--dpi-desync-repeats=${toString cfg.repeats}"
  ++ cfg.extraParams;

  generatedParams = if cfg.strategy == "turkey" then turkeyParams else fakeParams;

  zapretHasUdpOptions = lib.versionAtLeast lib.version "25.05pre";
  resolvedUsesSettings = lib.versionAtLeast lib.version "26.05pre";
in
{
  options.services.zapret-turkey = {
    enable = lib.mkEnableOption "the Zapret DPI bypass service tuned for Turkey";

    presets = lib.mkOption {
      type = lib.types.listOf (lib.types.enum presetNames);
      default = [
        "discord"
        "roblox"
      ];
      example = [
        "discord"
        "roblox"
        "youtube"
        "twitter"
        "instagram"
        "telegram"
      ];
      description = ''
        Curated domain presets to bypass. Subdomains are covered automatically.
        Run `zapret-turkey list-presets` to see the available names.
      '';
    };

    extraDomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "example.com"
        "https://www.example.net/some/path"
      ];
      description = ''
        Extra domains to bypass. Bare domains, `*.domain` and full URLs are
        accepted; the host is extracted and normalized automatically.
      '';
    };

    excludeDomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Domains to remove from the whitelist. Subdomains are excluded too.
        With `bypassAll`, these become the blacklist instead.
      '';
    };

    bypassAll = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Bypass every domain instead of using a whitelist. This is the
        zero-maintenance mode, at the cost of processing more traffic.
      '';
    };

    strategy = lib.mkOption {
      type = lib.types.enum [
        "turkey"
        "fake"
        "custom"
      ];
      default = "turkey";
      description = ''
        Packet strategy.

        `turkey` (default) uses `multidisorder` with a sequence overlap. This
        is the technique that currently works on Superonline, Turk Telekom
        and Kablonet. It does not use a fake TTL.

        `fake` is the older `--dpi-desync=fake` strategy with `ttl`/`autottl`
        and `fooling`. Use it only if `turkey` does not work on your line.

        `custom` uses `extraParams`/`params` verbatim.
      '';
    };

    ttl = lib.mkOption {
      type = lib.types.nullOr lib.types.int;
      default = 3;
      description = ''
        TTL for generated fake packets (`--dpi-desync-ttl`). Only used by
        `strategy = "fake"`. Set to null to omit. It is ignored if `autottl`
        is also set.
      '';
    };

    autottl = lib.mkOption {
      type = lib.types.nullOr lib.types.int;
      default = null;
      description = ''
        Auto-TTL delta (`--dpi-desync-autottl`). Only used by
        `strategy = "fake"`. nfqws lets it override `ttl` whenever both are
        present, so enable it only when a fixed TTL fails on your line.
      '';
    };

    fooling = lib.mkOption {
      type = lib.types.str;
      default = "md5sig";
      description = "Fooling method(s) for fake packets (`--dpi-desync-fooling`). Only used by `strategy = \"fake\"`. Empty string omits it.";
    };

    repeats = lib.mkOption {
      type = lib.types.nullOr lib.types.int;
      default = 6;
      description = "How many times fake packets are sent (`--dpi-desync-repeats`). Used for UDP fakes and by `strategy = \"fake\"`. Set to null to omit.";
    };

    params = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = if cfg.strategy == "custom" then cfg.extraParams else generatedParams;
      example = [
        "--dpi-desync=fake,disorder2"
        "--dpi-desync-ttl=1"
        "--dpi-desync-autottl=2"
      ];
      description = ''
        Full nfqws parameter list. When set explicitly, it replaces the
        generated strategy parameters.
      '';
    };

    extraParams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Extra nfqws flags appended to the generated parameters. With
        `strategy = "custom"`, these are the only parameters used.
      '';
    };

    qnum = lib.mkOption {
      type = lib.types.int;
      default = 200;
      description = "NFQUEUE number. Change only if it conflicts with another service.";
    };

    httpSupport = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Route HTTP (port 80) as well as HTTPS.";
    };

    httpMode = lib.mkOption {
      type = lib.types.enum [
        "first"
        "full"
      ];
      default = "first";
      description = "HTTP processing mode. Use `full` if the DPI inspects whole sessions.";
    };

    udpSupport = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Route UDP traffic (QUIC, Discord voice, Roblox, STUN/TURN).";
    };

    udpPorts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "443"
        "3478"
        "3479"
        "3480"
        "3481"
        "50000:65535"
      ];
      description = "UDP ports/ranges to route. Ranges use `:` (converted to nftables `-` automatically).";
    };

    manageFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Let this module install the NFQUEUE rules. Handles both iptables and
        nftables. Disable if you manage the firewall yourself.
      '';
    };

    secureDns = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Enable systemd-resolved with DNS-over-TLS and route all queries to the
        configured DNS servers. This fixes Turkish ISP DNS poisoning.
      '';
    };

    dnsServers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "1.1.1.1"
        "1.0.0.1"
        "8.8.8.8"
        "8.8.4.4"
      ];
      description = "DNS servers used when `secureDns` is enabled. They must support DNS-over-TLS.";
    };

    dnssec = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable DNSSEC validation. Disabled by default because it can break some networks.";
    };

    effectiveDomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = effectiveDomains;
      description = "The computed whitelist, useful for debugging (`nix eval`).";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = cfg.strategy != "custom" || cfg.params != [ ];
            message = "services.zapret-turkey.strategy = \"custom\" requires a non-empty services.zapret-turkey.params.";
          }
          {
            assertion = !cfg.udpSupport || cfg.udpPorts != [ ];
            message = "services.zapret-turkey.udpSupport requires at least one udpPorts entry.";
          }
        ];

        warnings =
          lib.optional (!cfg.bypassAll && effectiveDomains == [ ])
            "services.zapret-turkey has no domains configured; zapret will bypass all domains."
          ++ lib.optional (
            cfg.manageFirewall && !hasNftables && !config.networking.firewall.enable
          ) "services.zapret-turkey.manageFirewall = true, but networking.firewall is disabled and nftables is not enabled. Enable the firewall or manage NFQUEUE rules yourself."
          ++ lib.optional (!zapretHasUdpOptions && cfg.udpSupport && !hasNftables)
            "services.zapret-turkey.udpSupport needs NixOS 25.05 or newer with the iptables backend. Use nftables or upgrade NixOS.";

        services.zapret = {
          enable = true;
          configureFirewall = cfg.manageFirewall && !hasNftables;
          params = cfg.params;
          # The turkey strategy puts a per-profile --hostlist/--hostlist-exclude
          # inside cfg.params, because the nfqws hostlist only applies to the
          # profile it follows. The legacy fake strategy keeps using the
          # upstream single-profile whitelist.
          whitelist =
            if cfg.strategy == "turkey" || cfg.bypassAll then
              [ ]
            else if zapretHasUdpOptions then
              effectiveDomains
            else
              (if effectiveDomains == [ ] then null else effectiveDomains);
          blacklist =
            if cfg.strategy == "turkey" || !cfg.bypassAll then
              [ ]
            else if zapretHasUdpOptions then
              excludedDomains
            else
              (if excludedDomains != [ ] then excludedDomains else null);
          qnum = cfg.qnum;
          httpSupport = cfg.httpSupport;
        }
        // lib.optionalAttrs zapretHasUdpOptions {
          httpMode = cfg.httpMode;
          udpSupport = cfg.udpSupport;
          udpPorts = cfg.udpPorts;
        };

        boot.kernelModules = [
          "nf_conntrack"
          "nfnetlink_queue"
        ]
        ++ lib.optionals (!hasNftables) [
          "xt_NFQUEUE"
          "xt_connbytes"
          "xt_multiport"
        ];
      }

      (lib.mkIf (!cfg.bypassAll) {
        environment.etc."zapret-turkey/domains.txt".text =
          lib.concatStringsSep "\n" effectiveDomains + "\n";
      })

      (lib.mkIf cfg.secureDns {
        networking.nameservers = lib.mkDefault cfg.dnsServers;
        networking.dhcpcd.extraConfig = lib.mkDefault "nohook resolv.conf";
        services.resolved =
          {
            enable = true;
          }
          // (
            if resolvedUsesSettings then
              {
                settings.Resolve = {
                  DNS = cfg.dnsServers;
                  FallbackDNS = cfg.dnsServers;
                  Domains = [ "~." ];
                  DNSSEC = if cfg.dnssec then "yes" else "no";
                  DNSOverTLS = "yes";
                };
              }
            else
              {
                dnssec = if cfg.dnssec then "true" else "false";
                dnsovertls = "true";
                fallbackDns = cfg.dnsServers;
                extraConfig = "Domains=~.";
              }
          );
      })

      (lib.mkIf (cfg.manageFirewall && hasNftables) {
        networking.nftables.ruleset = lib.mkAfter (
          "table inet zapret {\n"
          + "  chain postrouting {\n"
          + "    type filter hook postrouting priority mangle; policy accept;\n"
          + "\n"
          + "    # HTTPS\n"
          + "    tcp dport 443 ct original packets 1-6 meta mark & 0x40000000 == 0 queue num ${toString cfg.qnum} bypass\n"
          + lib.optionalString cfg.httpSupport (
            "    # HTTP\n"
            + "    tcp dport 80 ${
                  lib.optionalString (cfg.httpMode == "first") "ct original packets 1-6 "
                }meta mark & 0x40000000 == 0 queue num ${toString cfg.qnum} bypass\n"
          )
          + lib.optionalString cfg.udpSupport (
            "    # UDP (QUIC, Discord voice/RTC, Roblox, STUN/TURN)\n"
            + "    udp dport { ${nftUdpPorts} } meta mark & 0x40000000 == 0 queue num ${toString cfg.qnum} bypass\n"
          )
          + "  }\n"
          + "}\n"
        );
      })
    ]
  );
}
