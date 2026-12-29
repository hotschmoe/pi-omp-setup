# Pi and Oh My Pi setup

Install [Pi](https://github.com/earendil-works/pi) and [Oh My Pi](https://github.com/can1357/oh-my-pi) in their official, natively upgradeable layouts with the private `hotschmoe-dd` model (Muse Glimmer 1.5, 409,600 context, vision enabled) selected. No administrator account, sudo, compiler, or subscription login is needed.

Both tools self-update natively after installation:
- **Pi (`pi update`)**: installed using Pi's official `releases-v1` managed layout (`~/.pi/agent/install`) with pinned dependencies from `https://pi.dev/api/installer/releases`. If Node.js 22.19+ is not already present, the installer downloads a checksum-verified standalone Node.js 22 runtime (`~/.local/share/pi-node` on Unix, `%LOCALAPPDATA%\pi-node` on Windows) without modifying system packages.
- **Oh My Pi (`omp update`)**: installed via Oh My Pi's official signed binary installer (`https://omp.sh/install`), which verifies Stencil Labs' release signature and SHA-256 and supports delta-patch self-updates.
- **Both together (`pi-omp-update`)**: runs `pi update` and `omp update` in sequence (and migrates older v0.3.1 standalone binary installs automatically).

You need the **six randomly chosen words** supplied privately by the maintainer. Enter the complete setup passphrase at the hidden prompt, preserving its separators. It is never part of the installation command or public repository.

## Install

Linux or macOS, from an interactive terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/hotschmoe/pi-omp-setup/v0.4.1/install.sh | bash
```

Windows, from PowerShell 5.1 or newer:

```powershell
& ([scriptblock]::Create((Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/hotschmoe/pi-omp-setup/v0.4.1/install.ps1).Content))
```

Enter the private passphrase when asked. The installer then sends each program the prompt `Reply with the single word OK.` and waits for a non-empty answer. Open a new terminal and run `pi` or `omp`.

**Upgrading from v0.3.1 or earlier:** the installer removes the old standalone Pi binary (`~/.local/share/pi-omp-setup/pi`, `~/.local/bin/pi.cmd`, `~/.local/bin/pi`), any legacy private Node.js/npm tree, the `dcg` command, and the managed DCG/bang-guard extensions, then installs Pi in its upgradeable `releases-v1` managed layout and Oh My Pi via `omp.sh`. Your own extensions and session directories are never deleted. Model settings are rewritten: every previously configured custom provider is replaced by `hotschmoe-local` / `hotschmoe-dd`, and roles or allow-lists that named a removed model are pointed at `hotschmoe-dd`. Theme, compaction, and other non-model settings stay.

The Windows installer provides a checksum-verified, portable Git for Windows when it cannot find Git Bash. It adds Bash to your user PATH, because Pi's shell tool uses Bash. Unix requires `curl`, `tar`, `openssl` (for Oh My Pi's signature verification), and either `sha256sum` or `shasum`. Managed Pi lives under `~/.pi/agent/install` (launchers in `~/.pi/agent/bin`, symlinked to `~/.local/bin/pi` on Unix and added to user PATH on Windows); Oh My Pi and the helper live in `~/.local/bin`.

## Platforms and pinned versions

| System | CPU |
| --- | --- |
| Linux with glibc | x86_64, ARM64 |
| Windows | x86_64, ARM64 |
| macOS | Intel, Apple silicon |

Linux helper builds target Ubuntu 22.04's glibc baseline or newer. The CI workflow builds and tests the helper on all six native platforms; a successful helper build does not establish full interactive-client compatibility on every operating-system version.

| Component | Source / Version |
| --- | --- |
| Setup helper and encrypted bundle | `v0.4.1` |
| Pi | official managed `releases-v1` install (`https://pi.dev/api/installer/releases`, updates with `pi update`) |
| Oh My Pi | official signed binary (`https://omp.sh/install`, updates with `omp update`) |
| Standalone Node.js (only when Node 22.19+ is absent) | latest `v22.x` from `nodejs.org`, SHA-256 verified |
| Portable Git for Windows, when needed | `v2.55.0.windows.5` |

## Private configuration

The public release includes `config.enc.json`: authenticated ciphertext encrypted with AES-256-GCM, using an Argon2id key derived from the private passphrase and a random salt. The endpoint and API key are encrypted inside that file. The repository, helper binary, and download commands contain neither credential.

The Rust helper decrypts the bundle **locally** and writes the model into Pi (`~/.pi/agent/models.json` and `settings.json`) and Oh My Pi (`~/.omp/agent/models.yml`, or an existing `models.yaml` / `models.json`, and `config.yml`, or an existing `config.yaml` / `settings.json`).

`hotschmoe-dd` is configured for **Muse Glimmer 1.5** (`xe-serve`):
- **Context window:** **409,600 tokens**, **32,768 max output tokens**, and a **40,000-token compaction reserve**.
- **Vision / images enabled:** `input: ["text", "image"]` on both clients; Pi sets Glimmer's `inputLimits.images.resize` (`2000×2000`, 4.5 MiB, JPEG quality 80) and clears `images.blockImages` if previously set to `true`; Oh My Pi assigns both `modelRoles.default` and `modelRoles.vision` to `hotschmoe-local/hotschmoe-dd`.
- **Glimmer reasoning effort:** standard OpenAI `reasoning_effort` (`thinkingFormat: "openai"`, no `thinking_token_budget`, which `muse_glimmer` rejects). Pi exposes `off`, `low`, `medium`, `high`, and `xhigh` via `thinkingLevelMap` (hiding unsupported `minimal`/`max`); Oh My Pi configures `thinking.mode: "effort"` with `efforts: [low, medium, high, xhigh]`, `reasoningDisableMode: "none-effort"`, `reasoningContentField: "reasoning_content"`, and `tokenizer: "llama4"`. Default thinking level is `medium`.
- **Model-card sampling:** `temperature: 1.0`, `top_p: 0.95`, `top_k: 64` (via `samplingParams` in Pi and `compat.extraBody` in Oh My Pi).

Custom providers other than `hotschmoe-local` are removed, including retired model ids. Non-model settings are kept. Changed files receive numbered backups. Repeating the same setup is idempotent. Invalid bundles or incorrect passphrases are rejected before client settings are changed. YAML comments in rewritten Oh My Pi files are not preserved.

The client files contain the decrypted credentials so Pi can connect normally. The helper restricts access using Unix file permissions or Windows ACLs; backups need the same protection. Do not publish these files or their backups. A public encrypted bundle allows offline passphrase guesses, so use six randomly selected EFF-list words, not a memorable sentence. Anyone with the passphrase can recover the API key. Share the passphrase privately and keep it out of shell history, screenshots, and Git. Changing the passphrase does not revoke old ciphertext or its API key; revoke or rotate the underlying key if access must be withdrawn.

## Options

Download the installer first when passing options:

```bash
curl -fsSLo install.sh https://raw.githubusercontent.com/hotschmoe/pi-omp-setup/v0.4.1/install.sh
bash install.sh --configure-only
```

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/hotschmoe/pi-omp-setup/v0.4.1/install.ps1 -OutFile install.ps1
& .\install.ps1 -ConfigureOnly
```

| Purpose | Bash | PowerShell |
| --- | --- | --- |
| Reconfigure existing clients | `--configure-only` | `-ConfigureOnly` |
| Update (or migrate) pi and omp | `--update` | `-Update` |
| Skip the live model probe | `--skip-probe` | `-SkipProbe` |
| Print platform install plan only | `--plan` | `-Plan` |
| Custom executable directory | `--bin-dir DIR` | `-BinDir DIR` |
| Custom installation data directory | `--data-dir DIR` | `-DataDir DIR` |
| Custom Pi agent directory | `--pi-dir DIR` | `-PiDir DIR` |
| Custom Oh My Pi agent directory | `--omp-dir DIR` | `-OmpDir DIR` |

Use absolute paths for directory overrides. A custom agent path selects where setup writes configuration; launch the client with the matching `PI_CODING_AGENT_DIR`. `--configure-only` downloads only the helper and encrypted bundle and leaves binaries untouched. `--update` runs `pi update` and `omp update` (or migrates a legacy standalone install) without asking for the passphrase. Passphrase entry requires an interactive terminal. `pi-omp-update` is the installed form of `--update`.

## Development and releases

```bash
cargo test --locked
cargo build --release --locked
bash tests/installers.sh
```

Run `tests/installers.ps1` in PowerShell to check Windows platform planning, Node.js version checks, checksum rejection, mocked downloads, managed launcher generation, and legacy cleanup. Tests use dummy configuration and temporary directories; they do not require deployment credentials.

The GitHub Actions workflow builds six helper artifacts using [GitHub-hosted runners](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) (macOS ARM64 is cross-compiled on `macos-15-intel`). It uploads build artifacts only. Release publication is a separate maintainer action.

For a release, collect the six `pi-omp-setup-{linux,windows,macos}-{x64,arm64}` executables, adding `.exe` on Windows. Include `config.enc.json`, and generate `SHA256SUMS` covering every release asset the installers download. Keep plaintext input and the private passphrase outside the checkout; use the helper's `seal --help` for local bundle creation. Never upload plaintext configuration or the passphrase as workflow artifacts or release files.

MIT licensed. Downloaded upstream programs retain their respective licenses.
