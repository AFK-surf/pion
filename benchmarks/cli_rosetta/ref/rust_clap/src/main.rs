use clap::Parser;
#[derive(Parser)]
#[command(version)]
struct Cli { #[arg(long, default_value = "world")] name: String }
fn main() { let c = Cli::parse(); println!("hello {}", c.name); }
