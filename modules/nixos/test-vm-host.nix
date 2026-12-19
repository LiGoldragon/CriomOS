{
  lib,
  horizon,
  ...
}:

# TestVm host emission (design report 47, surface 5; C2 — reports
# 50/4-design-proposal §1).
#
# The host's VM-hosting facts are now CLUSTER-AUTHORED, read off the host's
# own projection (`horizon.node.capabilities`, a `vmHost` payload),
# NOT invented in this Nix layer. The host declares one
#
#     (VmHost <guest_subnet> <kvm> <maximum_guests>)
#
# service carrying the tap subnet (one sliced CIDR), KVM availability, and an
# optional capacity ceiling. This replaces the bespoke hardcoded
# `169.254.100+index.1` host-endpoint scheme and the `inputs ? microvm` flake
# probe the live runs hand-rolled.
#
# For each projected ex_node that this node HOSTS (machine.superNode ==
# thisNode) and that is a TestVm guest (behavesAs.testVm), this host emits a
# real KVM microVM via microvm.nix: its own kernel + a real virtual disk,
# sized from the guest's projected cores / ramGb / diskGb. NOT an nspawn
# container — the psyche chose the faithful VM (frame-and-intent 47).
#
# Per guest it emits:
#   (a) a microvm.vms.<guest> declaration (qemu/KVM, vcpu/mem/disk from the
#       guest's machine facts, a tap interface, autostart = false);
#   (b) an ADDITIVE host tap: a dedicated systemd.network .network that
#       matches ONLY the guest's tap device by name, gives the host a /32
#       endpoint SLICED FROM the host's declared `guest_subnet` (a link-local
#       endpoint in that subnet, NOT the host's routed node IP) and a
#       single-host route to the guest's node IP (/128 for an IPv6 guest IP,
#       /32 for IPv4). It does NOT touch, replace, or reorder the
#       host's existing interfaces / routing / firewall — it is a new tap and
#       the guest's own address only (psyche constraint 5hir5bnz);
#   (c) a networking.hosts entry resolving the GUEST's criome domain to the
#       GUEST's IP (not the host's);
#   (d) a NON-autostart unit — autostart = false keeps the guest out of
#       config.microvm.autostart, so the host builds the guest's
#       microvm@<guest>.service but does not start it at boot. The VM is
#       launched to run a test and stopped after (frame-and-intent 47).
#
# Gating: emission requires the host to DECLARE a VmHost service whose `kvm`
# is `Available`. A host with no VmHost service (or with kvm `Absent`) emits
# nothing, even if it happens to host TestVm guests — the cluster has not
# authored it as a VM host. When `maximum_guests` is declared, the hosted set
# must fit, or evaluation fails (over-subscription is a cluster-model error,
# not something to silently truncate).

