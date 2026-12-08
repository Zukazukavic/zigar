//! `larp`: the command-line front end.
//!
//! Every command reads the user's own files and writes only to stdout or to
//! the user's cache directory (outside the repository).

mod agility;
mod census;
mod copyback;
mod heap_events;
mod hooks;
mod host_name;
mod inspect;
mod mips;
mod mods;
mod pieces;
mod precompile;
mod run;
mod shader;
mod subrender;
mod translate;

use std::path::PathBuf;

use anyhow::Result;
use clap::{Parser, Subcommand, ValueEnum};

#[derive(Parser)]
#[command(
    name = "larp",
    version,
    about = "Run an Xbox Series title natively on Windows"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Summarise one PE image: headers, sections, imports, TLS, build id.
    Inspect {
        file: PathBuf,
        /// List every imported function.
        #[arg(long)]
        imports: bool,
        /// List every exported function.
        #[arg(long)]
        exports: bool,
    },
    /// Aggregate the imports of every PE image under the given paths and
    /// show which ones our runtime covers. Defaults to the game directory
    /// (`LARP_GAME_DIR`).
    Census {
        paths: Vec<PathBuf>,
        /// Do not count host pass-through as covered.
        #[arg(long)]
        strict: bool,
        /// List every missing `dll!function`, most used first.
        #[arg(long)]
        missing: bool,
    },
    /// List the `dll!export` pairs an import library describes.
    LibExports {
        lib: PathBuf,
        /// List every export, not just per-DLL counts.
        #[arg(long)]
        list: bool,
    },
    /// Find shader containers in files or directories (also inside engine
    /// archives, if uncompressed) and report their layout.
    ShaderInfo {
        paths: Vec<PathBuf>,
        /// Print one line per container found.
        #[arg(long)]
        verbose: bool,
        /// Also list the decoded native instructions (implies --verbose).
        #[arg(long)]
        disasm: bool,
    },
    /// Run every shader found (containers, SGD5 files) through the
    /// translator and report what it cannot handle yet.
    Translate {
        paths: Vec<PathBuf>,
        /// Check emitted DXIL with dxil.dll's validator (`LARP_DXIL`,
        /// else the newest Windows SDK's).
        #[arg(long)]
        validate: bool,
        /// Also create a host D3D12 pipeline for each emitted shader.
        #[arg(long)]
        pipelines: bool,
        /// Print one line per program and outcome.
        #[arg(long)]
        list: bool,
        /// Worker threads (default: every logical core).
        #[arg(long)]
        jobs: Option<usize>,
        /// Translate as the layer's retry after a host refusal does
        /// (`larp_shader::emit::translate_conservative`; with
        /// `LARP_HOST_MIN_WAVE` and `LARP_HOST_MAX_WAVE` for the host's waves).
        #[arg(long)]
        conservative: bool,
    },
    /// Prepare, map and bind a title executable; with --execute, run it.
    Run {
        exe: PathBuf,
        /// What unimplemented imports do when called.
        #[arg(long, value_enum, default_value_t = Unimplemented::Trap)]
        unimplemented: Unimplemented,
        /// Disable host pass-through (everything must be implemented by us).
        #[arg(long)]
        strict: bool,
        /// Actually start the title. Without it, stop after binding.
        #[arg(long)]
        execute: bool,
        /// The console model the title sees (device type, memory).
        #[arg(long, value_enum, default_value_t = Console::SeriesX)]
        console: Console,
        /// The title's budget for streamed memory (texture levels and
        /// geometry) in MB, in place of the one it sets for the console it
        /// sees: for a card with less memory than that console. Lower
        /// only; the title drops levels to fit.
        #[arg(long, value_name = "MB")]
        stream_budget: Option<u64>,
        /// The budget of the card's memory the layer goes by, in MB, in
        /// place of the system's where it is lower: for a card other
        /// programs share, or to run as a smaller card.
        #[arg(long, value_name = "MB")]
        card_budget: Option<u64>,
        /// Arguments for the title, after `--` (it reads the whole command
        /// line; a title that relaunches itself passes some).
        #[arg(last = true)]
        title_args: Vec<String>,
    },
    /// Show the paths the environment gives (`LARP_GAME_DIR`,
    /// `LARP_CACHE_DIR`, `LARP_DATA_DIR`) and check them.
    Config,
    /// Put NVIDIA's shader heap setting into this program's driver profile
    /// (`larp-gpu` `nvprofile.rs`). Exit code 0 set, 1 failed, 2 needs
    /// administrator rights, 3 nothing to do here.
    Nvprofile,
    /// Make the game's pipelines before play, outside the game: translate
    /// the shaders in the given files (the game's shaders.rpf, its exe and
    /// DLLs) and create every pipeline earlier runs listed, on every
    /// processor, into the caches the game loads (`LARP_CACHE_DIR`). Run it
    /// with the game's `LARP_*` switches; resumable.
    Precompile {
        /// Files or folders to translate the shaders of (none: only the listed pipelines).
        paths: Vec<PathBuf>,
        /// Only the pipelines runs drew with, and the compute pipelines.
        #[arg(long)]
        used_only: bool,
        /// Return at once when nothing changed since the last precompile.
        #[arg(long)]
        if_needed: bool,
        /// Threads (default: every logical processor).
        #[arg(long)]
        jobs: Option<usize>,
    },
}

#[derive(Clone, Copy, ValueEnum)]
enum Unimplemented {
    Trap,
    Zero,
}

#[derive(Clone, Copy, ValueEnum)]
enum Console {
    SeriesX,
    SeriesS,
}

#[cfg(not(feature = "zig-texture"))]
fn main() -> Result<()> {
    init();
    let cli = Cli::parse();
    prepare_command(&cli.command);
    execute_command(cli.command)
}

