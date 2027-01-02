{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;
  node = name: {
    inherit name;
    isGitServer = true;
    gitServerDomain = "git.example.test";
    criomeDomainName = "${name}.example.test";
    sshPublicKeyLine = "fixture";
  };
  system = lib.nixosSystem {
    inherit (pkgs.stdenv.hostPlatform) system;
    specialArgs.horizon = {
      node = node "first";
      exNodes.second = node "second";
      users = [
        {
          name = "owner";
          trust = "Max";
          publicKeys = [ { node = "first"; ssh = "fixture"; } ];
        }
      ];
    };
    modules = [ ../../modules/nixos/git-server.nix ];
  };
  inherit (system.config.services.gitolite) dataDir extraGitoliteRc;
  inherit (system.config.systemd.services.git-server-configure) restartTriggers;
  conf = builtins.head restartTriggers;
  localCode = lib.last restartTriggers;
  remote = pkgs.writeShellScript "private-git-transport" ''
    export SSH_CONNECTION="127.0.0.1 1 127.0.0.1 2" SSH_ORIGINAL_COMMAND="''${!#}"
    exec gitolite-shell owner
  '';
in
pkgs.runCommand "git-server-reads" {
  nativeBuildInputs = [ pkgs.git pkgs.gitolite pkgs.openssh pkgs.perl ];
} ''
  set -euo pipefail
  export HOME="$TMPDIR/server" GIT_CONFIG_NOSYSTEM=1 GIT_SSH=${remote} GIT_SSH_VARIANT=ssh
  mkdir -p "$HOME/.gitolite/logs" "$HOME/cluster/events" "$HOME/cluster/mirror-queue"
  cd "$HOME"
  echo primary >cluster/role
  # Keep the rendered configuration, but put every hook and peer event here.
  cp -rL ${localCode} local
  chmod -R u+w local
  sed -i "s|${dataDir}|$HOME|g" local/hooks/common/* local/commands/git-server-announce
  gitolite print-default-rc >.gitolite.rc
  cat >>.gitolite.rc <<'RC'
  ${extraGitoliteRc}
  1;
  RC
  sed -i "s|${localCode}|$HOME/local|g" .gitolite.rc
  gitolite setup -a owner
  cp ${conf} .gitolite/conf/gitolite.conf
  gitolite compile
  gitolite trigger POST_COMPILE
  gitolite setup --hooks-only

  missing() {
    if "$@" >out 2>err; then echo "unexpected success: $1 $2"; exit 1; fi
    grep -Fq ${lib.escapeShellArg system.config.criomos.gitServer.missingRepositoryMessage} err || { cat err; exit 1; }
    test ! -e repositories/owner/absent.git
    test ! -e cluster/mirror-queue/owner%absent
  }
  url=owner@fixture:owner/absent
  missing git ls-remote "$url"
  missing git ls-remote "$url.git"
  missing git clone --quiet "$url" copy
  missing git archive --remote="$url" HEAD

  git init -q -b main client
  missing git -C client fetch "$url"
  git -C client -c user.name=owner -c user.email=owner@example.test commit --allow-empty -qm first
  git -C client push -q "$url" main
  test -f cluster/mirror-queue/owner%absent
  test "$(git ls-remote --exit-code "$url" refs/heads/main | cut -f1)" = "$(git -C client rev-parse HEAD)"
  git init --bare --quiet repositories/owner/empty.git
  gitolite setup --hooks-only
  git ls-remote owner@fixture:owner/empty
  GL_USER=server-second local/commands/git-server-announce >answer
  grep -Fx 'repository owner/absent' answer
  if grep -Fx 'repository owner/empty' answer; then exit 1; fi
  test -d repositories/owner/empty.git
  touch "$out"
''