let
  inherit (lib)
    mkIf
    mkMerge
    foldl'
    listToAttrs
    findFirst
    toInt
    unique
    optional
    ;
  inherit (builtins)
    head
    split
    elemAt
    attrValues
    filter
    genList
    length
    concatMap
    ;

  thisNode = horizon.node.name;
  exNodes = horizon.exNodes or { };
  clusterName = horizon.cluster;

  # ---- The host's cluster-authored VmHost capability ---------------------
  #
  # `horizon.node.capabilities` carries one tagged record per capability.
  # Read the VmHost payload from the current projected capability rather than
  # reconstructing the cluster's declaration here.
  nodeServices = import ../../nix-helpers/node-services.nix { inherit lib; };
  capabilities = horizon.node.capabilities;
  vmHost =
    if nodeServices.has capabilities "vmHost" then nodeServices.payload capabilities "vmHost" else null;

  # KVM availability is a closed-set domain value the projection renders as
  # the atom `Available` / `Absent`. Accelerated emission requires Available.
  kvmAvailable = vmHost != null && (vmHost.kvm or "Absent") == "Available";

  # The declared capacity ceiling, if any (maximumGuests is omitted from the
  # projection when the cluster authored no ceiling).
  maximumGuests = if vmHost == null then null else (vmHost.maximumGuests or vmHost.maximum_guests or null);

  stripCidr = ip: if ip == null then null else head (split "/" ip);

  # ---- Per-guest tap endpoint, SLICED from `guest_subnet` -----------------
  #
  # The host's declared `guest_subnet` (e.g. `169.254.100.0/22`) is the CIDR
  # the per-guest taps live in. Each guest gets the host a distinct /32
  # link-local endpoint INSIDE that subnet, keyed deterministically by the
  # guest index — base address + (index + 1). This is NOT the host's routed
  # node IP (preserving 5hir5bnz host-untouched): it is a fresh link-local
  # address carved from the cluster-authored subnet, reachable only over the
  # tap. The guest is reached back via the explicit /32 route to its node IP.
  subnetBase = if vmHost == null then null else stripCidr (vmHost.guestSubnet or vmHost.guest_subnet or null);

  # Split a dotted-decimal IPv4 into its four integer octets.
  octetsOf = ip: map toInt (filter (s: s != "" && !(builtins.isList s)) (split "\\." ip));

  # base + offset within the subnet, carrying across the low octets. The
  # endpoints stay well inside a /22 (1024 hosts) for any realistic guest
  # count, so a plain low-octet add is enough; we still carry into the third
  # octet so a /24-base author also gets distinct addresses.
  hostTapAddress =
    index:
    let
      octets = octetsOf subnetBase;
      o0 = elemAt octets 0;
      o1 = elemAt octets 1;
      o2 = elemAt octets 2;
      o3 = elemAt octets 3;
      # offset by (index + 1) so the first guest's host endpoint is base+1,
      # never the subnet's network address itself.
      flat = o3 + index + 1;
      lowOctet = flat - (flat / 256) * 256;
      thirdOctet = o2 + flat / 256;
    in
    "${toString o0}.${toString o1}.${toString thirdOctet}.${toString lowOctet}";

  # microvm interface ids must be short (<= 15 chars for a Linux iface name).
  # `vmt<index>` is stable and well under the limit.
  tapId = index: "vmt${toString index}";

  # Deterministic, locally-administered unicast MAC per guest tap (the
  # 02:.. prefix marks it locally administered). Keyed by index so each guest
  # gets a distinct MAC; additive, never collides with hardware MACs. The last
  # octet is the 1-based index zero-padded to two hex-ish decimal digits
  # (supports up to 99 guests per host, far beyond any real need).
  tapMac =
    index:
    let
      n = index + 1;
      twoDigit = if n < 10 then "0${toString n}" else toString n;
    in
    "02:00:00:00:00:${twoDigit}";

  hostSetOf =
    node:
    (optional ((node.machine.host or null) != null) node.machine.host)
    ++ (node.machine.additionalHosts or [ ]);

  allNodes = [ horizon.node ] ++ attrValues exNodes;
  publicKeyOf =
    name:
    let
      node = findFirst (candidate: candidate.name == name) null allNodes;
    in
    if node == null then null else (node.nixPublicKeyLine or null);

  # The TestVm guests this node hosts: projected ex_nodes whose machine names
  # this node as super_node and that derive behavesAs.testVm. Only primary
  # hosts emit microvm.vms — the additional co-host relation is for image
  # exchange, not for booting the VM on every peer.
  hostedTestVms = filter (
    node: (node.machine.host or null) == thisNode && (node.behavesAs.testVm or false)
  ) (attrValues exNodes);

  # The TestVm guests this node co-hosts: primary OR additional host-set
  # membership. Unit 3's trust boundary is broader than microvm emission: a
  # secondary host must trust the primary host's image key (and conversely) so
  # the declared host-set can exchange the guest image, while non-hosts stay
  # outside the additive trust set.
  coHostedTestVirtualMachines = filter (
    node: (node.behavesAs.testVm or false) && builtins.elem thisNode (hostSetOf node)
  ) (attrValues exNodes);

  coHostNames = concatMap (
    node: filter (name: name != thisNode) (hostSetOf node)
  ) coHostedTestVirtualMachines;
  imageExchangePublicKeys = unique (filter (key: key != null) (map publicKeyOf coHostNames));

  # Respect the declared ceiling: a host that advertises maximum_guests = N
  # must not host more than N TestVm guests. Over-subscription is a cluster
  # authoring error — fail loudly rather than silently truncating the set.
  hostedCount = length hostedTestVms;
  capacityOk = maximumGuests == null || hostedCount <= maximumGuests;
  capacityChecked =
    if capacityOk then
      hostedTestVms
    else
      throw ''
        TestVm host ${thisNode} advertises maximum_guests = ${toString maximumGuests}
        but the projection hosts ${toString hostedCount} TestVm guests. Raise the
        host's VmHost maximum_guests or move guests to another host.
      '';

  indexed = genList (i: {
    index = i;
    guest = elemAt capacityChecked i;
  }) hostedCount;

  guestName = entry: entry.guest.name;
  guestIp = entry: stripCidr (entry.guest.network.nodeIp or null);
  # A guest's node IP can be either family. An IPv6 host route needs a /128
  # single-host prefix; an IPv4 host route needs /32. A colon in the bare
  # address marks IPv6 (the host tap endpoint stays /32 — it is always an
  # IPv4 link-local address sliced from the IPv4-only guest_subnet).
  guestRoutePrefix = ip: if lib.hasInfix ":" ip then "128" else "32";
  guestIsIpv6 = entry: (guestIp entry != null) && lib.hasInfix ":" (guestIp entry);
  guestCores = entry: entry.guest.machine.hardware.cores;
  guestRamGb = entry: entry.guest.machine.hardware.ramGib or 2;
  guestDiskGb = entry: entry.guest.machine.diskGib or 20;
  guestDomain = entry: entry.guest.criomeDomainName or "${guestName entry}.${clusterName}.criome";
  # TestVm is an on-demand Horizon role: launch it for a test and stop it
  # afterwards. The current projection has no standing guest class.
  guestAutostart = _entry: false;

  # A guest the cluster data makes a Git server runs the Git server module in
  # its own system, which this host declares: the module reads the guest's
  # view of the cluster, the guest as its node and this host among the others,
  # and the guest names this host by its Yggdrasil address, the one it reaches
  # through the tap.
  guestIsGitServer = entry: entry.guest.isGitServer or false;
  guestHorizon = entry: {
    node = entry.guest;
    exNodes = (lib.filterAttrs (name: _: name != guestName entry) exNodes) // {
      "${thisNode}" = horizon.node;
    };
    inherit (horizon) users cluster;
  };
  hostYggdrasilAddress =
    if (horizon.node.keys.yggdrasil or null) == null then null else horizon.node.keys.yggdrasil.address;

  # (a) + (d): the microvm.vms.<guest> declarations.
  vmDeclarations = listToAttrs (
    map (entry: {
      name = guestName entry;
      value = {
        # (d) NON-autostart for the projected on-demand TestVm role.
        autostart = guestAutostart entry;
        specialArgs = lib.optionalAttrs (guestIsGitServer entry) { horizon = guestHorizon entry; };
        config = {
          imports = lib.optional (guestIsGitServer entry) ./git-server.nix;
          networking.hosts = lib.mkIf (guestIsGitServer entry && hostYggdrasilAddress != null) {
            "${hostYggdrasilAddress}" = [ horizon.node.criomeDomainName ];
          };
          microvm = {
            hypervisor = "qemu"; # real KVM-accelerated VM, own kernel.
            vcpu = guestCores entry;
            mem = (guestRamGb entry) * 1024; # MiB
            # (a) a real virtual disk — a host-side image auto-created at the
            # declared size, mounted as the guest root. This is a genuine
            # virtual block device, not a shared host store.
            volumes = [
              {
                image = "/var/lib/microvms/${guestName entry}/root.img";
                mountPoint = "/";
                size = (guestDiskGb entry) * 1024; # MiB
                autoCreate = true;
                fsType = "ext4";
                label = "nixos";
              }
            ];
            # (b) the guest side of the tap — a single tap NIC.
            interfaces = [
              {
                type = "tap";
                id = tapId entry.index;
                mac = tapMac entry.index;
              }
            ];
          };
          networking.hostName = guestName entry;

          # (e) GUEST-SIDE tap networking — WITHOUT this the guest boots
          # network-dark (the host route to it is then moot). Bind the guest's
          # own node IP to its tap NIC (matched by the deterministic tap MAC, so
          # it is robust to in-guest interface renaming) and send all off-link
          # IPv6 to the host's tap endpoint (fe80::1), which the host forwards
          # to peer guests. The guest keeps its kernel link-local for NDP to the
          # host; GatewayOnLink marks fe80::1 directly reachable on the tap.
          systemd.network = lib.mkIf (guestIsIpv6 entry) {
            enable = true;
            networks."10-vm-guest-tap" = {
              matchConfig.MACAddress = tapMac entry.index;
              address = [ "${guestIp entry}/128" ];
              routes = [
                {
                  Destination = "::/0";
                  Gateway = "fe80::1";
                  GatewayOnLink = true;
                }
              ];
              linkConfig.RequiredForOnline = "no";
            };
          };
          networking.useNetworkd = lib.mkIf (guestIsIpv6 entry) true;

          # (f) GUEST-SIDE login surface — sshd (keys only) + the cluster's
          # admin SSH keys on root. Without it the emitted boot image comes up
          # network-reachable (e) but has no daemon to answer and no authorized
          # key, so it is neither enterable nor deployable-into: lojix can only
          # activate the full CriomOS node INSIDE the guest once it can ssh in.
          # This lifts the full-node login identity (normalize.nix sshd
          # keys-only + users.nix root authorizedKeys = adminSshPublicKeys) down to
          # the bootstrap layer. Generic to EVERY TestVm guest (the vm-testing
          # node and the mirror alpha/beta endpoints alike), never
          # guest-specific. Keys are the HOST's projected adminSshPublicKeys: an
          # ex_node projection carries no admin keys of its own, and the
          # operator who governs the VM host governs its guests. openssh
          # openFirewall (default true) opens 22 on the guest's tap-facing
          # firewall; PermitRootLogin stays the NixOS default (prohibit-password)
          # so the authorized key logs in but no password ever does.
          services.openssh = {
            enable = true;
            settings.PasswordAuthentication = false;
          };
          users.users.root.openssh.authorizedKeys.keys = horizon.node.adminSshPublicKeys;

          system.stateVersion = lib.trivial.release;
        };
      };
    }) indexed
  );

  # (b) ADDITIVE host-side tap networking — one .network per guest tap,
  # matching ONLY that tap device by name. Gives the host a /32 endpoint
  # SLICED from the declared (IPv4-only) guest_subnet and a single-host route
  # to the guest's node IP — /128 when the guest IP is IPv6, /32 when IPv4.
  # No existing interface, default route, or firewall rule is touched.
  #
  # The 05- filename prefix is load-bearing: systemd-networkd binds each link
  # to the FIRST-sorting matching .network. network/networkd.nix gives a plain
  # center (center && !router) a broad `10-main-eth` (matchConfig.Type =
  # "ether", DHCP = yes). A higher-numbered tap network (the original 70-)
  # sorted AFTER it, so on a plain-center VM host the broad ether DHCP client
  # claimed the guest tap by type before this by-name network applied — the
  # latent plain-center DHCP-claim bug (same issue flagged in Unit B). 05-
  # sorts BEFORE 10-main-eth, so the by-name tap network claims the tap first
  # on ANY host (plain center or router); a router host has no 10-main-eth, so
  # the prefix is simply inert there.
  tapNetworks = listToAttrs (
    map (entry: {
      name = "05-test-vm-${tapId entry.index}";
      value = {
        matchConfig.Name = tapId entry.index;
        # The IPv4 link-local endpoint sliced from guest_subnet, PLUS a
        # deterministic IPv6 link-local (fe80::1) the guest uses as its next
        # hop. fe80::1 is per-link, so the same value on every guest tap is
        # correct (each tap is a distinct point-to-point link). This lets the
        # host answer the guest's NDP and act as its IPv6 gateway/forwarder.
        address = [
          "${hostTapAddress entry.index}/32"
          "fe80::1/64"
        ];
        routes = lib.optionals (guestIp entry != null) [
          { Destination = "${guestIp entry}/${guestRoutePrefix (guestIp entry)}"; }
        ];
        # Stay strictly local to this tap — never advertise as the host's
        # online path, never claim a default route.
        linkConfig.RequiredForOnline = "no";
      };
    }) indexed
  );

  # (c) networking.hosts resolving each GUEST's criome domain to the GUEST's
  # own IP (the previous VmTesting module wrongly pointed the domain at the
  # host's IP).
  guestHostEntries = foldl' (
    acc: entry:
    let
      ip = guestIp entry;
    in
    if ip == null then acc else acc // { "${ip}" = [ (guestDomain entry) ]; }
  ) { } indexed;

  # The TestVm guests other nodes host: their addresses live on the host's
  # point-to-point taps, so this node reaches each through its VM host.
  guestsHostedElsewhere = filter (
    entry:
    (entry.behavesAs.testVm or false)
    && (entry.machine.host or null) != null
    && entry.machine.host != thisNode
  ) (attrValues exNodes);
  domainOfNode =
    name:
    let
      entry = findFirst (candidate: candidate.name == name) null allNodes;
    in
    if entry == null then null else entry.criomeDomainName;
  guestJumps = filter (jump: jump.through != null) (
    map (entry: {
      guest = entry.criomeDomainName;
      through = domainOfNode entry.machine.host;
    }) guestsHostedElsewhere
  );

  hasGuests = hostedTestVms != [ ];
  hasCoHostedGuests = coHostedTestVirtualMachines != [ ];
