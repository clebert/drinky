# Drinky

Drinky is a terminal coding agent in one Zig program, with no dependencies. The website
[drinky.dev](https://drinky.dev) shows an example session.

## Why Drinky

A coding agent reads your code, runs commands, and holds your credentials. Drinky is one program
that you can read, build from source, and change.

- **No dependencies.** `build.zig.zon` names no package. The build downloads no third-party code and
  makes one binary.
- **A visible prompt.** The [fixed core](lib/application/system_prompt.zig) of the system prompt is
  short. `/system` shows the system prompt with your instructions.
- **Eleven tools.** The model gets `read`, `write`, `edit`, `find`, `grep`, `bash`,
  `describe_drinky`, `context_usage`, `subagent`, `readonly_subagent`, and `isolated_subagent`.
  Drinky has no plugin system and calls no MCP server.
- **Fork it and own it.** The repository holds the instructions, the skills, and the check script
  that a coding agent needs. Let your agent change what you do not like.
- **No history, no telemetry.** Old conversations are a privacy risk, so Drinky keeps none by
  default. A quit ends the conversation. The [resume](#rex), which is off by default, keeps the open
  conversation in a file.
- **No vendor lock-in.** Sign in with a Claude, ChatGPT, or Grok plan, or pay per token at seven
  providers.

## Build and run

Drinky requires the latest [Zig 0.18.0 nightly](https://ziglang.org/download/) and macOS or Linux.
With [mise](https://mise.jdx.dev/), run `mise install` in the repository, and run `mise upgrade zig`
for a newer nightly. Drinky has no prebuilt binary. Read
[Sandbox and security](#sandbox-and-security) before the first run, because Drinky asks for no
approval before a tool call.

```sh
git clone https://github.com/clebert/drinky
cd drinky
zig build -Doptimize=safe
./zig-out/bin/drinky
```

Type `/login` to sign in and `/model` to select a model. To use Drinky in another project, copy
`zig-out/bin/drinky` to a directory on your `PATH`. A terminal with the Kitty keyboard protocol and
grapheme cluster processing gives the best experience.

## Accounts

| Provider          | Plan    | Pay per token    |
| ----------------- | ------- | ---------------- |
| Anthropic         | Claude  | Login or API key |
| OpenAI            | ChatGPT | API key          |
| xAI               | Grok    | API key          |
| OpenRouter        |         | API key          |
| DeepSeek          |         | API key          |
| Thinking Machines |         | API key          |
| Mistral AI        |         | API key          |

`/model` fetches the model list from the provider, so a new model needs no Drinky update.

The `server` account reaches the servers that you run, such as llama.cpp or oMLX, on any host. Name
each server in the `servers` map of `~/.drinky/config.json`, and give its entry a `base_url`, such
as `{ "servers": { "llama": { "base_url": "http://127.0.0.1:8080/v1" } } }`. Each server needs the
OpenAI Responses API and its own key. A server without authentication takes any text as its key. A
model of a server reads `server/<server>/<model>`.

Drinky is not affiliated with the providers. You use each account at your own risk. Make sure that
the terms of your provider allow this use.

## Use

Type `/` to list the commands. Ask Drinky about its commands, key bindings, or config. The agent
reads a built-in reference and can change the config file for you.

| Command               | Effect                                                         |
| --------------------- | -------------------------------------------------------------- |
| `/login`, `/logout`   | Sign in, switch the account, or remove its credentials.        |
| `/model`, `/effort`   | Select the model and the reasoning effort.                     |
| `/skill`              | [Pick a skill](docs/skills.md) or use `/skill:name` directly.  |
| `/rewind`             | Return to an earlier prompt. Tool changes stay.                |
| `/verbose`            | Show or hide each tool call and the thinking text.             |
| `/raw`                | Show the source text, so a copy keeps its line breaks.         |
| `/system`, `/sources` | Show the system prompt, the instruction files, and the skills. |
| `/new`                | Clear the conversation.                                        |

- **Terminal.** Drinky writes the conversation into the normal scrollback of the terminal. Search,
  selection, and copy work as in the shell. The layout adapts to a phone screen.
- **Instructions and skills.** Drinky reads each `AGENTS.md` file from the Git root down to the
  working directory. It finds skills in `~/.agents/skills/` and in each `.agents/skills/` directory
  on that path.
- **Required skills.** The `required_skills` config key pairs a path pattern with a skill. The
  `write` and `edit` tools refuse a matching file until the conversation holds the skill.
- **Subagents.** A subagent can use a model of any signed-in account. The `subagent` tool runs alone
  and can change files and run commands. The `readonly_subagent` tool can search and read local
  files. The `isolated_subagent` tool runs the model without tools. Read-only and isolated subagents
  share a limit of four parallel calls.
- **Headless mode.** The `drinky run` command answers one prompt from stdin. Add `--readonly` to
  limit the model to the tools of a read-only subagent. Use `--isolated` instead to run without
  tools. In isolated mode, Drinky supplies the date and the configured user instructions. It adds no
  project instructions, skills, or paths.

The optional `~/.drinky/config.json` file sets instruction files, required skills, limits, and
interface settings. [`.agents/SYSTEM.md`](.agents/SYSTEM.md) is an example of an instruction file.

## Rex

[Rex](https://www.superlogical.com/) is a terminal with a built-in multiplexer. Drinky supports the
Rex functions below.

- **Status.** Rex shows when Drinky works, waits for you, or has a result. Drinky reports its state
  through the [Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status)
  (OSC 7501). [Herdr](https://herdr.dev) reports work and sign-in waits like Rex. Herdr shows a
  retry offer as blocked. It shows other finished turns as idle.
- **Resume.** After a reboot, Rex can start Drinky again, and the conversation continues. Drinky
  uses the [Program Resume Protocol](https://www.superlogical.com/rex/docs/build/program-resume)
  (OSC 7577). Resume is off by default. To turn it on, set the `session.resume` config key to
  `true`. Then add a [trust rule](https://www.superlogical.com/rex/docs/customize/resume-rules) for
  the absolute path of Drinky to the Rex config.
- **Tabs.** `rex skill setup` installs a Rex skill that Drinky finds. The agent can then open a dev
  server or a preview in a separate Rex tab. The dev server continues after the turn.
- **Remote access.** A Rex app on another device, such as a phone, shows the same tab.

With resume on, a conversation in Rex lives as long as its tab. Drinky keeps the open conversation
in an owner-only file in `~/.drinky/sessions/`. By default, a quit deletes the file. A signal or the
loss of the terminal keeps the file. A new interactive session or a standalone run deletes unused
session files older than 7 days at startup. The `session.retention_days` config key sets that number
of days.

For a saved session, `/session` copies `drinky --resume <file>` to the clipboard in terminals that
support OSC 52. If Drinky cannot resume, it starts a new session without creating or replacing the
requested file.

## Sandbox and security

On macOS, a sandbox lets the tools write only to the project, the temporary and cache directories,
and the account and config files of Drinky. A subagent and its commands can also write the session
files of that subagent. Reads and the network stay open. Linux has no sandbox.

A build tool that writes to another directory, such as Cargo to `~/.cargo`, fails with
`Operation not permitted`. Add each such directory to `~/.drinky/sandbox.json`, and then clear the
conversation with `/new`. The tools cannot change this file.

```json
{ "writable_directories": ["~/.cargo", "~/go", "~/Library/Caches/go-build"] }
```

The sandbox guards against mistakes of the agent, not against a hostile agent. Run Drinky in a
container or a virtual machine for an untrusted repository.

## License

Drinky is available under the [MIT License](LICENSE).
