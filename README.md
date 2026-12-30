# rusty

A nix flake library that builds Rust projects with:

- **Cached cargo dependencies.** Dependencies are compiled once from a stub
  crate (same `Cargo.toml`/`Cargo.lock`, empty `lib.rs`). The source build
  reuses that `target/`, so editing code or bumping the project version only
  recompiles the project itself — dependencies rebuild only when the lockfile
  or the rustc/cargo toolchain actually change.
- **Cargo.toml metadata.** `pname`, `version`, `description`, `homepage`,
  `repository`, `documentation`, `license` (SPDX → `lib.licenses`) and
  `mainProgram` (from `[[bin]]`) are parsed automatically; override via
  `pname`/`version`/`meta`.
- **Opt-in NixOS and home-manager services**, fully configurable, plus a
  `module` escape hatch for arbitrary extra module attrs.
- **Opt-in shell completions** (bash/zsh/fish). By default the packager runs
  `<bin> --completions <shell>` (clap v4) falling back to `<bin> completions
  <shell>`; provide a custom `command` for anything else.

## Usage

```nix
# flake.nix
{
  inputs.rusty.url = "github:you/rusty";
  outputs = { self, rusty, nixpkgs, ... }: {
    # …
  };
}
```

```nix
# inside outputs (or a host config)
let
  project = rusty.lib.setup-project {
    src = ./.;                       # dir containing Cargo.toml + Cargo.lock
    cargoLock = { lockFile = ./Cargo.lock; };   # or cargoHash = "sha256-…";

    service.system = {
      enable = true;
      wantedBy = [ "multi-user.target" ];
      arguments = [ "--serve" ];
      environment = { RUST_LOG = "info"; };
      user = "rusty";
    };
    service.home.enable = true;

    autocompletion = {
      bash.enabled = true;
      zsh.enabled = true;
      fish.enabled = true;
    };
  };
in {
  packages.default = project.package;
  devShells.default = project.devShell;
  nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
    modules = [ project.nixosModule ];
  };

  # home-manager config (user unit), separately:
  #   modules = [ project.homeModule ];
}
```

For home-manager, import `project.homeModule`.

## Options

| option | default | meaning |
|---|---|---|
| `src` | — | cargo project root |
| `cargoHash` / `cargoLock` | — | dependency pinning (one required) |
| `cargoBuildFeatures` | `[]` | `--features` passed to both builds |
| `cargoBuildType` | `"release"` | cargo profile |
| `pname` / `version` / `meta` | from Cargo.toml | metadata overrides |
| `autocompletion.<shell>.enabled` | `false` | install completions for a shell |
| `autocompletion.<shell>.command` | `null` | custom completion command |
| `service.system.*` | disabled | NixOS systemd unit |
| `service.home.*` | disabled | home-manager user unit |
| `devShell.enable` | `true` | provide a dev shell |

`service.system` keys: `enable, name, description, wantedBy, after, user,
group, dynamicUser, stateDirectory, environmentFile, arguments, environment,
workingDirectory, serviceConfig, path, module`.
`service.home` keys: `enable, name, description, wantedBy, after, stateDirectory,
environmentFile, arguments, environment, serviceConfig, module`.

- `dynamicUser = true` sets systemd `DynamicUser=` (ephemeral user, no
  `/etc/passwd` entry).
- `stateDirectory = true | "name"` sets `StateDirectory=`; with `dynamicUser`
  this lands at `/var/lib/private/<name>` (private, 0700), bind-mounted to
  `/var/lib/<name>` inside the unit. `null` (default) leaves it off.
- `environmentFile = [ "/path.env", … ]` sets `EnvironmentFile=` (space-joined;
  prefix a path with `-` to ignore a missing file).

## Example

`example/` is a small clap CLI wired up in `flake.nix` (`packages.default`,
`devShells.default`, `nixosConfigurations.example`).
