# Drinky

A dependency-free terminal coding agent.

<img src="www/drinky.svg" alt="Drinky" width="400">

Drinky can read, search, and change files or run commands in the working directory. On macOS, a
sandbox limits these changes to the project and a few temporary and cache directories. The
conversation stays in the terminal scrollback. Drinky keeps no history of old conversations. `/gist`
writes a compressed summary of the current task. After a review, the user can carry it into a new
conversation at once or save it. `/gists` carries a saved gist into a new conversation. A gist
leaves out tool calls and reasoning, so it usually works even after a context overflow.

Drinky supports Anthropic, OpenAI, xAI, OpenRouter, DeepSeek, Thinking Machines (Tinker), and Gemini
Enterprise Agent Platform (Vertex AI). It learns models from the providers and uses public metadata
for prices and model capabilities. Tinker prices come from the price lists that Thinking Machines
publishes.

Drinky is a single Zig program. Instruction files and skills define how the agent works. The model
can read the command, config, and key reference through the `describe_drinky` tool.

## Build and run

Drinky requires Zig 0.17.1, a POSIX system, and the `HOME` variable. A terminal with the Kitty
keyboard protocol and grapheme cluster processing gives the best experience.

```sh
zig build -Doptimize=safe
./zig-out/bin/drinky
```

Type `/` to list the commands. Ask Drinky about its commands, key bindings, or config.

## Accounts

| Account                    | Credential                                                   |
| -------------------------- | ------------------------------------------------------------ |
| `anthropic-plan`           | Claude Pro or Max login                                      |
| `anthropic-api`            | Anthropic Console login, which mints and stores an API key   |
| `anthropic-api-key`        | Anthropic API key                                            |
| `openai-plan`              | ChatGPT login                                                |
| `openai-api-key`           | OpenAI API key                                               |
| `xai-plan`                 | SuperGrok or X Premium login with a device code              |
| `xai-api-key`              | xAI API key                                                  |
| `openrouter-api`           | OpenRouter login, which mints and stores an API key          |
| `openrouter-api-key`       | OpenRouter API key                                           |
| `deepseek-api-key`         | DeepSeek API key                                             |
| `google-cloud-key`         | `GOOGLE_APPLICATION_CREDENTIALS` and `GOOGLE_CLOUD_LOCATION` |
| `thinkingmachines-api-key` | Thinking Machines Tinker API key                             |

Use `/login` to sign in or switch accounts. An API key account takes its key in the editor. Drinky
saves the key after a check with the provider. Use `/model` to select a model.

Drinky is not affiliated with the providers.

## Instructions and skills

Drinky reads each `AGENTS.md` file from the Git root down to the working directory. It finds skills
in `~/.agents/skills/` and in each `.agents/skills/` directory on that path, and loads a skill on
demand.

The `user_instructions` config key loads instruction files into every system prompt.
[`.agents/SYSTEM.md`](.agents/SYSTEM.md) holds the working style of the author. Use it as an
orientation for your own file, and adopt only the rules that fit your work.

The `required_skills` config key pairs a path pattern with a skill. Drinky sends the skill to the
model when a tool first touches a matching file. It refuses a write or an edit of that file until
the conversation holds the skill.

## Headless mode

Use `drinky run` to answer a prompt without a terminal. A run reads the prompt from stdin and writes
the final reply to stdout. It uses the instructions and tools of a terminal session, except the
subagent tool. The command `drinky models` lists the values of the `--model` flag.

```sh
./zig-out/bin/drinky run --model openai-plan/gpt-5.5 --effort high <<'EOF'
Review the uncommitted changes.
EOF
```

The model can start a run as a subagent through the subagent tool, for example to review its work.
The work row shows the phase of the subagent, and the session total includes its costs.

## MCP

A local MCP client can control running Drinky instances. For example, a ChatGPT voice chat can
delegate project work to Drinky through the Codex runtime of the ChatGPT desktop app.

Type `/mcp` in an instance to turn MCP access to that instance on or off. Access starts off unless
the config file turns it on. The client starts `drinky mcp` as its stdio server. The server speaks
MCP `2026-07-28` and finds each instance with MCP access, so one server entry covers all instances.

The client can read the state, send messages, load skills, cancel work, clear the conversation,
fetch a model list, and select the model and the effort. It cannot rewind the conversation, use
gists, or sign in.

## Config file

The optional `~/.drinky/config.json` file controls instructions, required skills, request and
command limits, the default effort, and interface settings. The `describe_drinky` reference
documents each key, so Drinky can explain the file.

## Rex and Herdr

Drinky reports its state through the
[Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status) (OSC 7501) and
to [Herdr](https://herdr.dev). A terminal such as [Rex](https://www.superlogical.com/) can then show
when Drinky works, waits for the user, or has a result.

Drinky also supports the
[Program Resume Protocol](https://www.superlogical.com/rex/docs/build/program-resume) (OSC 7577). A
terminal that supports it can start Drinky again after a restart. Drinky then continues the session.
Drinky keeps the session file in `~/.drinky/sessions/` while the session holds work. A quit deletes
the file. Each start without `--resume` deletes the session files that are older than 30 days. Rex
resumes only the programs that its config allows.

## Sandbox and security

On macOS, Drinky starts each command through `sandbox-exec`. Commands and the file tools can write
only in the project, the temporary and cache directories of the user, `~/.cache/zig`, `~/.npm`, and
the account files of Drinky. Reads and the network stay open. Other systems have no sandbox.

The sandbox guards against mistakes of the agent, not against a hostile agent. For protection
against a hostile agent or an untrusted repository, run Drinky in a container or a virtual machine.
Drinky has no permission gate. MCP access lets any process of the same user submit work to the
instance.

## License

Drinky is available under the [MIT License](LICENSE).
