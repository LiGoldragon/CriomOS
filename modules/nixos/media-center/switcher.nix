{ pkgs }:

pkgs.switch-to-configuration-ng.overrideAttrs (previous: {
  patches = (previous.patches or [ ]) ++ [ ./switch-user-managers.patch ];
})
