use std::io;
use std::time::Duration;

use clap::{CommandFactory, Parser};
use clap_complete::aot::{generate, Shell};

#[derive(Parser)]
#[command(version, about = "Example CLI packaged by the rusty flake")]
struct Cli {
    /// Run the example service loop
    #[arg(long)]
    serve: bool,
    /// Generate a shell completion script (bash, zsh, fish)
    #[arg(long, value_name = "SHELL")]
    completions: Option<String>,
}

fn main() {
    let cli = Cli::parse();

    if let Some(shell) = cli.completions.as_deref() {
        let shell = match shell {
            "bash" => Shell::Bash,
            "zsh" => Shell::Zsh,
            "fish" => Shell::Fish,
            other => {
                eprintln!("unsupported shell: {other}");
                std::process::exit(1);
            }
        };
        let mut cmd = Cli::command();
        generate(shell, &mut cmd, "rusty-example", &mut io::stdout());
        return;
    }

    if cli.serve {
        loop {
            println!("rusty-example: serving");
            std::thread::sleep(Duration::from_secs(5));
        }
    } else {
        println!("hello from rusty-example");
    }
}

// touched
