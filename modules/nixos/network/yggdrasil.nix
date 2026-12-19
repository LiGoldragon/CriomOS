{
  config,
  lib,
  pkgs,
  horizon,
  constants,
  ...
}:
let
  inherit (lib) optionalString;
  hasYggPubKey = horizon.node.keys.yggdrasil != null;
  inherit (constants.fileSystem.yggdrasil)
    preCriadJson
    subDirName
    pubKeyJson
    interfaceName
    combinedConfigJson
    ;
  inherit (constants.network.yggdrasil) ports;

  package = pkgs.callPackage ../../../packages/yggdrasil-overlay { };
  yggExec = "${package}/bin/yggdrasil";
  yggCtlExec = "${package}/bin/yggdrasilctl";

  mkConfigFile =
    conf:
    pkgs.writeTextFile {
      name = "yggdrasilConf.json";
      text = builtins.toJSON conf;
    };

  yggdrasilConfig = {
    IfName = "yggTun";
    NodeInfoPrivacy = true;
    MulticastInterfaces = [
      {
        Regex = ".*";
        Beacon = true;
        Listen = true;
        Port = ports.linkLocalTCP;
      }
    ];
  };

  configFile = mkConfigFile yggdrasilConfig;

  # Scoped IPv6 addresses in the cluster proposal advertise trusted, directly
  # reachable underlays. The peer's zone is not the dialing host's interface.
  underlayPeers = lib.optionals (hasYggPubKey && (horizon.node.behavesAs.edge or false)) (
    lib.concatLists (lib.mapAttrsToList (_: peer:
      let
        identity = peer.keys.yggdrasil or null;
      in
      lib.optionals (identity != null && builtins.match "[a-fA-F0-9]{64}" identity.publicKey != null) (
        lib.concatMap (address:
          let matched = builtins.match "(fe80:[a-fA-F0-9:]+)%[a-zA-Z0-9_.-]{1,15}" address;
          in lib.optional (matched != null) {
            address = builtins.head matched;
            key = identity.publicKey;
          }
        ) (peer.network.linkLocalIps or [ ])
      )
    ) (horizon.exNodes or { }))
  );
  underlayPeersFile = pkgs.writeText "yggdrasil-underlay-peers.json" (builtins.toJSON underlayPeers);

  # The node's own scoped addresses are the ones its peers dial, so they never
  # change: each interface they name takes the link-local derived from its
  # hardware address (EUI-64), not one derived from the connection profile,
  # which changes whenever the profile is made again.
  ownUnderlayInterfaces = lib.unique (lib.concatMap (address:
    let matched = builtins.match "fe80:[a-fA-F0-9:]+%([a-zA-Z0-9_.-]{1,15})" address;
    in lib.optional (matched != null) (builtins.head matched)
  ) (horizon.node.network.linkLocalIps or [ ]));
  # NetworkManager reads a connection default as the integer of its enum, and
  # takes a name such as "eui64" for unset: 0 is EUI-64.
  eui64AddressGeneration = 0;

  # Wi-Fi can pass unicast while filtering Yggdrasil's multicast beacons.
  # Yggdrasil's dialer takes the IPv6 zone from InterfacePeers' source
  # interface, not from the peer URI. Preserve ordinary peers and multicast.
  mergeUnderlayPeers =
    if underlayPeers == [ ] then ''
      ${pkgs.jq}/bin/jq --slurp add ${preCriadJson} ${configFile} > ${combinedConfigJson}
    '' else ''
      set -o pipefail
      peers=$(
        ${pkgs.iproute2}/bin/ip -json link show |
          ${pkgs.jq}/bin/jq -c --slurpfile peers ${underlayPeersFile} --argjson port ${toString ports.linkLocalTCP} '
            reduce (
              .[] | select(.link_type == "ether" and (.flags | index("MULTICAST")))
              | .ifname | select(test("^[a-zA-Z0-9_.-]{1,15}$"))
            ) as $link ({}; .[$link] = (
              [$peers[0][] | "tls://[\(.address)]:\($port)?key=\(.key)"] | unique
            ))
          '
      )
      ${pkgs.jq}/bin/jq --slurp --argjson peers "$peers" '
        add | .InterfacePeers |= reduce ($peers | to_entries[]) as $link (
          . // {};
          .[$link.key] |= reduce $link.value[] as $peer (. // []; if index($peer) then . else . + [$peer] end)
        )
      ' ${preCriadJson} ${configFile} > ${combinedConfigJson}
    '';

  seedYggdrasil = !hasYggPubKey;

  seedYggdrasilScript = pkgs.writeScript "createYggdrasilKeys.sh" ''
    if [[ ! -e ${preCriadJson} ]]; then
      ${yggExec} -genconf -json | \
        ${pkgs.jq}/bin/jq '{ PublicKey, PrivateKey }' > ${preCriadJson}.tmp
      mv ${preCriadJson}.tmp ${preCriadJson}
    fi
  '';

in
{
  options.criomos.yggdrasil.logLevel = lib.mkOption {
    type = lib.types.enum [ "error" "warn" "info" "debug" "trace" ];
    default = "info";
    description = "Yggdrasil log level. Publication Connected wakes require info, debug or trace.";
  };

  config = {
    environment.systemPackages = [ package ];

    networking.networkmanager.settings = lib.listToAttrs (map (interface: {
      name = "connection-underlay-${interface}";
      value = {
        match-device = "interface-name:${interface}";
        "ipv6.addr-gen-mode" = eui64AddressGeneration;
      };
    }) ownUnderlayInterfaces);

    networking.firewall = {
      allowedUDPPorts = [ ports.multicast ];
      allowedTCPPorts = [ ports.linkLocalTCP ];
      trustedInterfaces = [ interfaceName ];
    };

    systemd = {
      services = {
        yggdrasil = {
          description = "Yggdrasil Network Service";
          bindsTo = [ "network-online.target" ];
          after = [ "network-online.target" ];
          wantedBy = [ "multi-user.target" ];

          preStart = ''
            ${optionalString seedYggdrasil seedYggdrasilScript}
            ${mergeUnderlayPeers}
          '';

          postStart = optionalString seedYggdrasil "${yggCtlExec} -json getself > ${pubKeyJson}";

          serviceConfig = {
            ExecStart = ''
              ${yggExec} -loglevel ${config.criomos.yggdrasil.logLevel} -useconffile ${combinedConfigJson}
            '';

            ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
            Restart = "always";

            StateDirectory = subDirName;
            RuntimeDirectory = subDirName;
            RuntimeDirectoryMode = "0750";

            AmbientCapabilities = "CAP_NET_ADMIN CAP_NET_BIND_SERVICE";
            CapabilityBoundingSet = "CAP_NET_ADMIN CAP_NET_BIND_SERVICE";
            SecureBits = "keep-caps";
            DynamicUser = true;
            MemoryDenyWriteExecute = true;
            ProtectControlGroups = true;
            ProtectHome = "tmpfs";
            ProtectKernelModules = true;
            ProtectKernelTunables = true;
            RestrictAddressFamilies = "AF_UNIX AF_INET AF_INET6 AF_NETLINK";
            RestrictNamespaces = true;
            RestrictRealtime = true;
            SystemCallArchitectures = "native";
            SystemCallFilter = [
              "@system-service"
              "~@privileged @keyring"
            ];
          };
        };
      };

    };
  };
}
