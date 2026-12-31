{ horizon, lib, ... }:
let
  codecs = builtins.attrNames (lib.filterAttrs (_: supported: supported) (
    horizon.node.videoDecoders or { }
  ));
in
{
  environment.etc."mpv/mpv.conf" = lib.mkIf (codecs != [ ]) {
    text = ''
      hwdec=auto-safe
      hwdec-codecs=${lib.concatStringsSep "," codecs}
    '';
  };
}
