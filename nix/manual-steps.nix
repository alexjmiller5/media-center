# Human steps nix cannot perform. Published to the host's `manual.steps` option
# when the consuming configuration declares one (a manual renderer); no-op otherwise.
{ config, lib, options, ... }:
{
  config = lib.optionalAttrs (options ? manual.steps) {
    manual.steps = lib.mkIf config.programs.media-center.enable {
      media-center-enroll = {
        title = "Enroll Media Center";
        owner = "media-center";
        desktop = true;
        body = ''
          Open MediaCenter.app, enter the Soma HTTPS address, approve in the
          browser page it opens and verify the device code. The app keeps its own
          device credential in the Data Protection Keychain; a replacement Mac
          enrolls again.
        '';
        redo = "After replacing the Mac or revoking the device in Soma.";
      };
    };
  };
}
