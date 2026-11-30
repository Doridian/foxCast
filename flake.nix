{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        gst = pkgs.gst_all_1;
        # Loaded at runtime by the capture/encode pipelines (pipewiresrc comes from pipewire)
        gstPlugins = [
          gst.gst-plugins-base
          gst.gst-plugins-good
          gst.gst-plugins-bad
          gst.gst-plugins-ugly
          gst.gst-libav
          pkgs.pipewire
        ];
        package = pkgs.buildGoModule {
          pname = "foxcast";
          version = "0.1.0";
          src = ./.;
          vendorHash = builtins.readFile ./vendor-hash.txt;

          subPackages = [
            "cmd/foxCast"
            "cmd/foxCast-test-receiver"
          ];
          tags = [ "fdk_aac" ];
          ldflags = [
            "-s"
            "-w"
          ];

          nativeBuildInputs = [
            pkgs.pkg-config
            pkgs.qt6.wrapQtAppsHook
          ];
          buildInputs = [
            gst.gstreamer
            pkgs.fdk_aac
            pkgs.qt6.qtbase
            pkgs.qt6.qtwayland
            pkgs.kdePackages.layer-shell-qt
          ]
          ++ gstPlugins;
          # The Qt hook fails without qtbase, which the vendoring derivation doesn't get
          overrideModAttrs = old: {
            nativeBuildInputs = pkgs.lib.remove pkgs.qt6.wrapQtAppsHook old.nativeBuildInputs;
          };

          # The end-to-end tests listen on sockets and run GStreamer pipelines
          doCheck = false;

          preFixup = ''
            qtWrapperArgs+=(--prefix GST_PLUGIN_SYSTEM_PATH_1_0 : "$GST_PLUGIN_SYSTEM_PATH_1_0")
          '';

          postInstall = ''
            install -Dm644 contrib/foxcast.desktop $out/share/applications/foxcast.desktop
          '';

          meta = {
            description = "AirPlay sender: screen mirroring and video playback to Apple TVs and AirPlay speakers";
            homepage = "https://git.foxden.network/FoxDen/foxCast";
            license = pkgs.lib.licenses.lgpl3Plus;
            mainProgram = "foxCast";
            platforms = pkgs.lib.platforms.linux;
          };
        };
      in
      {
        packages = {
          default = package;
          foxcast = package;
        };
      }
    );
}