fn init() {
    agility::choose();
    larp_core::logging::init();
    larp_tracy::thread_name("larp-main");
    larp_tracy::wait_for_profiler();
}

fn prepare_translation() {
    // Apply the same host view limit as the title's retry path.
    if let Some(n) = std::env::var("LARP_VIEW_LIMIT").ok().and_then(|v| v.parse().ok()) {
        larp_hle::translate_as_host(n);
    }
}

fn prepare_run() {
    // A proxy DLL may inspect the process name as soon as it loads.
    let host = host_name::apply();
    mods::load_all(host);
}

#[cfg(not(feature = "zig-texture"))]
fn prepare_command(command: &Command) {
    match command {
        Command::Translate { .. } => prepare_translation(),
        Command::Run { execute: true, .. } => prepare_run(),
        _ => {}
    }
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct MainCallbacks {
    init: extern "C" fn(*mut MainContext),
    parse: extern "C" fn(*mut MainContext) -> u32,
    translate_setup: extern "C" fn(*mut MainContext),
    run_setup: extern "C" fn(*mut MainContext),
    execute: extern "C" fn(*mut MainContext),
}

#[cfg(feature = "zig-texture")]
struct MainContext {
    command: Option<Command>,
    result: Option<Result<()>>,
}

#[cfg(feature = "zig-texture")]
unsafe extern "C" {
    fn larp_zig_main(context: *mut MainContext, callbacks: *const MainCallbacks);
}

#[cfg(feature = "zig-texture")]
fn main_flags(command: &Command) -> u32 {
    match command {
        Command::Translate { .. } => 1,
        Command::Run { execute: true, .. } => 2,
        _ => 0,
    }
}

#[cfg(all(test, feature = "zig-texture"))]
#[test]
fn zig_main_command_setup_flags() {
    for (args, flags) in [
        (vec!["larp", "config"], 0),
        (vec!["larp", "translate"], 1),
        (vec!["larp", "run", "game.exe"], 0),
        (vec!["larp", "run", "game.exe", "--execute"], 2),
        (vec!["larp", "precompile"], 0),
    ] {
        let cli = Cli::try_parse_from(args).expect("valid command");
        assert_eq!(main_flags(&cli.command), flags);
    }
}

#[cfg(feature = "zig-texture")]
fn main() -> Result<()> {
    extern "C" fn initialize(_: *mut MainContext) { init(); }
    extern "C" fn parse(context: *mut MainContext) -> u32 {
        let command = Cli::parse().command;
        let flags = main_flags(&command);
        // SAFETY: Zig invokes callbacks synchronously with our live context.
        unsafe { (*context).command = Some(command); }
        flags
    }
    extern "C" fn translate(_: *mut MainContext) { prepare_translation(); }
    extern "C" fn run(_: *mut MainContext) { prepare_run(); }
    extern "C" fn execute(context: *mut MainContext) {
        // SAFETY: the context remains live for this synchronous call; parse
        // stores a command before Zig invokes execute.
        let context = unsafe { &mut *context };
        context.result = Some(execute_command(context.command.take().expect("command parsed")));
    }
    let callbacks = MainCallbacks { init: initialize, parse, translate_setup: translate, run_setup: run, execute };
    let mut context = MainContext { command: None, result: None };
    // SAFETY: Zig only calls these functions synchronously and retains no pointers.
    unsafe { larp_zig_main(&mut context, &callbacks); }
    context.result.expect("command executed")
}

fn execute_command(command: Command) -> Result<()> {
    match command {
        Command::Inspect {
            file,
            imports,
            exports,
        } => inspect::run(&file, imports, exports),
        Command::Census {
            paths,
            strict,
            missing,
        } => census::run(paths, strict, missing),
        Command::LibExports { lib, list } => inspect::lib_exports(&lib, list),
        Command::ShaderInfo {
            paths,
            verbose,
            disasm,
        } => shader::run(paths, verbose || disasm, disasm),
        Command::Translate {
            paths,
            validate,
            pipelines,
            list,
            jobs,
            conservative,
        } => translate::run(paths, validate, pipelines, list, jobs, conservative),
        Command::Run {
            exe,
            unimplemented,
            strict,
            execute,
            console,
            stream_budget,
            card_budget,
            title_args,
        } => run::run(&exe, unimplemented, strict, execute, console, stream_budget, card_budget, &title_args),
        Command::Config => show_config(),
        Command::Nvprofile => std::process::exit(larp_hle::nvprofile::command()),
        Command::Precompile { paths, used_only, if_needed, jobs } => precompile::run(paths, used_only, if_needed, jobs),
    }
}

fn show_config() -> Result<()> {
    let cfg = larp_core::Config::load()?;
    let game = match &cfg.game_dir {
        Some(p) if p.exists() => format!("{}", p.display()),
        Some(p) => format!("{}  (does not exist)", p.display()),
        None => "(not set)".to_owned(),
    };
    println!("game_dir    : {game}");
    println!("cache_dir   : {}", cfg.cache_dir.display());
    println!("data_dir    : {}", cfg.data_dir.display());
    for p in cfg.game_dir.iter().chain([&cfg.cache_dir, &cfg.data_dir]) {
        if let Err(e) = larp_core::ensure_outside_repo(p) {
            println!("POLICY VIOLATION: {e}");
        }
    }
    Ok(())
}

/// Paths given on the command line, or the game directory (`LARP_GAME_DIR`).
pub(crate) fn default_paths(paths: Vec<PathBuf>) -> Result<Vec<PathBuf>> {
    if !paths.is_empty() {
        return Ok(paths);
    }
    let game = larp_core::Config::load()?.game_dir;
    anyhow::ensure!(game.is_some(), "no paths given and LARP_GAME_DIR is not set");
    Ok(game.into_iter().collect())
}
