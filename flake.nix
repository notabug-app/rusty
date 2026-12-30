{
  description = "rusty — build Rust packages with cached cargo dependencies, optional NixOS/home-manager services and opt-in shell completions";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    treefmt-nix.url = "github:numtide/treefmt-nix";
  };

  outputs =
    {
      self,
      nixpkgs,
      treefmt-nix,
      ...
    }@inputs:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # The public entry point: `rusty.setup-project { ... }`.
      setup-project =
        args:
        import ./lib/setup-project.nix {
          lib = nixpkgs.lib;
          defaultPkgs = args.pkgs or nixpkgs.legacyPackages.${args.system or builtins.currentSystem};
        } args;

      exampleArgs = {
        src = ./example;
        cargoLock = {
          lockFile = ./example/Cargo.lock;
        };
        service.system = {
          enable = true;
          wantedBy = [ "multi-user.target" ];
          arguments = [ "--serve" ];
          dynamicUser = true;
          stateDirectory = true;
        };
        service.home.enable = true;
        autocompletion = {
          bash.enabled = true;
          zsh.enabled = true;
          fish.enabled = true;
        };
      };

      exampleFor = pkgs: setup-project (exampleArgs // { inherit pkgs; });
      example = exampleFor nixpkgs.legacyPackages.x86_64-linux;

      mkTreefmt =
        pkgs:
        treefmt-nix.lib.mkWrapper pkgs {
          projectRootFile = "flake.nix";
          programs.nixfmt.enable = true;
        };
    in
    {
      # Public library surface. `setup-project` lives under `lib` only, so Nix
      # doesn't warn about an unknown top-level flake output.
      lib = {
        inherit setup-project;
        cargo-meta = import ./lib/cargo-meta.nix { lib = nixpkgs.lib; };
      };

      packages = forAllSystems (pkgs: {
        default = (exampleFor pkgs).package;
      });
      devShells = forAllSystems (pkgs: {
        default = (exampleFor pkgs).devShell;
      });
      formatter = forAllSystems mkTreefmt;
      checks = forAllSystems (pkgs: {
        format-check = mkTreefmt pkgs;
      });

      # Evaluates the NixOS service wiring end to end. `homeModule` targets
      # home-manager's `systemd.user.services` shape, so it is not imported here.
      nixosConfigurations.example = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          example.nixosModule
          {
            # Override the schema-seeded defaults (nested groups + flat leaves).
            services.rusty-example.config.server.host = "0.0.0.0";
            services.rusty-example.config.server.port = 9000;
            services.rusty-example.config.workers = 8;
            services.rusty-example.config.log-level = "debug";
            # db.url is `secret = true` -> lands in /etc/rusty-example/secrets.env.
            services.rusty-example.config.db.url = "postgres://user:pw@db:5432/app";

            fileSystems."/" = {
              device = "/dev/vda1";
              fsType = "ext4";
            };
            fileSystems."/boot" = {
              device = "/dev/vda1";
              fsType = "ext4";
            };
            boot.loader.grub.device = "/dev/vda";
            system.stateVersion = "24.05";
          }
        ];
      };
    };
}