in
mkMerge [
  # Emit only when the host is cluster-authored as a VM host (declares a VmHost
  # service with KVM Available) AND actually hosts at least one TestVm guest.
  (mkIf (hasGuests && kvmAvailable) {
    microvm.vms = vmDeclarations;

    # Guest A reaches guest B by being FORWARDED through this host (the guests
    # are on point-to-point taps). A router host already enables this; set it
    # as a default so a plain (non-router) VM host also forwards between its
    # guest taps. The router's explicit `true` overrides this mkDefault.
    boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = lib.mkDefault true;

    systemd.network.networks = tapNetworks;
    # systemd.network must be on for the tap .network files to apply. The host
    # already runs networkd (center/router nodes set useNetworkd); make the
    # dependency explicit and additive — it only adds the tap networks above.
    networking.useNetworkd = true;
    systemd.network.enable = true;

    networking.hosts = guestHostEntries;
  })

  # Unit 3: emit the scoped image-exchange trust set. This is intentionally
  # additive (`extra-trusted-public-keys`), leaving the cluster-wide
  # `trusted-public-keys` pool owned by the Nix client module untouched. The
  # trust set is computed from all co-hosted TestVm guests (primary OR
  # additional host-set membership), excludes this host's own key, and never
  # admits keyed cluster nodes outside the declared host-set.
  # A TestVm guest of another host is reached by SSH through that host.
  (mkIf (guestJumps != [ ]) {
    programs.ssh.extraConfig = lib.concatMapStrings (jump: ''
      Host ${jump.guest}
        ProxyJump ${jump.through}
    '') guestJumps;
  })

  (mkIf (hasCoHostedGuests && kvmAvailable) {
    nix.settings.extra-trusted-public-keys = imageExchangePublicKeys;
  })
]
