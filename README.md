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

`service.system` seeds the *defaults* of the `services.<name>.*` NixOS options;
override them in your system config. Keys: `enable, name, description, wantedBy,
after, user, group, dynamicUser, stateDirectory, environmentFile, arguments,
environment, workingDirectory, serviceConfig, path`. `service.home` stays a raw
`systemd.user.services.<name>` unit (home-manager has no `services.<name>`);
keys: `enable, name, description, wantedBy, after, stateDirectory,
environmentFile, arguments, environment, serviceConfig, module`.

The module registers `options.services.<name>.*` (typed, documented) and wires
them into `systemd.services.<name>` plus generated config files:

- `dynamicUser = true` sets `DynamicUser=` (ephemeral user, no `/etc/passwd`).
- `stateDirectory = true | "name"` sets `StateDirectory=`; with `dynamicUser`
  this lands at `/var/lib/private/<name>` (private, 0700), bind-mounted to
  `/var/lib/<name>` inside the unit. `null` (default) leaves it off.
- `environmentFile = [ "/path.env", … ]` sets `EnvironmentFile=` (space-joined;
  prefix a path with `-` to ignore a missing file).

### `config.schema.toml` — typed config entries

Drop a `config.schema.toml` in the project root (next to `Cargo.toml`). A table
with `type` is a **leaf** entry; a table without `type` is a **group** whose
sub-tables become nested options under `services.<name>.config.<group>.<key>`:

```toml
# [path.to.leaf] with `type` = leaf; a table without `type` = group.
# `[server.host]` implicitly creates `server`; no bare `[server]` needed.
[server.host]
type = "string"          # string | int | bool | enum | list
default = "127.0.0.1"
description = "Bind address."

[server.port]
type = "int"
default = 8080

[workers]
type = "int"
default = 4

[log-level]
type = "enum"
values = [ "debug", "info", "warn", "error" ]
default = "info"

[db.url]
type = "string"
default = "postgres://localhost/app"
secret = true            # -> /etc/<name>/secrets.env, passed via EnvironmentFile
```

The module generates two files and wires them into the unit:

- `/etc/<name>/config.toml` (mode 0644) — non-secret leaves as TOML, with
  `[group]` sections for nested groups.
- `/etc/<name>/secrets.env` (mode 0600) — `secret = true` leaves as
  `KEY=VALUE` (dotted path uppercased, `-`/`.`→`_`), added to `EnvironmentFile=`.

Override the seeded defaults in your system config:

```nix
services.rusty-example.config.server.host = "0.0.0.0";
services.rusty-example.config.server.port = 9000;
services.rusty-example.config.workers = 8;
services.rusty-example.config.db.url = "postgres://user:pw@db:5432/app";
```

## Example

`example/` is a small clap CLI wired up in `flake.nix` (`packages.default`,
`devShells.default`, `nixosConfigurations.example`).
